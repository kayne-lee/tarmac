import Foundation
import Testing
@testable import TarmacCore

@Suite("WorktreeSandbox")
struct WorktreeSandboxTests {
    private func makeTempRepo() throws -> (repoDir: URL, worktreeBase: URL, db: TarmacDatabase, rootTemp: URL) {
        let rootTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-wt-test-\(UUID().uuidString)", isDirectory: true)
        let repoDir = rootTemp.appendingPathComponent("repo", isDirectory: true)
        let worktreeBase = rootTemp.appendingPathComponent("worktrees", isDirectory: true)
        let dbURL = rootTemp.appendingPathComponent("tarmac.sqlite")

        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        func git(_ args: [String]) throws {
            let res = try ProcessGroupReaper.runCommand(
                executable: "/usr/bin/git",
                arguments: args,
                workingDirectory: repoDir.path
            )
            #expect(res.exitCode == 0, "git \(args.joined(separator: " ")) failed: \(res.stderr)")
        }

        try git(["init", "-b", "main"])
        try git(["config", "user.email", "test@tarmac.dev"])
        try git(["config", "user.name", "Tarmac Test"])
        try git(["config", "commit.gpgsign", "false"])

        // Create lockfile + tracked file + t3.json
        try "{\"lockfileVersion\": 3}\n".write(
            to: repoDir.appendingPathComponent("package-lock.json"),
            atomically: true,
            encoding: .utf8
        )
        let t3Json = """
        {
          "scripts": [
            {
              "id": "setup",
              "name": "Write port marker",
              "command": "echo PORT_BASE=$PORT_BASE > .setup-ran; test -d \\"$T3CODE_PROJECT_ROOT\\"",
              "runOnWorktreeCreate": true
            },
            {"name": "Dev server", "command": "sleep 60", "runOnWorktreeCreate": true, "async": true, "stopOnSettle": true},
            {"name": "Teardown", "command": "echo settled > \\"$T3CODE_PROJECT_ROOT/settled\\"", "runOnSettle": true}
          ]
        }
        """
        try t3Json.write(to: repoDir.appendingPathComponent("t3.json"), atomically: true, encoding: .utf8)
        try ".setup-ran\n".write(to: repoDir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-m", "initial"])

        // Untracked node_modules directory in main repo (eligible for APFS clonefile)
        let nodeModules = repoDir.appendingPathComponent("node_modules/fake-pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        try "module.exports = 42;\n".write(
            to: nodeModules.appendingPathComponent("index.js"),
            atomically: true,
            encoding: .utf8
        )

        let db = try TarmacDatabase(path: dbURL.path)
        return (repoDir, worktreeBase, db, rootTemp)
    }

    @Test("Provisions worktree with APFS clonefile cache, unique PORT_BASE, and synchronous t3.json hook")
    func provisionsWorktreeEndToEnd() throws {
        let (repoDir, worktreeBase, db, rootTemp) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: rootTemp) }

        let project = ProjectRecord(name: "Demo Repo", rootPath: repoDir.path)
        try db.upsertProject(project)

        let sandbox = WorktreeSandbox(database: db, worktreesBaseDirectory: worktreeBase.path)
        let first = try sandbox.createWorktree(for: project, slug: "Auth Fix")
        let second = try sandbox.createWorktree(for: project, slug: "Billing Cleanup")

        #expect(first.worktree.slug == "auth-fix")
        #expect(first.worktree.portBase == 10_000)
        #expect(second.worktree.portBase == 10_010)
        #expect(first.clonedCaches.contains("node_modules"))
        #expect(first.executedScripts == ["Write port marker", "Dev server"])

        let clonedFile = URL(fileURLWithPath: first.worktree.path)
            .appendingPathComponent("node_modules/fake-pkg/index.js")
        #expect(FileManager.default.fileExists(atPath: clonedFile.path))

        let setupMarker = try String(
            contentsOf: URL(fileURLWithPath: first.worktree.path).appendingPathComponent(".setup-ran"),
            encoding: .utf8
        )
        #expect(setupMarker.trimmingCharacters(in: .whitespacesAndNewlines) == "PORT_BASE=10000")

