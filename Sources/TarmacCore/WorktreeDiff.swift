import Foundation

public struct DiffLine: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case file, hunk, context, removed, added }

    public var kind: Kind
    public var text: String
    public var oldNumber: Int?
    public var newNumber: Int?
}

/// One row of a side-by-side diff. File and hunk headers have the same line on both sides.
public struct DiffRow: Sendable, Equatable {
    public var left: DiffLine?
    public var right: DiffLine?
}

public enum WorktreeDiff {
    /// Everything a session changed: commits since it branched off the main checkout, plus
    /// uncommitted and untracked files.
    public static func load(directory: String, projectRoot: String) throws -> [DiffLine] {
        parse(try text(directory: directory, projectRoot: projectRoot))
    }

    static func text(directory: String, projectRoot: String) throws -> String {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-index-\(UUID().uuidString)").path
        defer { unlink(index) }
        var environment = ProcessInfo.processInfo.environment

        func git(_ arguments: [String], in path: String = directory) throws -> String {
            let result = try ProcessGroupReaper.runCommand(
                executable: "/usr/bin/git", arguments: arguments, workingDirectory: path, environment: environment
            )
            guard result.exitCode == 0 else { throw WorktreeSandboxError.gitFailed(result.stderr) }
            return result.stdout.trimmingCharacters(in: .newlines)
        }

        let base = try git(["merge-base", "HEAD", git(["rev-parse", "HEAD"], in: projectRoot)])
        // Staging into a copy of the index shows untracked files without touching the user's index.
        let realIndex = try git(["rev-parse", "--path-format=absolute", "--git-path", "index"])
        try? FileManager.default.copyItem(atPath: realIndex, toPath: index)
        environment["GIT_INDEX_FILE"] = index
        _ = try git(["add", "--all"])
        return try git(["-c", "core.quotePath=false", "diff", "--cached", "--no-color", "--no-ext-diff", "--find-renames", base])
    }

    public static func parse(_ diff: String) -> [DiffLine] {
        var lines: [DiffLine] = []
        var old = 0, new = 0
        var isInHunk = false
        // Swift sees "\r\n" as one character that is not equal to "\n".
        for raw in diff.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map(String.init) {
            if raw.hasPrefix("diff --git ") {
                isInHunk = false
                let path = raw.range(of: " b/", options: .backwards).map { String(raw[$0.upperBound...]) }
                lines.append(DiffLine(kind: .file, text: path ?? raw))
            } else if raw.hasPrefix("@@"), let match = raw.firstMatch(of: /^@@ -(\d+)(?:,\d+)? \+(\d+)/) {
                isInHunk = true
                (old, new) = (Int(match.1) ?? 0, Int(match.2) ?? 0)
                lines.append(DiffLine(kind: .hunk, text: raw))
            } else if !isInHunk {
                // Of the lines before a hunk, only these say something the hunks do not.
                if ["Binary files", "rename ", "new file", "deleted file"].contains(where: raw.hasPrefix) {
                    lines.append(DiffLine(kind: .hunk, text: raw))
                }
            } else if raw.hasPrefix("+") {
                lines.append(DiffLine(kind: .added, text: String(raw.dropFirst()), newNumber: new))
                new += 1
            } else if raw.hasPrefix("-") {
                lines.append(DiffLine(kind: .removed, text: String(raw.dropFirst()), oldNumber: old))
                old += 1
            } else if raw.hasPrefix(" ") {
                lines.append(DiffLine(kind: .context, text: String(raw.dropFirst()), oldNumber: old, newNumber: new))
                old += 1
                new += 1
            }
        }
        return lines
    }

    /// Puts each run of removed lines next to the added lines that replace it.
    public static func sideBySide(_ lines: [DiffLine]) -> [DiffRow] {
        var rows: [DiffRow] = []
        var removed: [DiffLine] = [], added: [DiffLine] = []
        func flush() {
            for index in 0..<max(removed.count, added.count) {
                rows.append(DiffRow(
                    left: index < removed.count ? removed[index] : nil,
                    right: index < added.count ? added[index] : nil
                ))
            }
            removed = []
            added = []
        }
        for line in lines {
            switch line.kind {
            case .removed:
                if !added.isEmpty { flush() }
                removed.append(line)
            case .added:
                added.append(line)
            case .file, .hunk, .context:
                flush()
                rows.append(DiffRow(left: line, right: line))
            }
        }
        flush()
        return rows
    }
}
