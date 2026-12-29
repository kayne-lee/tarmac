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
              "command": "echo PORT_BASE=$PORT_BASE > .setup-ran",
              "runOnWorktreeCreate": true
            }
          ]
        }
        """
        try t3Json.write(to: repoDir.appendingPathComponent("t3.json"), atomically: true, encoding: .utf8)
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
        #expect(first.executedScripts == ["Write port marker"])

        let clonedFile = URL(fileURLWithPath: first.worktree.path)
            .appendingPathComponent("node_modules/fake-pkg/index.js")
        #expect(FileManager.default.fileExists(atPath: clonedFile.path))

        let setupMarker = try String(
            contentsOf: URL(fileURLWithPath: first.worktree.path).appendingPathComponent(".setup-ran"),
            encoding: .utf8
        )
        #expect(setupMarker.trimmingCharacters(in: .whitespacesAndNewlines) == "PORT_BASE=10000")

        // Settle and remove first worktree cleanly
        try sandbox.settleAndRemoveWorktree(first.worktree, projectRoot: repoDir.path, force: true)
        #expect(!FileManager.default.fileExists(atPath: first.worktree.path))

        // Settled port block 10_000 becomes reusable
        let nextPort = try db.nextAvailablePortBase()
        #expect(nextPort == 10_000)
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
