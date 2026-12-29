import Darwin
import Foundation

public enum WorktreeSandboxError: Error, LocalizedError, Sendable {
    case invalidSlug(String)
    case gitFailed(String)
    case uncommittedChanges(path: String)
    case commitsWithoutBranch(path: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidSlug(slug):
            return "Invalid worktree slug '\(slug)'"
        case let .gitFailed(msg):
            return "Git worktree operation failed: \(msg)"
        case let .uncommittedChanges(path):
            return "Worktree at \(path) has uncommitted changes"
        case let .commitsWithoutBranch(path):
            return "Worktree at \(path) has commits that are on no branch"
        }
    }
}

public struct WorktreeProvisionResult: Sendable, Equatable {
    public let worktree: WorktreeRecord
    public let clonedCaches: [String]
    public let executedScripts: [String]
    public let environmentVariables: [String: String]
}

/// Zero-config APFS Worktree Sandbox:
/// - Creates isolated git worktrees under `<baseDir>/<project-slug>/<slug>`
/// - Uses APFS `clonefile(2)` copy-on-write for lockfile-matched dependency caches
/// - Allocates deterministic 10-port blocks (`PORT_BASE`, `PORT`)
/// - Runs `t3.json` `runOnWorktreeCreate` scripts synchronously by default, and `runOnSettle` before removal
/// - Reaps POSIX process groups before removing worktrees
public final class WorktreeSandbox: Sendable {
    private let database: TarmacDatabase
    private let worktreesBaseDirectory: String
    private let gitExecutable: String

