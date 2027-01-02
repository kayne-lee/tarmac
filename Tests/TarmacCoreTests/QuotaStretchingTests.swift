import Foundation
import Testing
@testable import TarmacCore

@Suite("QuotaStretching")
struct QuotaStretchingTests {
    /// Records what it is asked to do; no agent runs.
    private actor FakeSupervisor: SessionSupervisor {
        private(set) var terminated: [String] = []
        func launch(_ request: LaunchSessionRequest) async throws {}
        func sendPrompt(sessionId: String, prompt: String) async throws {}
        func resolveApproval(sessionId: String, requestId: String, allow: Bool) async throws {}
        func interrupt(sessionId: String) async throws {}
        func terminate(sessionId: String) async { terminated.append(sessionId) }
        func isActive(sessionId: String) async -> Bool { false }
        func drainForRelaunch() async {}
        nonisolated func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
    }

    private func withProject(
        _ body: (TarmacDatabase, SessionWorkflow, FakeSupervisor, URL) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-quota-\(UUID().uuidString)")
        let repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try git(repo, "init", "-q")
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(repo, "add", ".")
        try git(repo, "commit", "-qm", "base")

        let db = try TarmacDatabase(path: dir.appendingPathComponent("t.sqlite").path)
        try db.upsertProject(ProjectRecord(id: "p", name: "P", rootPath: repo.path))
        try db.upsertSession(SessionRecord(id: "s", projectId: "p", title: "Task", provider: .claude, model: "claude-opus-5-5"))
        let supervisor = FakeSupervisor()
        try await body(db, SessionWorkflow(database: db, supervisor: supervisor), supervisor, repo)
    }

