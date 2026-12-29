import Foundation
import Testing
@testable import TarmacCore

@Suite("ClaudeStreamDriver")
struct ClaudeStreamDriverTests {
    @Test("Builds subscription vs API-credit overflow environments with effort lock and <100K Haiku guard")
    func buildsCacheSafeEnvironment() {
        let baseEnv = [
            "PATH": "/usr/bin:/bin",
            "ANTHROPIC_API_KEY": "sk-ant-should-be-stripped"
        ]

        // 1. Subscription session under 100K context: strips API key, pins effort, enables Haiku subagents
        let subRequest = LaunchSessionRequest(
            sessionId: "s1",
            projectId: "p1",
            workingDirectory: "/tmp",
            provider: .claude,
            model: "claude-opus-4-6",
            effortLevel: "high",
            usesApiCreditOverflow: false
        )
        let subEnv = ClaudeLaunchBuilder.environment(
            base: baseEnv,
            request: subRequest,
            overflowApiKey: "sk-ant-overflow",
            currentContextTokens: 42_000
        )
        #expect(subEnv["ANTHROPIC_API_KEY"] == nil)
        #expect(subEnv["CLAUDE_CODE_EFFORT_LEVEL"] == "high")
        #expect(subEnv["CLAUDE_CODE_SUBAGENT_MODEL"] == "haiku")

        // 2. Context >= 95K trips the <100K Haiku 5x pricing cliff guard
        let highCtxEnv = ClaudeLaunchBuilder.environment(
            base: baseEnv,
            request: subRequest,
            currentContextTokens: 96_000
        )
        #expect(highCtxEnv["CLAUDE_CODE_SUBAGENT_MODEL"] == nil)

        // 3. Console credit overflow session injects per-process Keychain API key
        var overflowReq = subRequest
        overflowReq.usesApiCreditOverflow = true
        let overflowEnv = ClaudeLaunchBuilder.environment(
            base: baseEnv,
            request: overflowReq,
            overflowApiKey: "sk-ant-console-100",
            currentContextTokens: 10_000
        )
        #expect(overflowEnv["ANTHROPIC_API_KEY"] == "sk-ant-console-100")

        // 4. CLI args include stream-json + stdio permission prompt tool + resume
        var resumeReq = subRequest
        resumeReq.nativeSessionId = "sess-abc-123"
        let args = ClaudeLaunchBuilder.arguments(for: resumeReq)
        #expect(args.contains("--input-format"))
        #expect(args.contains("--output-format"))
        #expect(args.contains("stream-json"))
        #expect(args.contains("--permission-prompt-tool"))
        #expect(args.contains("stdio"))
        #expect(args.contains("--resume"))
        #expect(args.contains("sess-abc-123"))
    }

    @Test("Parses captured stream_event, control_request, rate_limit_event, and result NDJSON fixtures")
    func parsesStreamJsonFixtures() throws {
        let fixtures = [
            #"{"type":"system","subtype":"init","session_id":"claude-sess-42","model":"claude-opus-4-6"}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello, Tarmac!"}}}"#,
            #"{"type":"control_request","request_id":"req-99","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"swift test"}}}"#,
            #"{"type":"rate_limit_event","rate_limits":{"five_hour":{"used_percentage":64,"resets_at":"2026-12-29T18:00:00Z"},"seven_day":{"used_percentage":28}}}"#,
            #"{"type":"result","subtype":"success","session_id":"claude-sess-42","total_cost_usd":0.042,"is_error":false,"result":"All tests pass.","usage":{"input_tokens":1200,"cache_read_input_tokens":84000,"cache_creation_input_tokens":2000,"output_tokens":350}}"#
        ]

        let events = fixtures.compactMap { ClaudeStreamParser.parseLine($0) }
        #expect(events.count == 5)

        #expect(events[0] == .systemInit(sessionId: "claude-sess-42", model: "claude-opus-4-6"))
        #expect(events[1] == .textDelta("Hello, Tarmac!"))

        if case let .controlRequest(req) = events[2] {
            #expect(req.requestId == "req-99")
            #expect(req.toolName == "Bash")
            #expect(req.summary == "Bash: swift test")
        } else {
            Issue.record("Expected controlRequest event")
        }

        if case let .rateLimit(rate) = events[3] {
            #expect(rate.fiveHourUtilization == 0.64)
            #expect(rate.sevenDayUtilization == 0.28)
            #expect(rate.resetsAt != nil)
        } else {
            Issue.record("Expected rateLimit event")
        }

        if case let .turnResult(res) = events[4] {
            #expect(res.sessionId == "claude-sess-42")
            #expect(res.costUsd == 0.042)
            #expect(res.cacheReadTokens == 84_000)
            #expect(res.totalPromptTokens == 87_200)
        } else {
            Issue.record("Expected turnResult event")
        }
    }

