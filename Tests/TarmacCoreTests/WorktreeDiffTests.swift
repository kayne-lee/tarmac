import Foundation
import Testing
@testable import TarmacCore

@Suite("WorktreeDiff")
struct WorktreeDiffTests {
    @Test("Shows committed, uncommitted and untracked changes without touching the index")
    func loadsEverythingTheSessionChanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-diff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("main"), tree = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        @discardableResult
        func git(_ directory: URL, _ arguments: String...) throws -> String {
            let result = try ProcessGroupReaper.runCommand(
                executable: "/usr/bin/git",
                arguments: ["-c", "commit.gpgsign=false", "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments,
                workingDirectory: directory.path
            )
            try #require(result.exitCode == 0, "\(result.stderr)")
            return result.stdout
        }
        func write(_ name: String, _ text: String, in directory: URL) throws {
            try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try git(main, "init", "-q")
        try write("a.txt", "one\ntwo\nthree\n", in: main)
        try git(main, "add", ".")
        try git(main, "commit", "-qm", "base")
        try git(main, "worktree", "add", "-q", "-b", "work", tree.path)
        try write("b.txt", "committed\n", in: tree)
        try git(tree, "add", ".")
        try git(tree, "commit", "-qm", "work")
        try write("a.txt", "one\n-- 2\n2b\nthree\n", in: tree)
        try write("c.txt", "untracked\n", in: tree)
        // Later commits on main are not the session's work.
        try write("d.txt", "other\n", in: main)
        try git(main, "add", ".")
        try git(main, "commit", "-qm", "other")

        let status = try git(tree, "status", "--porcelain")
        let lines = try WorktreeDiff.load(directory: tree.path, projectRoot: main.path)
        #expect(try git(tree, "status", "--porcelain") == status)
        #expect(lines.filter { $0.kind == .file }.map(\.text) == ["a.txt", "b.txt", "c.txt"])
        #expect(lines.filter { $0.kind == .added }.map(\.text) == ["-- 2", "2b", "committed", "untracked"])

        let crlf = WorktreeDiff.parse("diff --git a/w b/w\n@@ -1,2 +1,2 @@\n x\r\n-y\r\n+Y\r\ndiff --git a/v b/v\n")
        #expect(crlf.map(\.kind) == [.file, .hunk, .context, .removed, .added, .file])

        let rows = WorktreeDiff.sideBySide(lines.filter { $0.kind != .file && $0.kind != .hunk })
        #expect(rows[1].left?.text == "two" && rows[1].right?.text == "-- 2")
        #expect(rows[2].left == nil && rows[2].right?.newNumber == 3)
        #expect(rows[3].left?.oldNumber == 3 && rows[3].right?.newNumber == 4)
    }
}