    @discardableResult
    private func git(_ directory: URL, _ arguments: String...) throws -> String {
        let result = try ProcessGroupReaper.runCommand(
            executable: "/usr/bin/git",
            arguments: ["-c", "commit.gpgsign=false", "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments,
            workingDirectory: directory.path
        )
        try #require(result.exitCode == 0, "\(result.stderr)")
        return result.stdout
    }

    @Test("Warns before switching a warm session with more than 30K tokens of context")
    func warnsBeforeCacheBust() throws {
        let now = Date()
        var session = SessionRecord(
            projectId: "p", title: "t", provider: .claude, model: "claude-opus-5-5", effortLevel: "high",
            contextTokens: 100_000, updatedAt: now.addingTimeInterval(-600)
        )
        func warning(_ model: String, _ effort: String) -> CacheBustWarning? {
            QuotaPolicyEngine.switchWarning(for: session, model: model, effort: effort, now: now)
        }
        #expect(warning("claude-opus-5-5", "high") == nil)
        #expect(warning("claude-opus-5-5", "low") != nil)
        #expect(abs(try #require(warning("claude-sonnet-5-5", "high")?.coldWriteUsd) - 0.25) < 1e-9)
        #expect(warning("unknown", "high") == CacheBustWarning(contextTokens: 100_000, coldWriteUsd: nil))
        session.contextTokens = 30_000
        #expect(warning("claude-sonnet-5-5", "high") == nil)
        session.contextTokens = 100_000
        session.updatedAt = now.addingTimeInterval(-3601)
        #expect(warning("claude-sonnet-5-5", "high") == nil)
    }

    @Test("Receipts compare with the flagship and charge a switch for its cold write")
    func honestReceipts() throws {
        func receipt(_ model: String, cold: Int = 0) -> SavingsReceipt? {
            SavingsReceipt(for: MessageRecord(
                sessionId: "s", role: "assistant", content: "", cacheReadTokens: 0, cacheWriteTokens: 100_000,
                outputTokens: 1_000, model: model, coldWriteTokens: cold
            ))
        }
        #expect(try #require(receipt("claude-opus-5-5[1m]")).savedUsd == 0)
        #expect(abs(try #require(receipt("claude-sonnet-5-5")).savedUsd - 0.26) < 1e-9)
        // Staying on the flagship would have read these tokens from its cache for $0.02.
        let switched = try #require(receipt("claude-sonnet-5-5", cold: 100_000))
        #expect(abs(switched.savedUsd - (0.04 - 0.26)) < 1e-9)
        #expect(abs(switched.coldWritePenaltyUsd - 0.24) < 1e-9)
        #expect(receipt("gpt-5.4") == nil)
        #expect(receipt("") == nil)
        #expect(ModelRateCard.rates(forModel: "claude-haiku-4-5-20251001")?.input == 1)
        #expect(ModelRateCard.rates(forModel: "claude-haiku-5-5", promptTokens: 100_001)?.input == 0.5)
    }

    @Test("Alerts at 80% and only recommends a provider with room")
    func overflowAlerts() throws {
        let now = Date()
        func quota(_ provider: AgentProvider, _ five: Double, _ week: Double, resetsIn: TimeInterval = 600) -> QuotaSnapshotRecord {
            QuotaSnapshotRecord(
                provider: provider, fiveHourUtilization: five, sevenDayUtilization: week,
                resetsAt: now.addingTimeInterval(resetsIn), sevenDayResetsAt: now.addingTimeInterval(86_400), capturedAt: now
            )
        }
        func alert(_ claude: QuotaSnapshotRecord?, _ codex: QuotaSnapshotRecord?) -> QuotaOverflowAlert? {
            QuotaPolicyEngine.overflowAlert(claude: claude, codex: codex, now: now)
        }
        #expect(alert(quota(.claude, 0.79, 0.5), nil) == nil)
        let claude = try #require(alert(quota(.claude, 0.8, 0.5), quota(.codex, 0.1, 0.1)))
        #expect(claude.provider == .claude && claude.windowLabel == "5h" && claude.alternative == .codex)
        let both = try #require(alert(quota(.claude, 0.85, 0.5), quota(.codex, 0.1, 0.95)))
        #expect(both.provider == .codex && both.windowLabel == "weekly" && both.alternative == nil)
        #expect(alert(quota(.claude, 0.99, 0.5, resetsIn: -1), nil) == nil)
    }

    @Test("Keeps handoffs within 50 lines and 5K tokens without losing the next step")
    func boundsHandoffs() throws {
        #expect(HandoffDocument.bounded("Which database do you want?") == nil)
        let short = "# HANDOFF\n## Goal\nx\n## Next\ny"
        #expect(HandoffDocument.bounded("Sure!\n\n" + short) == short + "\n")
        for filler in [String(repeating: "- item\n", count: 500), String(repeating: "é", count: 40_000) + "\n"] {
            for text in ["# HANDOFF\n\(filler)## Next\nfirst step\n", "# HANDOFF\n## Goal\nx\n## Next\nfirst step\n\(filler)"] {
                let bounded = try #require(HandoffDocument.bounded(text))
                #expect(bounded.split(separator: "\n", omittingEmptySubsequences: false).count <= 51)
                #expect(bounded.utf8.count <= 15_000)
                #expect(bounded.contains("## Next\nfirst step"))
                #expect(bounded.contains("(shortened)"))
            }
        }
    }

    @Test("Carries a plan into a fresh session in the same directory")
    func executesPlan() async throws {
        try await withProject { db, workflow, _, repo in
            func prepare() async throws -> PreparedSession {
                try await workflow.prepareExecution(
                    of: "s", provider: .claude, model: "claude-sonnet-5-5", effortLevel: "medium", usesConsoleCredits: true
                )
            }
            try db.appendMessage(MessageRecord(sessionId: "s", role: "assistant", content: "# HANDOFF\n## Next\nold"))
            try db.appendMessage(MessageRecord(sessionId: "s", role: "user", content: "stopped", createdAt: Date().addingTimeInterval(1)))
            // An interrupted turn must not reuse an older handoff.
            await #expect(throws: SessionWorkflowError.noHandoff) { try await prepare() }

            try db.appendMessage(MessageRecord(
                sessionId: "s", role: "assistant", content: "# HANDOFF\n## Next\nnew", createdAt: Date().addingTimeInterval(2)
            ))
            let session = try await prepare().session
            #expect(session.model == "claude-sonnet-5-5" && session.usesApiCreditOverflow && session.nativeSessionId == nil)
            let file = repo.appendingPathComponent(HandoffDocument.relativePath)
            #expect(try String(contentsOf: file, encoding: .utf8).hasSuffix("## Next\nnew\n"))
            #expect(try git(repo, "status", "--porcelain").isEmpty)
            #expect(try db.launchRequest(sessionId: session.id).workingDirectory == repo.path)

            try db.updateSession(id: "s") { $0.status = .running }
            await #expect(throws: SessionWorkflowError.turnInProgress) { try await prepare() }
        }
    }

    @Test("Reviews with the other provider, read-only, and only when there are changes")
    func reviewsReadOnly() async throws {
        try await withProject { db, workflow, _, repo in
            await #expect(throws: SessionWorkflowError.nothingToReview) { try await workflow.prepareReview(of: "s") }
            try "two\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            let review = try await workflow.prepareReview(of: "s")
            #expect(review.session.provider == .codex)
            #expect(review.prompt.contains("+two"))

            var request = try db.launchRequest(sessionId: review.session.id)
            #expect(request.isReadOnly)
            let codexStart = String(
                decoding: try CodexRpcCodec.encodeThreadStart(
                    id: "1", cwd: request.workingDirectory, model: request.model,
                    isReadOnly: request.isReadOnly
                ),
                as: UTF8.self
            )
            #expect(codexStart.contains(#""sandbox":"read-only""#))
            #expect(codexStart.contains(#""approvalPolicy":"never""#))

            request.provider = .claude
            let arguments = ClaudeLaunchBuilder.arguments(for: request)
            let tools = try #require(arguments.firstIndex(of: "--tools"))
            #expect(arguments[tools + 1] == "Read,Glob,Grep")
            #expect(arguments.contains("--strict-mcp-config"))
        }
    }

    @Test("Switching ends the old process and marks a warm context as cold")
    func switchesModel() async throws {
        try await withProject { db, workflow, supervisor, _ in
            try db.updateSession(id: "s") { $0.contextTokens = 50_000 }
            try await workflow.switchModel(of: "s", model: "claude-sonnet-5-5", effortLevel: "low", permissionMode: .autoAcceptEdits)
            let session = try #require(try db.fetchSession(id: "s"))
            #expect(session.model == "claude-sonnet-5-5" && session.effortLevel == "low" && session.coldTokens == 50_000)
            #expect(try db.launchRequest(sessionId: "s").permissionMode == .autoAcceptEdits)
            #expect(await supervisor.terminated == ["s"])
        }
    }

    @Test("Console credits stop at the monthly budget and count only their own sessions")
    func capsConsoleCredits() async throws {
        try await withProject { db, _, _, _ in
            var credit = SessionRecord(id: "c", projectId: "p", title: "c", provider: .claude, model: "")
            credit.usesApiCreditOverflow = true
            try db.upsertSession(credit)
            func spend(_ sessionId: String, _ usd: Double, at date: Date = Date()) throws {
                try db.appendMessage(MessageRecord(sessionId: sessionId, role: "assistant", content: "", costUsd: usd, createdAt: date))
            }
            try spend("s", 500)
            try spend("c", 500, at: Date().addingTimeInterval(-32 * 86_400))
            try spend("c", 99)
            try db.requireConsoleCredit(for: credit)
            try spend("c", 1)
            #expect(try db.consoleSpendUsd() == 100)
            #expect(throws: SessionWorkflowError.consoleCreditUsedUp) { try db.requireConsoleCredit(for: credit) }
            try db.requireConsoleCredit(for: try #require(try db.fetchSession(id: "s")))
        }
    }
}