        // Uncommitted work blocks removal and leaves everything running.
        let devServer = try #require(try db.fetchProcessGroups(worktreeId: first.worktree.id).first?.pgid)
        let wip = URL(fileURLWithPath: first.worktree.path).appendingPathComponent("wip.txt")
        try "work".write(to: wip, atomically: true, encoding: .utf8)
        #expect(throws: WorktreeSandboxError.self) {
            try sandbox.settleAndRemoveWorktree(first.worktree, project: project)
        }
        #expect(ProcessGroupReaper.isProcessGroupAlive(pgid: devServer))
        try FileManager.default.removeItem(at: wip)

        // A clean worktree settles without force, stops its dev server and runs settle hooks.
        try sandbox.settleAndRemoveWorktree(first.worktree, project: project)
        #expect(!FileManager.default.fileExists(atPath: first.worktree.path))
        #expect(!ProcessGroupReaper.isProcessGroupAlive(pgid: devServer))
        #expect(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("settled").path))

        // The slug, path and port block are reusable.
        let again = try sandbox.createWorktree(for: project, slug: "Auth Fix")
        #expect(again.worktree.path == first.worktree.path)
        #expect(again.worktree.portBase == 10_000)
        try sandbox.reapProcessGroups()
        #expect(try db.fetchProcessGroups().isEmpty)
    }

    @Test("A failing setup script rolls the worktree back so the slug can be retried")
    func rollsBackFailedCreate() throws {
        let (repoDir, worktreeBase, db, rootTemp) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: rootTemp) }
        let project = ProjectRecord(name: "Demo", rootPath: repoDir.path)
        try db.upsertProject(project)
        let sandbox = WorktreeSandbox(database: db, worktreesBaseDirectory: worktreeBase.path)
        let config = repoDir.appendingPathComponent("t3.json")

        try #"{"scripts":[{"name":"x","command":"exit 3","runOnWorktreeCreate":true}]}"#
            .write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: ProcessGroupError.self) { try sandbox.createWorktree(for: project, slug: "a") }
        #expect(try db.fetchActiveWorktrees().isEmpty)

        // git reports failure here only after it created the worktree and branch.
        let hook = repoDir.appendingPathComponent(".git/hooks/post-checkout")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        #expect(throws: WorktreeSandboxError.self) { try sandbox.createWorktree(for: project, slug: "a") }
        try FileManager.default.removeItem(at: hook)

        try #"{"scripts":[]}"#.write(to: config, atomically: true, encoding: .utf8)
        let worktree = try sandbox.createWorktree(for: project, slug: "a").worktree
        #expect(worktree.portBase == 10_000)

        // A broken settle script stops a normal settle but not a forced one.
        try #"{"scripts":[{"name":"x","command":"exit 3","runOnSettle":true,"async":true}]}"#
            .write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: ProcessGroupError.self) { try sandbox.settleAndRemoveWorktree(worktree, project: project) }
        try sandbox.settleAndRemoveWorktree(worktree, project: project, force: true)
        #expect(try db.fetchActiveWorktrees().isEmpty)
    }

    @Test("Children started from a dispatch thread still stop on SIGTERM")
    func terminatesPromptlyOffMainThread() async throws {
        let seconds = try await Task.detached {
            let pid = try ProcessGroupReaper.spawnIsolatedProcessGroup(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp"
            )
            let start = Date()
            ProcessGroupReaper.terminateProcessGroup(pgid: pid)
            return Date().timeIntervalSince(start)
        }.value
        #expect(seconds < 1)
    }

    @Test("A cloned virtualenv points at the worktree, not the main checkout")
    func relocatesVirtualEnv() throws {
        let (repoDir, worktreeBase, db, rootTemp) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: rootTemp) }
        let project = ProjectRecord(name: "Demo", rootPath: repoDir.path)
        try db.upsertProject(project)
        let fm = FileManager.default
        try "x".write(to: repoDir.appendingPathComponent("uv.lock"), atomically: true, encoding: .utf8)
        for args in [["add", "uv.lock"], ["commit", "-m", "lock"]] {
            _ = try ProcessGroupReaper.runCommand(executable: "/usr/bin/git", arguments: args, workingDirectory: repoDir.path)
        }
        let bin = repoDir.appendingPathComponent(".venv/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let pip = bin.appendingPathComponent("pip")
        try "#!\(repoDir.path)/.venv/bin/python\n# \(repoDir.path)-other\n".write(to: pip, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pip.path)

        let result = try WorktreeSandbox(database: db, worktreesBaseDirectory: worktreeBase.path)
            .createWorktree(for: project, slug: "py")
        defer { try? WorktreeSandbox(database: db).reapProcessGroups() }
        let cloned = "\(result.worktree.path)/.venv/bin/pip"
        #expect(try String(contentsOfFile: cloned, encoding: .utf8)
            == "#!\(result.worktree.path)/.venv/bin/python\n# \(repoDir.path)-other\n")
        #expect(fm.isExecutableFile(atPath: cloned))
    }

    @Test("Commands survive large stderr, background children and hangs")
    func runsCommandsWithoutDeadlock() throws {
        func sh(_ script: String, timeout: TimeInterval = 20) throws -> ProcessExecutionResult {
            try ProcessGroupReaper.runCommand(
                executable: "/bin/sh", arguments: ["-c", script], workingDirectory: "/tmp", timeoutSeconds: timeout
            )
        }
        #expect(try sh("head -c 300000 /dev/zero >&2; exit 4") .exitCode == 4)

        let start = Date()
        #expect(try sh("sleep 5 & echo ok").stdout == "ok\n")
        #expect(throws: ProcessGroupError.self) { try sh("sleep 5", timeout: 0.2) }

        let left = try ProcessGroupReaper.runCommand(
            executable: "/bin/sh", arguments: ["-c", "sleep 30 & echo $!"],
            workingDirectory: "/tmp", stopsBackgroundChildren: true
        )
        let child = try #require(pid_t(left.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(child, 0) == -1)
        #expect(Date().timeIntervalSince(start) < 4)
    }

    @Test("Never signals a reused pid, pid 1 or our own group")
    func refusesUnsafeProcessGroups() throws {
        let (_, _, db, rootTemp) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: rootTemp) }
        #expect(!ProcessGroupReaper.isProcessGroupAlive(pgid: 1))
        #expect(!ProcessGroupReaper.isProcessGroupAlive(pgid: getpgrp()))

        let project = ProjectRecord(name: "P", rootPath: "/tmp/p")
        try db.upsertProject(project)
        let worktree = try db.insertWorktree {
            WorktreeRecord(projectId: project.id, slug: "s", branchName: "s", path: "/tmp/s", portBase: $0)
        }
        let pid = try ProcessGroupReaper.spawnIsolatedProcessGroup(
            executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp"
        )
        defer { ProcessGroupReaper.terminateProcessGroup(pgid: pid) }
        try db.recordProcessGroup(ProcessGroupRecord(pgid: pid, worktreeId: worktree.id, leaderStartedAt: 1, command: "old"))
        try WorktreeSandbox(database: db).reapProcessGroups()
        #expect(ProcessGroupReaper.isProcessGroupAlive(pgid: pid))
        #expect(try db.fetchProcessGroups().isEmpty)
    }

    @Test("Spawns isolated POSIX process group and cleanly reaps background children")
    func reapsIsolatedProcessGroup() throws {
        let tmp = FileManager.default.temporaryDirectory.path
        let pgid = try ProcessGroupReaper.spawnIsolatedProcessGroup(
            executable: "/bin/sleep",
            arguments: ["30"],
            workingDirectory: tmp
        )
        #expect(pgid > 0)
        #expect(ProcessGroupReaper.isProcessGroupAlive(pgid: pgid))

        ProcessGroupReaper.terminateProcessGroup(pgid: pgid, gracePeriodSeconds: 1.0)
        #expect(!ProcessGroupReaper.isProcessGroupAlive(pgid: pgid))
    }
}
