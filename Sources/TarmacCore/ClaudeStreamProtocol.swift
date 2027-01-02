import Foundation

/// Guard thresholds for Claude Haiku's 100K-token 5x long-context pricing cliff.
public enum HaikuContextGuard {
    public static let warningThresholdTokens = 80_000
    public static let hardCeilingTokens = 95_000

    public static func allowsHaikuSubagent(contextTokens: Int) -> Bool {
        contextTokens < hardCeilingTokens
    }

    public static func shouldWarn(contextTokens: Int) -> Bool {
        contextTokens >= warningThresholdTokens
    }
}

public struct ClaudeControlRequest: Sendable, Equatable {
    public var requestId: String
    public var subtype: String
    public var toolName: String
    public var toolInputJson: String
    public var summary: String

    public init(
        requestId: String,
        subtype: String,
        toolName: String,
        toolInputJson: String,
        summary: String
    ) {
        self.requestId = requestId
        self.subtype = subtype
        self.toolName = toolName
        self.toolInputJson = toolInputJson
        self.summary = summary
    }
}

public struct ClaudeRateLimitSnapshot: Sendable, Equatable {
    public var fiveHourUtilization: Double?
    public var sevenDayUtilization: Double?
    public var resetsAt: Date?
    public var sevenDayResetsAt: Date?

    public init(
        fiveHourUtilization: Double? = nil,
        sevenDayUtilization: Double? = nil,
        resetsAt: Date? = nil,
        sevenDayResetsAt: Date? = nil
    ) {
        self.fiveHourUtilization = fiveHourUtilization
        self.sevenDayUtilization = sevenDayUtilization
        self.resetsAt = resetsAt
        self.sevenDayResetsAt = sevenDayResetsAt
    }
}

public struct ClaudeTurnResult: Sendable, Equatable {
    public var sessionId: String?
    public var costUsd: Double
    public var inputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    public var outputTokens: Int
    public var isError: Bool
    public var resultText: String

    public var totalPromptTokens: Int {
        inputTokens + cacheReadTokens + cacheWriteTokens
    }

    public init(
        sessionId: String? = nil,
        costUsd: Double = 0,
        inputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        outputTokens: Int = 0,
        isError: Bool = false,
        resultText: String = ""
    ) {
        self.sessionId = sessionId
        self.costUsd = costUsd
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.outputTokens = outputTokens
        self.isError = isError
        self.resultText = resultText
    }
}

public enum ClaudeStreamEvent: Sendable, Equatable {
    case systemInit(sessionId: String, model: String?)
    /// A new model request started; carries its prompt size, i.e. the current context.
    case messageStart(contextTokens: Int)
    case textDelta(String)
    case controlRequest(ClaudeControlRequest)
    case controlCancel(requestId: String)
    case rateLimit(ClaudeRateLimitSnapshot)
    case turnResult(ClaudeTurnResult)
    case unknown(type: String)
}

/// Builds unmodified official Claude Code CLI arguments and isolated per-process environment.
public enum ClaudeLaunchBuilder {
    public static func arguments(
        for request: LaunchSessionRequest, settings: ProviderSettings = ProviderSettings()
    ) -> [String] {
        // The user's own arguments go first, so a repeated option cannot undo one Tarmac relies on.
        // A reviewer gets none of them: some lift restrictions.
        var args = (request.isReadOnly ? [] : settings.launchArgumentList) + [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
            // shortcut: Claude asks in plain text instead, until Tarmac can show and answer its questions.
            "--disallowedTools", "AskUserQuestion"
        ]
        if request.isReadOnly {
            // Without Bash, edits or MCP servers there is nothing left that can write.
            args += ["--tools", "Read,Glob,Grep", "--strict-mcp-config"]
        }
        args += ["--permission-mode", (request.isReadOnly ? .supervised : request.permissionMode).claudeMode]
        if let tokens = settings.validAutoCompactTokens {
            args += ["--autocompact", String(tokens)]
        }
        if !request.model.isEmpty {
            args += ["--model", request.model]
        }
        if let nativeId = request.nativeSessionId, !nativeId.isEmpty {
            args += ["--resume", nativeId]
        }
        return args
    }