    private static let cacheCandidates: [(directory: String, lockfiles: [String])] = [
        ("node_modules", ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb"]),
        (".venv", ["uv.lock", "poetry.lock", "requirements.txt", "pyproject.toml"]),
        ("target", ["Cargo.lock"])
    ]

    public init(
        database: TarmacDatabase,
        worktreesBaseDirectory: String? = nil,
        gitExecutable: String = "/usr/bin/git"
    ) {
        self.database = database
        if let worktreesBaseDirectory {
            self.worktreesBaseDirectory = worktreesBaseDirectory
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.worktreesBaseDirectory = "\(home)/.tarmac/worktrees"
        }
        self.gitExecutable = gitExecutable
    }

    public func createWorktree(
        for project: ProjectRecord,
        slug: String,
        branchName: String? = nil,
        baseRef: String = "HEAD"
    ) throws -> WorktreeProvisionResult {
        let sanitizedSlug = Self.sanitizeSlug(slug)
        guard !sanitizedSlug.isEmpty else {
            throw WorktreeSandboxError.invalidSlug(slug)
        }

        let targetBranch = branchName ?? "tarmac/\(sanitizedSlug)"
        // The id suffix keeps two projects with the same name apart.
        let projectDirName = Self.sanitizeSlug("\(project.name.prefix(39))-\(project.id.prefix(8))")
        let worktreeParent = (worktreesBaseDirectory as NSString).appendingPathComponent(projectDirName)
        let worktreePath = (worktreeParent as NSString).appendingPathComponent(sanitizedSlug)
        try FileManager.default.createDirectory(atPath: worktreeParent, withIntermediateDirectories: true)

        let record = try database.insertWorktree { portBase in
            WorktreeRecord(
                projectId: project.id,
                slug: sanitizedSlug,
                branchName: targetBranch,
                path: worktreePath,
                portBase: portBase
            )
        }

        var branchExists = true
        let pathExists = FileManager.default.fileExists(atPath: worktreePath)
        do {
            // A settled worktree leaves its branch behind, so reusing the slug continues that branch.
            branchExists = try ProcessGroupReaper.runCommand(
                executable: gitExecutable,
                arguments: ["show-ref", "--verify", "--quiet", "refs/heads/\(targetBranch)"],
                workingDirectory: project.rootPath
            ).exitCode == 0
            try git(
                branchExists
                    ? ["worktree", "add", worktreePath, targetBranch]
                    : ["worktree", "add", "-b", targetBranch, worktreePath, baseRef],
                in: project.rootPath
            )

            let worktreeEnv = Self.environmentForWorktree(portBase: record.portBase, slug: sanitizedSlug)
            let clonedCaches = cloneDependencyCaches(from: project.rootPath, to: worktreePath)
            try writeTarmacEnvFile(to: worktreePath, env: worktreeEnv)
            try excludeFromGit([".env.tarmac"] + clonedCaches, projectRoot: project.rootPath)

            let executedScripts = try runScripts(
                Self.scriptConfig(for: project).worktreeCreateScripts,
                worktree: record,
                projectRoot: project.rootPath
            )
            return WorktreeProvisionResult(
                worktree: record,
                clonedCaches: clonedCaches,
                executedScripts: executedScripts,
                environmentVariables: worktreeEnv
            )
        } catch {
            // Undo only what this call created, so a retry starts clean. git can fail after creating
            // both, for example when a post-checkout hook exits non-zero.
            try? reapProcessGroups(worktreeId: record.id)
            if !pathExists {
                _ = try? git(["worktree", "remove", "--force", worktreePath], in: project.rootPath)
            }
            if !branchExists {
                _ = try? git(["branch", "-D", targetBranch], in: project.rootPath)
            }
            try? database.deleteWorktree(id: record.id)
            throw error
        }
    }

    /// Stops the worktree's processes, runs its settle scripts and removes it. The branch is kept.
    /// Throws `uncommittedChanges` before touching anything unless `force` is set.
    public func settleAndRemoveWorktree(
        _ worktree: WorktreeRecord,
        project: ProjectRecord,
        force: Bool = false
    ) throws {
        let projectRoot = project.rootPath
        let exists = FileManager.default.fileExists(atPath: worktree.path)
        if exists, !force { try requireClean(worktree) }

        try reapProcessGroups(worktreeId: worktree.id)

        if exists {
            do {
                // The worktree is about to go, so settle scripts always run to completion.
                let scripts = try Self.scriptConfig(for: project).settleScripts
                _ = try runScripts(
                    scripts.map { var script = $0; script.async = nil; return script },
                    worktree: worktree,
                    projectRoot: projectRoot
                )
            } catch where force {}
            if !force { try requireClean(worktree) }
            try git(["worktree", "remove"] + (force ? ["--force"] : []) + [worktree.path], in: projectRoot)
        } else {
            try git(["worktree", "prune"], in: projectRoot)
        }

        var updated = worktree
        updated.settledAt = Date()
        try database.upsertWorktree(updated)
    }

    /// Starts a long-running command (dev server, async hook) that is stopped when the worktree settles.
    @discardableResult
    public func startProcess(
        _ command: String,
        in worktree: WorktreeRecord,
        projectRoot: String
    ) throws -> pid_t {
        let pgid = try ProcessGroupReaper.spawnIsolatedProcessGroup(
            executable: "/bin/zsh",
            arguments: ["-lc", command],
            workingDirectory: worktree.path,
            environment: scriptEnvironment(worktree: worktree, projectRoot: projectRoot)
        )
        do {
            try database.recordProcessGroup(ProcessGroupRecord(
                pgid: pgid,
                worktreeId: worktree.id,
                leaderStartedAt: ProcessGroupReaper.startTime(of: pgid) ?? 0,
                command: command
            ))
        } catch {
            ProcessGroupReaper.terminateProcessGroup(pgid: pgid)
            throw error
        }
        return pgid
    }

    /// Stops recorded process groups. Call without a worktree at launch to clean up after a crash.
    // shortcut: a group whose leader died while Tarmac was not running is left alone, because its
    // pid can no longer be verified. Track every member's start time if such orphans show up.
    public func reapProcessGroups(worktreeId: String? = nil) throws {
        for group in try database.fetchProcessGroups(worktreeId: worktreeId) {
            if ProcessGroupReaper.startTime(of: group.pgid) == group.leaderStartedAt {
                ProcessGroupReaper.terminateProcessGroup(pgid: group.pgid)
            }
            try database.deleteProcessGroup(pgid: group.pgid)
        }
    }

    // MARK: - Helpers

    /// Imported worktrees belong to T3 Code, which may still use them.
    func isOwned(_ worktree: WorktreeRecord) -> Bool {
        worktree.path.hasPrefix(worktreesBaseDirectory + "/")
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: String) throws -> String {
        let result = try ProcessGroupReaper.runCommand(
            executable: gitExecutable,
            arguments: arguments,
            workingDirectory: directory
        )
        guard result.exitCode == 0 else {
            throw WorktreeSandboxError.gitFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result.stdout
    }

    func requireClean(_ worktree: WorktreeRecord) throws {
        guard try git(["status", "--porcelain"], in: worktree.path).isEmpty else {
            throw WorktreeSandboxError.uncommittedChanges(path: worktree.path)
        }
        guard try !git(["for-each-ref", "--count=1", "--contains", "HEAD"], in: worktree.path).isEmpty else {
            throw WorktreeSandboxError.commitsWithoutBranch(path: worktree.path)
        }
    }

    /// Hides files Tarmac generates via the repo-local `info/exclude`; otherwise they make every
    /// worktree look modified and `git worktree remove` refuses to run.
    private func excludeFromGit(_ names: [String], projectRoot: String) throws {
        let gitDir = try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: projectRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let infoDir = URL(fileURLWithPath: gitDir).appendingPathComponent("info")
        let excludeURL = infoDir.appendingPathComponent("exclude")
        var content = (try? Data(contentsOf: excludeURL)) ?? Data()
        let existing = Set(String(decoding: content, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init))
        let missing = names.map { "/\($0)" }.filter { !existing.contains($0) }
        guard !missing.isEmpty else { return }

        if let last = content.last, last != 0x0A { content.append(0x0A) }
        content.append(Data((missing.joined(separator: "\n") + "\n").utf8))
        try FileManager.default.createDirectory(at: infoDir, withIntermediateDirectories: true)
        try content.write(to: excludeURL, options: .atomic)
    }

    private func scriptEnvironment(worktree: WorktreeRecord, projectRoot: String) -> [String: String] {
        ProcessInfo.processInfo.environment
            .merging(Self.environmentForWorktree(portBase: worktree.portBase, slug: worktree.slug)) { $1 }
            .merging(["T3CODE_PROJECT_ROOT": projectRoot, "T3CODE_WORKTREE_PATH": worktree.path]) { $1 }
    }

    private static func scriptConfig(for project: ProjectRecord) throws -> T3ProjectConfig {
        try T3ProjectConfig.load(fromRepoRoot: project.rootPath) ?? T3ProjectConfig(scripts: project.scripts ?? [])
    }

    /// Runs scripts in order. `async` ones are started and stay running until the worktree settles.
    private func runScripts(
        _ scripts: [T3ProjectConfig.Script],
        worktree: WorktreeRecord,
        projectRoot: String
    ) throws -> [String] {
        for script in scripts {
            if script.async == true {
                try startProcess(script.command, in: worktree, projectRoot: projectRoot)
                continue
            }
            let result = try ProcessGroupReaper.runCommand(
                executable: "/bin/zsh",
                arguments: ["-lc", script.command],
                workingDirectory: worktree.path,
                environment: scriptEnvironment(worktree: worktree, projectRoot: projectRoot),
                // Anything meant to keep running must be `async`, so that settling can stop it.
                stopsBackgroundChildren: true
            )
            guard result.exitCode == 0 else {
                throw ProcessGroupError.nonZeroExit(
                    command: script.command,
                    exitCode: result.exitCode,
                    stderr: result.stderr
                )
            }
        }
        return scripts.map(\.name)
    }

    public static func environmentForWorktree(portBase: Int, slug: String) -> [String: String] {
        [
            "TARMAC_WORKTREE_SLUG": slug,
            "PORT_BASE": String(portBase),
            "PORT": String(portBase),
            "TARMAC_PORT_END": String(portBase + 9)
        ]
    }

    public static func sanitizeSlug(_ raw: String) -> String {
        let lower = raw.lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = lower.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(scalars)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return String(collapsed.prefix(48))
    }

    private func cloneDependencyCaches(from sourceRoot: String, to destinationRoot: String) -> [String] {
        let fm = FileManager.default
        var cloned: [String] = []

        for candidate in Self.cacheCandidates {
            let srcPath = (sourceRoot as NSString).appendingPathComponent(candidate.directory)
            let dstPath = (destinationRoot as NSString).appendingPathComponent(candidate.directory)

            guard fm.fileExists(atPath: srcPath), !fm.fileExists(atPath: dstPath) else {
                continue
            }
            guard lockfilesMatch(candidate.lockfiles, sourceRoot: sourceRoot, destinationRoot: destinationRoot) else {
                continue
            }

            // APFS copy-on-write clonefile(2) — near-instant, zero extra disk blocks until mutated.
            let rc = clonefile(srcPath, dstPath, 0)
            if rc == 0 {
                if candidate.directory == ".venv" {
                    relocateVirtualEnv(at: dstPath, from: sourceRoot, to: destinationRoot)
                }
                cloned.append(candidate.directory)
            }
        }
        return cloned
    }

    /// Virtual environments hardcode absolute paths in scripts and editable-install files. Unless
    /// those are rewritten, the worktree installs into and imports from the main checkout.
    private func relocateVirtualEnv(at venvPath: String, from sourceRoot: String, to destinationRoot: String) {
        let fm = FileManager.default
        let venv = URL(fileURLWithPath: venvPath)
        func children(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        }
        let sitePackages = children(venv.appendingPathComponent("lib"))
            .map { $0.appendingPathComponent("site-packages") }
        let files = children(venv.appendingPathComponent("bin"))
            + sitePackages.flatMap(children).filter {
                $0.pathExtension == "pth" || $0.lastPathComponent.hasPrefix("__editable__")
            }
            + [venv.appendingPathComponent("pyvenv.cfg")]
        let roots = Set([sourceRoot, URL(fileURLWithPath: sourceRoot).resolvingSymlinksInPath().path])
            .sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        let pattern = #"(?<![\w./-])(?:"# + roots + #")(?=[/"'\s]|$)"#
        let template = NSRegularExpression.escapedTemplate(for: destinationRoot)

        for file in files {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let text = try? String(contentsOf: file, encoding: .utf8)
            else { continue }
            let updated = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
            // Not atomic: replacing the file would drop its executable bit.
            if updated != text { try? Data(updated.utf8).write(to: file) }
        }
    }

    private func lockfilesMatch(_ lockfiles: [String], sourceRoot: String, destinationRoot: String) -> Bool {
        let fm = FileManager.default
        var foundAny = false
        for file in lockfiles {
            let srcFile = (sourceRoot as NSString).appendingPathComponent(file)
            let dstFile = (destinationRoot as NSString).appendingPathComponent(file)
            if fm.fileExists(atPath: srcFile) || fm.fileExists(atPath: dstFile) {
                foundAny = true
                guard fm.contentsEqual(atPath: srcFile, andPath: dstFile) else {
                    return false
                }
            }
        }
        return foundAny
    }

    private func writeTarmacEnvFile(to worktreePath: String, env: [String: String]) throws {
        let lines = env.keys.sorted().map { "\($0)=\(env[$0] ?? "")" }
        let content = "# Generated by Tarmac WorktreeSandbox\n" + lines.joined(separator: "\n") + "\n"
        let envURL = URL(fileURLWithPath: worktreePath).appendingPathComponent(".env.tarmac")
        try content.write(to: envURL, atomically: true, encoding: .utf8)
    }
}
