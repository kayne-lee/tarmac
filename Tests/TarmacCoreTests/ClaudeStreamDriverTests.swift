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
}