    /// Constructs the child-process environment:
    /// - Strips `ANTHROPIC_API_KEY` for interactive subscription OAuth sessions
    /// - Injects per-process Keychain `ANTHROPIC_API_KEY` only when `usesApiCreditOverflow == true`
    /// - Locks `CLAUDE_CODE_EFFORT_LEVEL` per-process to prevent global `/effort` cache nukes
    /// - Sets `CLAUDE_CODE_SUBAGENT_MODEL=haiku` only when `currentContextTokens < 95K`
    public static func environment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        request: LaunchSessionRequest,
        settings: ProviderSettings = ProviderSettings(),
        overflowApiKey: String? = nil,
        enableHaikuSubagents: Bool = true,
        currentContextTokens: Int = 0
    ) -> [String: String] {
        var env = base
        for (k, v) in request.extraEnvironment {
            env[k] = v
        }

        if let home = settings.home { env["CLAUDE_CONFIG_DIR"] = home }

        // Without overflow, any inherited key must go so the CLI uses the Claude subscription.
        env["ANTHROPIC_API_KEY"] = request.usesApiCreditOverflow ? overflowApiKey : nil

        if !request.effortLevel.isEmpty {
            env["CLAUDE_CODE_EFFORT_LEVEL"] = request.effortLevel
        }

        if enableHaikuSubagents && HaikuContextGuard.allowsHaikuSubagent(contextTokens: currentContextTokens) {
            env["CLAUDE_CODE_SUBAGENT_MODEL"] = "haiku"
        } else {
            env.removeValue(forKey: "CLAUDE_CODE_SUBAGENT_MODEL")
        }

        return env
    }
}

/// Parses NDJSON lines emitted by `claude -p --output-format stream-json --verbose --include-partial-messages`.
public enum ClaudeStreamParser {
    public static func parseLine(_ line: String) -> ClaudeStreamEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else {
            return nil
        }