    @Test("Encodes control_response allow and deny frames cleanly for stdin")
    func encodesControlResponses() throws {
        let allowData = try ClaudeStdinEncoder.encodeControlResponse(
            requestId: "req-99",
            allow: true,
            updatedInput: ["command": "swift test"]
        )
        let allowJson = try #require(
            try JSONSerialization.jsonObject(with: allowData) as? [String: Any]
        )
        #expect(allowJson["type"] as? String == "control_response")
        let responseObj = try #require(allowJson["response"] as? [String: Any])
        #expect(responseObj["request_id"] as? String == "req-99")
        let inner = try #require(responseObj["response"] as? [String: Any])
        #expect(inner["behavior"] as? String == "allow")

        let denyData = try ClaudeStdinEncoder.encodeControlResponse(
            requestId: "req-100",
            allow: false,
            denyMessage: "Blocked destructive rm"
        )
        let denyJson = try #require(
            try JSONSerialization.jsonObject(with: denyData) as? [String: Any]
        )
        let denyOuter = try #require(denyJson["response"] as? [String: Any])
        let denyInner = try #require(denyOuter["response"] as? [String: Any])
        #expect(denyInner["behavior"] as? String == "deny")
        #expect(denyInner["message"] as? String == "Blocked destructive rm")
    }

    @Test("Scales quota by field name and ignores per-model weekly limits")
    func parsesRateLimitInfo() {
        func parse(_ info: String) -> ClaudeRateLimitSnapshot? {
            let line = #"{"type":"rate_limit_event","rate_limit_info":\#(info)}"#
            guard case let .rateLimit(rate)? = ClaudeStreamParser.parseLine(line) else { return nil }
            return rate
        }
        let full = parse(#"{"rateLimitType":"five_hour","utilization":1,"resetsAt":1798567200}"#)
        #expect(full?.fiveHourUtilization == 1)
        #expect(full?.resetsAt == Date(timeIntervalSince1970: 1_798_567_200))
        #expect(parse(#"{"rateLimitType":"five_hour","used_percentage":1}"#)?.fiveHourUtilization == 0.01)
        #expect(parse(#"{"rateLimitType":"seven_day","utilization":0.5}"#)?.sevenDayUtilization == 0.5)
        #expect(parse(#"{"rateLimitType":"seven_day_opus","utilization":0.9}"#) == ClaudeRateLimitSnapshot())
    }

    // MARK: - Driver against a scripted CLI

    /// Runs `body` with a driver whose `claude` is the given shell script.
    private func withDriver(
        _ script: String,
        apiKey: String? = nil,
        _ body: (ClaudeStreamDriver, TarmacDatabase, LaunchSessionRequest) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appendingPathComponent("claude")
        try "#!/bin/sh\n\(script)\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        let db = try TarmacDatabase(path: dir.appendingPathComponent("t.sqlite").path)
        try db.upsertProject(ProjectRecord(id: "p", name: "P", rootPath: dir.path))
        for id in ["s", "s2"] {
            try db.upsertSession(SessionRecord(id: id, projectId: "p", title: id, provider: .claude, model: "opus"))
        }
        let driver = ClaudeStreamDriver(database: db, claudeExecutable: cli.path, overflowApiKeyProvider: { apiKey })
        let request = LaunchSessionRequest(
            sessionId: "s", projectId: "p", workingDirectory: dir.path, provider: .claude, model: "opus"
        )
        try await body(driver, db, request)
        await driver.drainAll()
    }

    private func events(
        _ driver: ClaudeStreamDriver,
        until isLast: (AgentSessionEvent) -> Bool
    ) async -> [AgentSessionEvent] {
        var seen: [AgentSessionEvent] = []
        for await event in driver.eventStream {
            seen.append(event)
            if isLast(event) { break }
        }
        return seen
    }

    @Test("Round-trips a turn: approval, reply on stdin, native id, context and per-turn cost", .timeLimit(.minutes(1)))
    func drivesFullTurn() async throws {
        // Large stderr first: an undrained pipe would hang the CLI here.
        let script = #"""
        head -c 200000 /dev/zero | tr '\0' 'x' >&2
        echo '{"type":"system","subtype":"init","session_id":"native-1"}'
        cost=0
        while read -r line; do
          echo '{"type":"stream_event","event":{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":120000}}}}'
          printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a\342\200\250b"}}}\n'
          echo '{"type":"control_request","request_id":"r0","request":{"subtype":"mystery"}}'
          read -r err; echo "$err" >> replies
          echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
          read -r reply; echo "$reply" >> replies
          cost=$((cost + 1))
          echo '{"type":"result","total_cost_usd":'$cost',"result":"b","usage":{"output_tokens":3}}'
        done
        """#
        try await withDriver(script) { driver, db, request in
            try await driver.launch(request)
            await #expect(throws: ClaudeDriverError.self) { try await driver.launch(request) }

            for _ in 1...2 {
                try await driver.sendPrompt(sessionId: "s", prompt: "go")
                _ = await events(driver) { if case .approvalRequested = $0 { true } else { false } }
                #expect(try db.fetchPendingApprovals().count == 1)
                try await driver.resolveApproval(sessionId: "s", requestId: "r1", allow: true)
                #expect(try db.fetchPendingApprovals().isEmpty)
                let rest = await events(driver) { if case .turnCompleted = $0 { true } else { false } }
                guard case let .turnCompleted(_, cost, failed)? = rest.last else { return }
                #expect(cost == 1)
                #expect(!failed)
            }

            let replies = try String(contentsOfFile: request.workingDirectory + "/replies", encoding: .utf8)
                .split(separator: "\n")
            #expect(replies[0].contains(#""subtype":"error""#))
            #expect(replies[1].contains(#""updatedInput":{"command":"ls"}"#))
            #expect(try db.fetchMessages(sessionId: "s").map(\.content) == ["a\u{2028}b", "a\u{2028}b"])
            let session = try #require(try db.fetchSession(id: "s"))
            #expect(session.nativeSessionId == "native-1")
            #expect(session.contextTokens == 120_005)
        }
    }

    @Test("Resuming bills only the new turn, and stopping a turn is not a failure", .timeLimit(.minutes(1)))
    func resumesCost() async throws {
        let script = #"""
        while read -r line; do echo '{"type":"result","total_cost_usd":5,"is_error":true,"result":"x"}'; done
        """#
        try await withDriver(script) { driver, db, request in
            func nextTurn(_ trigger: () async throws -> Void) async throws -> (cost: Double, failed: Bool) {
                try await trigger()
                let last = await events(driver) { if case .turnCompleted = $0 { true } else { false } }.last
                guard case let .turnCompleted(_, cost, failed)? = last else { return (-1, false) }
                return (cost, failed)
            }
            var resume = request
            resume.nativeSessionId = "native-1"
            for (known, expected) in [(nil, 0.0), (4.0, 1.0), (9.0, 5.0)] {
                try db.updateSession(id: "s") { $0.nativeCostUsd = known }
                try await driver.launch(resume)
                let turn = try await nextTurn { try await driver.sendPrompt(sessionId: "s", prompt: "go") }
                #expect(turn.cost == expected)
                #expect(turn.failed)
                #expect(try db.fetchSession(id: "s")?.nativeCostUsd == 5)
                await driver.terminate(sessionId: "s")
            }
            try await driver.launch(resume)
            #expect(try await !nextTurn { try await driver.interrupt(sessionId: "s") }.failed)
        }
    }

    @Test("A quiet session does not delay another one", .timeLimit(.minutes(1)))
    func readsSessionsIndependently() async throws {
        try await withDriver(#"[ "$TARMAC_QUIET" ] && sleep 5; echo '{"type":"result","result":"hi"}'; sleep 5"#) { driver, _, request in
            var quiet = request
            quiet.extraEnvironment = ["TARMAC_QUIET": "1"]
            var loud = request
            loud.sessionId = "s2"
            let start = Date()
            try await driver.launch(quiet)
            try await driver.launch(loud)
            _ = await events(driver) { if case .turnCompleted("s2", _, _) = $0 { true } else { false } }
            #expect(Date().timeIntervalSince(start) < 4)
        }
    }

    @Test("A dead CLI reports its error, cancels approvals and rejects prompts without SIGPIPE", .timeLimit(.minutes(1)))
    func handlesExit() async throws {
        let script = #"""
        exec 0<&-
        echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}'
        sleep 1; echo "No conversation found" >&2; exit 7
        """#
        try await withDriver(script) { driver, db, request in
            try await driver.launch(request)
            _ = await events(driver) { if case .approvalRequested = $0 { true } else { false } }
            await #expect(throws: ClaudeDriverError.self) { try await driver.sendPrompt(sessionId: "s", prompt: "hi") }
            let last = await events(driver) { if case .sessionExited = $0 { true } else { false } }.last
            guard case .sessionExited("s", 7)? = last else { Issue.record("expected exit code 7"); return }
            #expect(try db.fetchPendingApprovals().isEmpty)
            #expect(try db.fetchMessages(sessionId: "s").last?.content.contains("No conversation found") == true)

            // Relaunching the same session right after ending it keeps the new process.
            try await driver.launch(request)
            await driver.terminate(sessionId: "s")
            try await driver.launch(request)
            try await Task.sleep(for: .milliseconds(300))
            #expect(await driver.isActive(sessionId: "s"))
        }
    }

    @Test("Overflow without a Keychain key refuses to launch")
    func refusesOverflowWithoutKey() async throws {
        try await withDriver("exit 0") { driver, _, request in
            var overflow = request
            overflow.usesApiCreditOverflow = true
            await #expect(throws: ClaudeDriverError.self) { try await driver.launch(overflow) }
        }
    }

    @Test("Quota windows reported separately are merged until they reset")
    func mergesQuotaWindows() async throws {
        try await withDriver("exit 0") { _, db, _ in
            let now = Date()
            try db.recordQuotaSnapshot(QuotaSnapshotRecord(
                provider: .claude, fiveHourUtilization: 0.9, resetsAt: now.addingTimeInterval(60), capturedAt: now
            ))
            try db.recordQuotaSnapshot(QuotaSnapshotRecord(
                provider: .claude, sevenDayUtilization: 0.3, capturedAt: now.addingTimeInterval(1)
            ))
            #expect(try db.latestQuotaSnapshot(provider: .claude)?.fiveHourUtilization == 0.9)
            let later = try db.recordQuotaSnapshot(QuotaSnapshotRecord(
                provider: .claude, sevenDayUtilization: 0.4, capturedAt: now.addingTimeInterval(120)
            ))
            #expect(later.fiveHourUtilization == nil)
        }
    }
}
