import Foundation
import Testing
@testable import TarmacCore

/// Speaks the message shapes of `codex app-server` 0.179, including its integer request ids.
final class MockCodexTransport: CodexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var starts = 0
    private var hasStarted = false
    private var continuation: AsyncStream<String>.Continuation?
    private let answersInitialize: Bool
    private let holdsTurn: Bool

    init(answersInitialize: Bool = true, holdsTurn: Bool = false) {
        self.answersInitialize = answersInitialize
        self.holdsTurn = holdsTurn
    }

    func start() async throws -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        lock.withLock {
            self.continuation = continuation
            starts += 1
        }
        return stream
    }

    func emit(_ line: String) {
        _ = lock.withLock { continuation }?.yield(line)
    }

    func startTurn() {
        lock.withLock { hasStarted = true }
        emit(#"{"method":"turn/started","params":{"threadId":"codex-thr-1","turn":{"id":"turn-1"}}}"#)
    }

    func close() {
        lock.withLock { continuation }?.finish()
    }

    private var hasStartedTurn: Bool { lock.withLock { hasStarted } }
    var startCount: Int { lock.withLock { starts } }
    var recordedMessages: [String] { lock.withLock { sent } }

    func send(_ data: Data) throws {
        lock.withLock { sent.append(String(decoding: data, as: UTF8.self)) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["method"] as? String,
              let id = obj["id"] as? String
        else { return }

        func reply(_ result: String) { emit(#"{"id":"\#(id)","result":\#(result)}"#) }
        switch method {
        case "initialize" where answersInitialize:
            reply(#"{"userAgent":"codex-mock"}"#)
        case "thread/start":
            reply(#"{"thread":{"id":"codex-thr-1"}}"#)
        case "thread/resume":
            reply(#"{"thread":{"id":"codex-thr-1"}}"#)
            emit(#"{"method":"thread/tokenUsage/updated","params":{"threadId":"codex-thr-1","turnId":"old","tokenUsage":{"total":{"inputTokens":8000,"cachedInputTokens":0,"outputTokens":90},"last":{"inputTokens":8000,"outputTokens":90}}}}"#)
        case "thread/list":
            reply(#"{"data":[{"id":"codex-thr-1"},{"id":"codex-thr-2"}]}"#)
        case "model/list":
            reply(#"{"data":[{"id":"gpt-a","displayName":"GPT A","supportedReasoningEfforts":[{"reasoningEffort":"low"},{"reasoningEffort":"max"}]},{"id":"gpt-old","displayName":"Old","hidden":true}]}"#)
        case "turn/interrupt" where !hasStartedTurn:
            emit(#"{"id":"\#(id)","error":{"code":-32600,"message":"no active turn to interrupt"}}"#)
        case "turn/interrupt", "thread/unsubscribe":
            reply("{}")
        case "turn/start":
            reply(#"{"turn":{"id":"turn-1"}}"#)
            guard !holdsTurn else { return }
            startTurn()
            emit(#"{"id":0,"method":"item/commandExecution/requestApproval","params":{"threadId":"codex-thr-1","command":"swift test"}}"#)
            emit(#"{"id":1,"method":"item/tool/requestUserInput","params":{"threadId":"codex-thr-1"}}"#)
            emit(#"{"id":2,"method":"item/permissions/requestApproval","params":{"threadId":"codex-thr-1","permissions":{"network":{"enabled":true}}}}"#)
            emit(#"{"method":"item/agentMessage/delta","params":{"threadId":"codex-thr-1","itemId":"a","delta":"Running tests..."}}"#)
            emit(#"{"method":"thread/tokenUsage/updated","params":{"threadId":"codex-thr-1","turnId":"turn-1","tokenUsage":{"total":{"inputTokens":400,"cachedInputTokens":300,"outputTokens":10},"last":{"inputTokens":400,"cachedInputTokens":300,"outputTokens":10}}}}"#)
            for _ in 1...2 {
                emit(#"{"method":"thread/tokenUsage/updated","params":{"threadId":"codex-thr-1","turnId":"turn-1","tokenUsage":{"total":{"inputTokens":900,"cachedInputTokens":700,"outputTokens":40},"last":{"inputTokens":500,"cachedInputTokens":400,"outputTokens":30}}}}"#)
            }
            emit(#"{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":1798567200},"secondary":{"usedPercent":60,"windowDurationMins":10080}}}}"#)
        default:
            break
        }
    }
}

@Suite("CodexAppServerDriver")
struct CodexAppServerDriverTests {
    private func withDriver(
        _ transport: MockCodexTransport = MockCodexTransport(),
        _ body: (CodexAppServerDriver, MockCodexTransport, TarmacDatabase, LaunchSessionRequest) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try TarmacDatabase(path: dir.appendingPathComponent("t.sqlite").path)
        try db.upsertProject(ProjectRecord(id: "p", name: "P", rootPath: "/tmp/p"))
        try db.upsertSession(SessionRecord(id: "s", projectId: "p", title: "Codex", provider: .codex, model: "gpt"))
        let driver = CodexAppServerDriver(transport: transport, database: db)
        let request = LaunchSessionRequest(
            sessionId: "s", projectId: "p", workingDirectory: "/tmp/p", provider: .codex, model: "gpt",
            effortLevel: "high", extraEnvironment: ["PORT_BASE": "10010"]
        )
        try await body(driver, transport, db, request)
        await driver.shutdown()
    }

    @Test("Lists the models the account can use, without the hidden ones")
    func listsModels() async throws {
        try await withDriver { driver, _, _, _ in
            let models = try await driver.listModels()
            #expect(models == [AgentModel(id: "gpt-a", name: "GPT A", efforts: ["low", "max"])])
        }
    }

    @Test("Drives a turn: approvals, streaming, usage, quota and interrupt", .timeLimit(.minutes(1)))
    func drivesFullTurn() async throws {
        try await withDriver { driver, transport, db, request in
            #expect(try await driver.launchSession(request) == "codex-thr-1")
            #expect(try db.fetchSession(id: "s")?.nativeSessionId == "codex-thr-1")
            #expect(try await driver.listThreads() == ["codex-thr-1", "codex-thr-2"])
            #expect(transport.recordedMessages.contains { $0.contains(#""shell_environment_policy.set.PORT_BASE":"10010""#) })

            try await driver.sendPrompt(sessionId: "s", prompt: "Run the unit tests")
            for await event in driver.eventStream {
                if case .quotaUpdated = event { break }
            }
            #expect(try db.fetchPendingApprovals().map(\.summary) == [
                "CommandExecution: swift test", "item/permissions/requestApproval"
            ])
            try await driver.resolveApproval(sessionId: "s", requestId: "0", decision: .accept)
            try await driver.resolveApproval(sessionId: "s", requestId: "2", decision: .accept)
            #expect(try db.fetchPendingApprovals().isEmpty)

            // Ids keep their JSON type; Codex ignores replies to "0" when it asked with 0.
            let sent = transport.recordedMessages
            #expect(sent.contains { $0.contains(#""id":0,"#) && $0.contains(#""decision":"accept""#) })
            #expect(sent.contains { $0.contains(#""id":1,"#) && $0.contains(#""error""#) })
            #expect(sent.contains { $0.contains(#""id":2,"#) && $0.contains(#""permissions":{"network":{"enabled":true}}"#) })

            try await driver.interrupt(sessionId: "s")
            #expect(transport.recordedMessages.last?.contains(#""turnId":"turn-1""#) == true)
            transport.emit(#"{"method":"turn/completed","params":{"threadId":"codex-thr-1","turn":{"id":"turn-1","status":"failed","error":{"message":"boom"}}}}"#)
            for await event in driver.eventStream {
                guard case let .turnCompleted(_, _, failed) = event else { continue }
                #expect(failed)
                break
            }

            let messages = try db.fetchMessages(sessionId: "s")
            #expect(messages.map(\.content) == ["Running tests...", "boom"])
            #expect(messages.first?.inputTokens == 200)
            #expect(messages.first?.cacheReadTokens == 700)
            #expect(try db.fetchSession(id: "s")?.contextTokens == 500)
            let quota = try #require(try db.latestQuotaSnapshot(provider: .codex))
            #expect(quota.fiveHourUtilization == 0.01)
            #expect(quota.sevenDayUtilization == 0.6)
        }
    }

    @Test("After a resume, a stop works at once and only the new turn is billed", .timeLimit(.minutes(1)))
    func resumesThread() async throws {
        try await withDriver(MockCodexTransport(holdsTurn: true)) { driver, transport, db, request in
            var resume = request
            resume.nativeSessionId = "codex-thr-1"
            try await driver.launchSession(resume)
            await #expect(throws: CodexDriverError.self) { try await driver.launchSession(resume) }
            try await driver.sendPrompt(sessionId: "s", prompt: "go")
            // Codex announces the turn only after answering; a stop in between has to wait for it.
            let stop = Task { try await driver.interrupt(sessionId: "s") }
            try await Task.sleep(for: .milliseconds(50))
            transport.startTurn()
            try await stop.value
            #expect(transport.recordedMessages.last?.contains(#""turnId":"turn-1""#) == true)

            transport.emit(#"{"method":"thread/tokenUsage/updated","params":{"threadId":"codex-thr-1","turnId":"turn-1","tokenUsage":{"total":{"inputTokens":9000,"cachedInputTokens":0,"outputTokens":95},"last":{"inputTokens":1000,"outputTokens":5}}}}"#)
            transport.emit(#"{"method":"turn/completed","params":{"threadId":"codex-thr-1","turn":{"id":"turn-1","status":"interrupted"}}}"#)
            for await event in driver.eventStream {
                guard case let .turnCompleted(_, _, failed) = event else { continue }
                #expect(!failed)
                break
            }
            #expect(try db.fetchMessages(sessionId: "s").last?.inputTokens == 1000)

            // Ending the session just after a prompt stops that turn before letting go of the thread.
            try await driver.sendPrompt(sessionId: "s", prompt: "again")
            let end = Task { await driver.terminate(sessionId: "s") }
            try await Task.sleep(for: .milliseconds(50))
            #expect(await driver.isActive(sessionId: "s"))
            transport.startTurn()
            await end.value
            #expect(transport.recordedMessages.suffix(2).first?.contains("interrupt") == true)
            #expect(transport.recordedMessages.last?.contains("unsubscribe") == true)
        }
    }

    @Test("Concurrent launches share one server and a dead server can be replaced", .timeLimit(.minutes(1)))
    func reconnects() async throws {
        try await withDriver { driver, transport, _, request in
            async let first = driver.launchSession(request)
            async let second = driver.listThreads()
            _ = try await (first, second)
            #expect(transport.startCount == 1)

            transport.close()
            for await event in driver.eventStream {
                if case .sessionExited("s", _) = event { break }
            }
            #expect(await !driver.isActive(sessionId: "s"))
            try await driver.launchSession(request)
            #expect(transport.startCount == 2)

            await driver.shutdown()
            try await driver.launchSession(request)
            #expect(await driver.isActive(sessionId: "s"))
        }
    }

    @Test("A server that dies during the handshake fails the launch", .timeLimit(.minutes(1)))
    func failsLaunchOnEarlyExit() async throws {
        try await withDriver(MockCodexTransport(answersInitialize: false)) { driver, transport, _, request in
            let launch = Task { try await driver.launchSession(request) }
            while transport.recordedMessages.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            transport.close()
            await #expect(throws: CodexDriverError.self) { try await launch.value }
        }
    }

    @Test("Finds quota in the newest rollout file and ignores windows it cannot label")
    func readsLatestRollout() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rollouts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ day: String, percent: Double, minutes: Int) throws {
            let folder = dir.appendingPathComponent("2026/12/\(day)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try """
                {"timestamp":"2026-12-28T10:00:00.000Z","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":\(percent),"window_minutes":\(minutes)}}}}
                {"timestamp":"2026-12-28T10:00:01.000Z","payload":{"type":"other"}}
                """.write(to: folder.appendingPathComponent("rollout-1.jsonl"), atomically: true, encoding: .utf8)
        }
        try write("27", percent: 90, minutes: 300)
        try write("28", percent: 1, minutes: 300)
        let quota = CodexRolloutParser.latestQuota(sessionsDirectory: dir)
        #expect(quota?.fiveHourUtilization == 0.01)
        #expect(quota?.capturedAt == Date(timeIntervalSince1970: 1_798_452_000))
        try write("29", percent: 3, minutes: 43_200)
        #expect(CodexRolloutParser.latestQuota(sessionsDirectory: dir) == nil)
    }

    @Test("Parses Codex rollout JSONL usage and rate_limits into QuotaSnapshotRecord")
    func parsesRolloutJsonlIntoQuotaSnapshot() throws {
        let rolloutLine = #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":15000,"cached_input_tokens":12000,"output_tokens":900}},"rate_limits":{"primary":{"used_percent":45,"resets_at":1798567200},"secondary":{"used_percent":18}}}}"#

        let metrics = try #require(CodexRolloutParser.parseLine(rolloutLine))
        #expect(metrics.inputTokens == 15_000)
        #expect(metrics.cachedInputTokens == 12_000)
        #expect(metrics.outputTokens == 900)

        let quota = try #require(metrics.quotaSnapshot)
        #expect(quota.provider == .codex)
        #expect(quota.fiveHourUtilization == 0.45)
        #expect(quota.sevenDayUtilization == 0.18)
        #expect(quota.resetsAt != nil)
    }
}
