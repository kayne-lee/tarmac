import Foundation
import GRDB

/// The short summary that carries a plan into a fresh session instead of its whole transcript.
public enum HandoffDocument {
    public static let maxLines = 50
    public static let maxTokens = 5_000
    public static let relativePath = ".tarmac/HANDOFF.md"

    /// The agent answers in chat and Tarmac writes the file, so this works for read-only sessions too.
    public static let request = """
        Write a handoff for a fresh session that will carry out this plan and cannot see our conversation. \
        Do not change any files. Reply with only the Markdown document, at most \(maxLines) lines, with exactly these \
        sections: # HANDOFF, ## Goal, ## Done, ## Left, ## Check (the command that proves it works), ## Watch out, \
        ## Target Files, ## Next (the first concrete step).
        """

    /// Shortens the agent's reply to the limits. Nil when it is not a handoff, for example a question.
    public static func bounded(_ reply: String) -> String? {
        let text = reply.replacing("\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = text.range(of: "# HANDOFF"), let next = text.range(of: "\n## Next", options: .backwards),
              start.upperBound <= next.lowerBound
        else { return nil }
        // A token is rarely shorter than three bytes.
        let maxBytes = maxTokens * 3
        // `## Next` tells the new session where to begin, so it is kept and the rest makes room.
        let tail = clip(String(text[next.lowerBound...].dropFirst()), lines: maxLines / 2, bytes: maxBytes / 2)
        let tailLines = tail.split(separator: "\n", omittingEmptySubsequences: false).count
        let head = clip(
            String(text[start.lowerBound..<next.lowerBound]), lines: maxLines - tailLines, bytes: maxBytes - tail.utf8.count - 2
        )
        return head + "\n" + tail + "\n"
    }

    private static func clip(_ text: String, lines: Int, bytes: Int) -> String {
        let note = "(shortened)"
        var kept = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard kept.count > lines || text.utf8.count > bytes else { return text }
        kept = Array(kept.prefix(lines - 1))
        while kept.count > 1, kept.reduce(0, { $0 + $1.utf8.count + 1 }) > bytes - note.utf8.count { kept.removeLast() }
        // A single line can be too long on its own.
        while kept[0].utf8.count > bytes - note.utf8.count - 1 { kept[0].removeLast(max(1, kept[0].count / 10)) }
        return (kept + [note]).joined(separator: "\n")
    }
}

/// A session that is stored but has not been given its first prompt.
public struct PreparedSession: Sendable {
    public let session: SessionRecord
    public let prompt: String
}

extension SessionWorkflow {
    static let maxReviewDiffBytes = 200_000

    /// Prepares a fresh session in the same worktree that carries out the handoff the agent just wrote.
    public func prepareExecution(
        of sessionId: String, provider: AgentProvider, model: String, effortLevel: String, permissionMode: PermissionMode? = nil,
        usesConsoleCredits: Bool
    ) async throws -> PreparedSession {
        let (source, request) = try idleSource(sessionId)
        guard let reply = try database.fetchMessages(sessionId: sessionId).last, reply.role == "assistant",
              let handoff = HandoffDocument.bounded(reply.content)
        else { throw SessionWorkflowError.noHandoff }
        let file = URL(fileURLWithPath: request.workingDirectory).appendingPathComponent(HandoffDocument.relativePath)
        let root = try database.fetchProjects().first { $0.id == source.projectId }?.rootPath ?? request.workingDirectory
        try await Self.runBlocking { [sandbox] in
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try handoff.write(to: file, atomically: true, encoding: .utf8)
            // Projects without git have nothing to hide it from.
            try? sandbox.excludeFromGit([".tarmac"], projectRoot: root)
        }
        return try insert(
            SessionRecord(
                projectId: source.projectId, worktreeId: source.worktreeId, title: "Execute: \(source.title)",
                provider: provider, model: model, effortLevel: effortLevel,
                usesApiCreditOverflow: usesConsoleCredits && provider == .claude,
                permissionMode: permissionMode ?? source.permissionMode
            ),
            prompt: "Read \(HandoffDocument.relativePath) and carry it out, starting with its Next section. Run its Check before you finish."
        )
    }

