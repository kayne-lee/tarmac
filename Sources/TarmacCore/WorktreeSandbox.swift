import Darwin
import Foundation

public enum WorktreeSandboxError: Error, LocalizedError, Sendable {
    case invalidSlug(String)
    case gitFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidSlug(slug):
            return "Invalid worktree slug '\(slug)'"
        case let .gitFailed(msg):
            return "Git worktree operation failed: \(msg)"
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
/// - Runs `t3.json` `runOnWorktreeCreate` scripts synchronously by default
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
        let projectDirName = Self.sanitizeSlug(project.name).isEmpty ? project.id : Self.sanitizeSlug(project.name)
        let worktreeParent = (worktreesBaseDirectory as NSString).appendingPathComponent(projectDirName)
        let worktreePath = (worktreeParent as NSString).appendingPathComponent(sanitizedSlug)

        try FileManager.default.createDirectory(atPath: worktreeParent, withIntermediateDirectories: true)

        let gitResult = try ProcessGroupReaper.runCommand(
            executable: gitExecutable,
            arguments: ["worktree", "add", "-b", targetBranch, worktreePath, baseRef],
            workingDirectory: project.rootPath
        )
        guard gitResult.exitCode == 0 else {
            throw WorktreeSandboxError.gitFailed(gitResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let portBase = try database.nextAvailablePortBase()
        let worktreeEnv = Self.environmentForWorktree(portBase: portBase, slug: sanitizedSlug)

        let clonedCaches = cloneDependencyCaches(from: project.rootPath, to: worktreePath)
        try writeTarmacEnvFile(to: worktreePath, env: worktreeEnv)

        var executedScripts: [String] = []
        if let config = try T3ProjectConfig.load(fromRepoRoot: project.rootPath) {
            var scriptEnv = ProcessInfo.processInfo.environment
            for (k, v) in worktreeEnv { scriptEnv[k] = v }

            for script in config.worktreeCreateScripts {
                let res = try ProcessGroupReaper.runCommand(
                    executable: "/bin/zsh",
                    arguments: ["-lc", script.command],
                    workingDirectory: worktreePath,
                    environment: scriptEnv
                )
                guard res.exitCode == 0 else {
                    throw ProcessGroupError.nonZeroExit(
                        command: script.command,
                        exitCode: res.exitCode,
                        stderr: res.stderr
                    )
                }
                executedScripts.append(script.name)
            }
        }

        let record = WorktreeRecord(
            projectId: project.id,
            slug: sanitizedSlug,
            branchName: targetBranch,
            path: worktreePath,
            portBase: portBase
        )
        try database.upsertWorktree(record)

        return WorktreeProvisionResult(
            worktree: record,
            clonedCaches: clonedCaches,
            executedScripts: executedScripts,
            environmentVariables: worktreeEnv
        )
    }

    public func settleAndRemoveWorktree(
        _ worktree: WorktreeRecord,
        projectRoot: String,
        force: Bool = false
    ) throws {
        if let pgid = worktree.activePgid, pgid > 0 {
            ProcessGroupReaper.terminateProcessGroup(pgid: pgid)
        }

        var args = ["worktree", "remove"]
        if force { args.append("--force") }
        args.append(worktree.path)

        let gitResult = try ProcessGroupReaper.runCommand(
            executable: gitExecutable,
            arguments: args,
            workingDirectory: projectRoot
        )
        guard gitResult.exitCode == 0 else {
            throw WorktreeSandboxError.gitFailed(gitResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var updated = worktree
        updated.activePgid = nil
        updated.settledAt = Date()
        try database.upsertWorktree(updated)
    }

    // MARK: - Helpers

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
                cloned.append(candidate.directory)
            }
        }
        return cloned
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