        switch type {
        case "system":
            if let sessionId = json["session_id"] as? String {
                let model = json["model"] as? String
                return .systemInit(sessionId: sessionId, model: model)
            }
            return .unknown(type: type)

        case "stream_event":
            // Subagent output belongs to a tool call, not to this conversation.
            if json["parent_tool_use_id"] is String { return .unknown(type: type) }
            if let event = json["event"] as? [String: Any],
               event["type"] as? String == "message_start",
               let message = event["message"] as? [String: Any]
            {
                let usage = message["usage"] as? [String: Any]
                let tokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .reduce(0) { $0 + (usage?[$1] as? Int ?? 0) }
                return .messageStart(contextTokens: tokens)
            }
            if let event = json["event"] as? [String: Any],
               let eventType = event["type"] as? String,
               eventType == "content_block_delta",
               let delta = event["delta"] as? [String: Any],
               let deltaType = delta["type"] as? String,
               deltaType == "text_delta",
               let text = delta["text"] as? String
            {
                return .textDelta(text)
            }
            return .unknown(type: type)

        case "control_request":
            guard let requestId = json["request_id"] as? String,
                  let req = json["request"] as? [String: Any]
            else {
                return .unknown(type: type)
            }
            let subtype = (req["subtype"] as? String) ?? "can_use_tool"
            let toolName = (req["tool_name"] as? String) ?? "unknown_tool"
            let inputObj = req["input"] ?? [:]
            let inputJson: String
            if JSONSerialization.isValidJSONObject(inputObj),
               let encoded = try? JSONSerialization.data(withJSONObject: inputObj, options: [.sortedKeys]),
               let str = String(data: encoded, encoding: .utf8)
            {
                inputJson = str
            } else {
                inputJson = "{}"
            }
            let summary = summarizeToolRequest(toolName: toolName, input: inputObj as? [String: Any])
            return .controlRequest(
                ClaudeControlRequest(
                    requestId: requestId,
                    subtype: subtype,
                    toolName: toolName,
                    toolInputJson: inputJson,
                    summary: summary
                )
            )

        case "control_cancel_request":
            guard let requestId = json["request_id"] as? String else { return .unknown(type: type) }
            return .controlCancel(requestId: requestId)

        case "rate_limit_event":
            let snapshot = parseRateLimit(from: json)
            return .rateLimit(snapshot)

        case "result":
            let usage = json["usage"] as? [String: Any]
            let cost = (json["total_cost_usd"] as? Double)
                ?? (json["cost_usd"] as? Double)
                ?? 0
            let result = ClaudeTurnResult(
                sessionId: json["session_id"] as? String,
                costUsd: cost,
                inputTokens: (usage?["input_tokens"] as? Int) ?? 0,
                cacheReadTokens: (usage?["cache_read_input_tokens"] as? Int) ?? 0,
                cacheWriteTokens: (usage?["cache_creation_input_tokens"] as? Int) ?? 0,
                outputTokens: (usage?["output_tokens"] as? Int) ?? 0,
                isError: (json["is_error"] as? Bool) ?? false,
                resultText: (json["result"] as? String) ?? ""
            )
            return .turnResult(result)

        default:
            return .unknown(type: type)
        }
    }

    private static func parseRateLimit(from json: [String: Any]) -> ClaudeRateLimitSnapshot {
        var windows = (json["rate_limits"] as? [String: Any]) ?? json
        // The CLI reports one window per event. Exact names only: `seven_day_opus` and similar
        // are separate per-model limits, not the overall weekly one.
        if let info = json["rate_limit_info"] as? [String: Any], let kind = info["rateLimitType"] as? String {
            windows[kind] = info
        }
        let fiveHour = windows["five_hour"] as? [String: Any] ?? [:]
        let sevenDay = windows["seven_day"] as? [String: Any] ?? [:]
        return ClaudeRateLimitSnapshot(
            fiveHourUtilization: extractUtilization(from: fiveHour),
            sevenDayUtilization: extractUtilization(from: sevenDay),
            resetsAt: extractDate(from: fiveHour["resetsAt"] ?? fiveHour["resets_at"]),
            sevenDayResetsAt: extractDate(from: sevenDay["resetsAt"] ?? sevenDay["resets_at"])
        )
    }

    /// `utilization` is a 0-1 fraction and `used_percentage` is 0-100. The field name decides the
    /// scale, because a value of 1 is valid on both.
    private static func extractUtilization(from window: [String: Any]) -> Double? {
        (window["utilization"] as? Double) ?? (window["used_percentage"] as? Double).map { $0 / 100 }
    }

    private static func extractDate(from raw: Any?) -> Date? {
        if let ts = raw as? Double {
            return ts > 10_000_000_000
                ? Date(timeIntervalSince1970: ts / 1000.0)
                : Date(timeIntervalSince1970: ts)
        }
        if let tsInt = raw as? Int {
            let ts = Double(tsInt)
            return ts > 10_000_000_000
                ? Date(timeIntervalSince1970: ts / 1000.0)
                : Date(timeIntervalSince1970: ts)
        }
        if let str = raw as? String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: str) { return d }
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: str)
        }
        return nil
    }

    private static func summarizeToolRequest(toolName: String, input: [String: Any]?) -> String {
        guard let input else { return toolName }
        if let cmd = input["command"] as? String {
            return "\(toolName): \(cmd)"
        }
        if let path = (input["file_path"] as? String) ?? (input["path"] as? String) {
            return "\(toolName): \(path)"
        }
        return toolName
    }
}

/// Encodes outbound NDJSON messages written to Claude Code's `stdin`.
public enum ClaudeStdinEncoder {
    public static func encodeUserPrompt(_ prompt: String) throws -> Data {
        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [
                    ["type": "text", "text": prompt]
                ]
            ]
        ]
        return try encodeLine(payload)
    }

    public static func encodeInterrupt(requestId: String) throws -> Data {
        try encodeLine([
            "type": "control_request",
            "request_id": requestId,
            "request": ["subtype": "interrupt"]
        ])
    }

    /// Answers a control request Tarmac cannot serve, so the CLI does not wait forever.
    public static func encodeControlError(requestId: String, message: String) throws -> Data {
        try encodeLine([
            "type": "control_response",
            "response": ["subtype": "error", "request_id": requestId, "error": message]
        ])
    }

    private static func encodeLine(_ payload: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) + [0x0A]
    }

    public static func encodeControlResponse(
        requestId: String,
        allow: Bool,
        updatedInput: [String: Any]? = nil,
        denyMessage: String = "Denied by user in Tarmac Attention Inbox"
    ) throws -> Data {
        var innerResponse: [String: Any] = [
            "behavior": allow ? "allow" : "deny"
        ]
        if allow {
            innerResponse["updatedInput"] = updatedInput ?? [:]
        } else {
            innerResponse["message"] = denyMessage
        }

        let payload: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestId,
                "response": innerResponse
            ]
        ]
        return try encodeLine(payload)
    }
}