    /// Prepares a reviewer from the other provider. It can read the worktree but not change it.
    public func prepareReview(of sessionId: String, model: String = "") async throws -> PreparedSession {
        let (source, request) = try idleSource(sessionId)
        let root = try database.fetchProjects().first { $0.id == source.projectId }?.rootPath ?? request.workingDirectory
        let diff = try await Self.runBlocking {
            try WorktreeDiff.text(directory: request.workingDirectory, projectRoot: root)
        }
        guard !diff.isEmpty else { throw SessionWorkflowError.nothingToReview }
        let isCut = diff.utf8.count > Self.maxReviewDiffBytes
        let shown = isCut ? String(decoding: diff.utf8.prefix(Self.maxReviewDiffBytes), as: UTF8.self) : diff
        return try insert(
            SessionRecord(
                projectId: source.projectId, worktreeId: source.worktreeId, title: "Review: \(source.title)",
                provider: source.provider.opposite, model: model, effortLevel: "high", isReadOnly: true
            ),
            prompt: """
                Review the changes below, made by another agent for the task "\(source.title)". You are read-only: read any \
                file in this directory for context, but do not try to change anything. Report real problems only \
                (correctness, security, data loss, missing tests), each with file:line, what goes wrong and a fix, \
                most serious first. End with "merge" or "fix first".\(isCut ? " The diff is too long and was cut; read the remaining files yourself." : "")

                \(shown)
                """
        )
    }

    /// Changes model, effort or permissions for the next prompt. The caller has shown `QuotaPolicyEngine.switchWarning`.
    public func switchModel(
        of sessionId: String, model: String, effortLevel: String, permissionMode: PermissionMode
    ) async throws {
        let (source, _) = try idleSource(sessionId)
        let changesModel = source.model != model || source.effortLevel != effortLevel
        guard changesModel || source.permissionMode != permissionMode else { return }
        let isWarm = changesModel && Date().timeIntervalSince(source.updatedAt) < QuotaPolicyEngine.promptCacheLifetime
        await supervisor.terminate(sessionId: sessionId)
        try database.updateSession(id: sessionId) {
            $0.model = model
            $0.effortLevel = effortLevel
            $0.permissionMode = permissionMode
            // The next turn's receipt charges the switch for this.
            if isWarm { $0.coldTokens = $0.contextTokens }
        }
    }

    private func idleSource(_ sessionId: String) throws -> (SessionRecord, LaunchSessionRequest) {
        guard let source = try database.fetchSession(id: sessionId) else { throw SessionWorkflowError.notFound }
        guard source.status != .running, source.status != .waitingApproval else { throw SessionWorkflowError.turnInProgress }
        return (source, try database.launchRequest(sessionId: sessionId))
    }

    private func insert(_ session: SessionRecord, prompt: String) throws -> PreparedSession {
        try database.upsertSession(session)
        return PreparedSession(session: session, prompt: prompt)
    }
}

/// The monthly Console API credit that comes with Claude Max and expires unused.
public enum ConsoleCredits {
    public static let monthlyBudgetUsd = 100.0
}

extension TarmacDatabase {
    // shortcut: counts only what Tarmac itself spent, per calendar month. Read the Console's own usage
    // report once the key may do that.
    public func consoleSpendUsd(inMonthOf date: Date = Date()) throws -> Double {
        let start = Calendar.current.dateInterval(of: .month, for: date)?.start ?? date
        return try pool.read { db in
            try Double.fetchOne(db, sql: """
                SELECT SUM(costUsd) FROM messages JOIN sessions ON sessions.id = messages.sessionId
                WHERE sessions.usesApiCreditOverflow AND messages.createdAt >= ?
                """, arguments: [start]) ?? 0
        }
    }

    /// Past the credit the key would bill real money, which nobody opted into.
    func requireConsoleCredit(for session: SessionRecord) throws {
        guard session.usesApiCreditOverflow, try consoleSpendUsd() >= ConsoleCredits.monthlyBudgetUsd else { return }
        throw SessionWorkflowError.consoleCreditUsedUp
    }
}
