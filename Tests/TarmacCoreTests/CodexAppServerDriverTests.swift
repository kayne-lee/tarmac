import Foundation
import Testing
@testable import TarmacCore

actor MockCodexTransport: CodexTransport {
    private var sentMessages: [String] = []
    private let continuation: AsyncStream<String>.Continuation
    private let stream: AsyncStream<String>

    init() {
        var cont: AsyncStream<String>.Continuation!
        self.stream = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    func start() async throws {}

    func send(_ data: Data) async throws {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        sentMessages.append(text)

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["method"] as? String
        else {
            return
        }

        let id = obj["id"] as? String

        switch method {
        case "initialize":
            if let id {
                continuation.yield(#"{"jsonrpc":"2.0","id":"\#(id)","result":{"serverInfo":{"name":"codex-mock"}}}"#)
            }
        case "thread/start":
            if let id {
                continuation.yield(#"{"jsonrpc":"2.0","id":"\#(id)","result":{"thread":{"id":"codex-thr-1"}}}"#)
            }
        case "thread/list":
            if let id {
                continuation.yield(#"{"jsonrpc":"2.0","id":"\#(id)","result":{"data":[{"id":"codex-thr-1"},{"id":"codex-thr-2"}]}}"#)
            }
        case "turn/start":
            if let id {
                continuation.yield(#"{"jsonrpc":"2.0","id":"\#(id)","result":{"turn":{"id":"turn-1"}}}"#)
            }
            // Simulate server-initiated approval request + streaming delta + turn completion
            continuation.yield(#"{"jsonrpc":"2.0","id":"srv-req-7","method":"item/commandExecution/requestApproval","params":{"threadId":"codex-thr-1","command":"swift test"}}"#)
            continuation.yield(#"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"codex-thr-1","delta":"Running tests..."}}"#)
            continuation.yield(#"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"codex-thr-1","status":"completed"}}"#)
        default:
            break
        }
    }

    nonisolated func incomingLines() -> AsyncStream<String> {
        stream
    }

    func close() async {
        continuation.finish()
    }

    func recordedMessages() -> [String] {
        sentMessages
    }
}

@Suite("CodexAppServerDriver")
struct CodexAppServerDriverTests {
    @Test("Performs initialize handshake, thread/start, thread/list, streaming deltas, and approval RPCs")
    func drivesMockJsonRpcLifecycle() async throws {
        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-codex-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: dbPath) }

        let db = try TarmacDatabase(path: dbPath)
        let project = ProjectRecord(id: "p1", name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)
        let session = SessionRecord(
            id: "sess-codex-1",
            projectId: project.id,
            title: "Codex test",
            provider: .codex,
            model: "gpt-5.4"
        )
        try db.upsertSession(session)

        let transport = MockCodexTransport()
        let driver = CodexAppServerDriver(transport: transport, database: db)

        let req = LaunchSessionRequest(
            sessionId: session.id,
            projectId: project.id,
            workingDirectory: "/tmp/tarmac",
            provider: .codex,
            model: "gpt-5.4",
            effortLevel: "high"
        )

        let threadId = try await driver.launchSession(req)
        #expect(threadId == "codex-thr-1")

        let listed = try await driver.listThreads()
        #expect(listed == ["codex-thr-1", "codex-thr-2"])

        let events = driver.eventStream
        let collector = Task<[AgentSessionEvent], Never> {
            var collected: [AgentSessionEvent] = []
            for await event in events {
                collected.append(event)
                if case .turnCompleted = event {
                    break
                }
            }
            return collected
        }

        try await driver.sendPrompt(sessionId: session.id, prompt: "Run the unit tests")
        let received = await collector.value

        #expect(received.count == 3)
        if case let .approvalRequested(approval) = received[0] {
            #expect(approval.requestId == "srv-req-7")
            #expect(approval.toolName == "CommandExecution")
            #expect(approval.summary == "CommandExecution: swift test")
        } else {
            Issue.record("Expected approvalRequested as first event")
        }

        if case let .textDelta(sid, delta) = received[1] {
            #expect(sid == "sess-codex-1")
            #expect(delta == "Running tests...")
        } else {
            Issue.record("Expected textDelta as second event")
        }

        // Send approval decision back over JSON-RPC
        try await driver.resolveApproval(sessionId: session.id, requestId: "srv-req-7", decision: .accept)
        let sent = await transport.recordedMessages()
        #expect(sent.contains { $0.contains(#""method":"initialize""#) })
        #expect(sent.contains { $0.contains(#""method":"initialized""#) })
        #expect(sent.contains { $0.contains(#""id":"srv-req-7""#) && $0.contains(#""decision":"accept""#) })

        let pendingInDb = try db.fetchPendingApprovals()
        #expect(pendingInDb.count == 1)

        await driver.shutdown()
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
