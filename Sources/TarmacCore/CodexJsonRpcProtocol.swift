import Foundation

public enum CodexApprovalDecision: String, Sendable, Equatable {
    case accept
    case acceptForSession
    case decline
    case cancel
}

public enum CodexServerMessage: Sendable, Equatable {
    case response(id: String, resultJson: String?, errorMessage: String?)
    case approvalRequest(
        id: String,
        method: String,
        threadId: String?,
        toolName: String,
        summary: String,
        rawParamsJson: String
    )
    case textDelta(threadId: String?, delta: String)
    case turnCompleted(threadId: String?, status: String)
    case notification(method: String)
}

public struct CodexRolloutMetrics: Sendable, Equatable {
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var quotaSnapshot: QuotaSnapshotRecord?

    public init(
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        quotaSnapshot: QuotaSnapshotRecord? = nil
    ) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.quotaSnapshot = quotaSnapshot
    }
}

/// JSON-RPC 2.0 NDJSON codec for `codex app-server --stdio`.
public enum CodexRpcCodec {
    public static func encodeRequest(
        id: String,
        method: String,
        params: [String: Any] = [:]
    ) throws -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        var data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    public static func encodeNotification(
        method: String,
        params: [String: Any] = [:]
    ) throws -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        var data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    public static func encodeInitialize(
        id: String,
        clientName: String = "Tarmac",
        clientVersion: String = "0.1.0"
    ) throws -> Data {
        try encodeRequest(
            id: id,
            method: "initialize",
            params: [
                "clientInfo": [
                    "name": clientName,
                    "version": clientVersion
                ]
            ]
        )
    }

    public static func encodeInitializedNotification() throws -> Data {
        try encodeNotification(method: "initialized", params: [:])
    }

    public static func encodeThreadStart(
        id: String,
        cwd: String,
        model: String,
        effort: String
    ) throws -> Data {
        var params: [String: Any] = ["cwd": cwd]
        if !model.isEmpty { params["model"] = model }
        if !effort.isEmpty { params["effort"] = effort }
        return try encodeRequest(id: id, method: "thread/start", params: params)
    }

    public static func encodeThreadResume(
        id: String,
        threadId: String,
        cwd: String,
        model: String,
        effort: String
    ) throws -> Data {
        var params: [String: Any] = [
            "threadId": threadId,
            "cwd": cwd
        ]
        if !model.isEmpty { params["model"] = model }
        if !effort.isEmpty { params["effort"] = effort }
        return try encodeRequest(id: id, method: "thread/resume", params: params)
    }

    public static func encodeThreadList(id: String) throws -> Data {
        try encodeRequest(id: id, method: "thread/list", params: [:])
    }

    public static func encodeTurnStart(
        id: String,
        threadId: String,
        prompt: String,
        effort: String
    ) throws -> Data {
        var params: [String: Any] = [
            "threadId": threadId,
            "input": [
                ["type": "text", "text": prompt]
            ]
        ]
        if !effort.isEmpty { params["effort"] = effort }
        return try encodeRequest(id: id, method: "turn/start", params: params)
    }

    public static func encodeApprovalResponse(
        id: String,
        decision: CodexApprovalDecision
    ) throws -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "decision": decision.rawValue
            ]
        ]
        var data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    public static func parseLine(_ line: String) -> CodexServerMessage? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        let idString = stringifyId(json["id"])
        let method = json["method"] as? String

        // 1. Server-initiated JSON-RPC request (has both id and method)
        if let idString, let method {
            let params = (json["params"] as? [String: Any]) ?? [:]
            if method.hasPrefix("item/") && method.hasSuffix("/requestApproval") {
                let threadId = (params["threadId"] as? String) ?? (params["thread_id"] as? String)
                let toolName = method.contains("commandExecution")
                    ? "CommandExecution"
                    : (method.contains("fileChange") ? "FileChange" : method)
                let summary = summarizeApproval(toolName: toolName, params: params)
                let rawParams = encodeJsonString(params) ?? "{}"
                return .approvalRequest(
                    id: idString,
                    method: method,
                    threadId: threadId,
                    toolName: toolName,
                    summary: summary,
                    rawParamsJson: rawParams
                )
            }
            return .notification(method: method)
        }

        // 2. Response to a client request (has id, no method)
        if let idString {
            if let errorObj = json["error"] as? [String: Any] {
                let message = (errorObj["message"] as? String) ?? "Unknown JSON-RPC error"
                return .response(id: idString, resultJson: nil, errorMessage: message)
            }
            let resultJson = json["result"].flatMap { encodeJsonString($0) }
            return .response(id: idString, resultJson: resultJson, errorMessage: nil)
        }

        // 3. Server notification (has method, no id)
        if let method {
            let params = (json["params"] as? [String: Any]) ?? [:]
            let threadId = (params["threadId"] as? String) ?? (params["thread_id"] as? String)

            if method.hasSuffix("/delta"),
               let delta = (params["delta"] as? String) ?? (params["text"] as? String)
            {
                return .textDelta(threadId: threadId, delta: delta)
            }

            if method == "turn/completed" {
                let status = (params["status"] as? String) ?? "completed"
                return .turnCompleted(threadId: threadId, status: status)
            }

            return .notification(method: method)
        }

        return nil
    }

    private static func stringifyId(_ raw: Any?) -> String? {
        if let s = raw as? String { return s }
        if let n = raw as? Int { return String(n) }
        return nil
    }

    private static func encodeJsonString(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func summarizeApproval(toolName: String, params: [String: Any]) -> String {
        if let command = params["command"] as? String {
            return "\(toolName): \(command)"
        }
        if let commandParts = params["command"] as? [String] {
            return "\(toolName): \(commandParts.joined(separator: " "))"
        }
        if let reason = params["reason"] as? String, !reason.isEmpty {
            return "\(toolName): \(reason)"
        }
        return toolName
    }
}

/// Parses Codex CLI rollout JSONL (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`)
/// into Tarmac `QuotaSnapshotRecord` and token usage telemetry.
public enum CodexRolloutParser {
    public static func parseLine(_ line: String) -> CodexRolloutMetrics? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        let payload = (json["payload"] as? [String: Any]) ?? json
        let info = (payload["info"] as? [String: Any]) ?? payload
        let totalUsage = (info["total_token_usage"] as? [String: Any])
            ?? (info["last_token_usage"] as? [String: Any])
            ?? (payload["usage"] as? [String: Any])

        let inputTokens = (totalUsage?["input_tokens"] as? Int) ?? 0
        let cachedTokens = (totalUsage?["cached_input_tokens"] as? Int) ?? 0
        let outputTokens = (totalUsage?["output_tokens"] as? Int) ?? 0

        let rateLimits = (payload["rate_limits"] as? [String: Any])
            ?? (json["rate_limits"] as? [String: Any])

        var quotaSnapshot: QuotaSnapshotRecord?
        if let rateLimits {
            let primary = rateLimits["primary"] as? [String: Any]
            let secondary = rateLimits["secondary"] as? [String: Any]
            let fiveHour = parsePercent(primary?["used_percent"] ?? rateLimits["five_hour_percent"])
            let sevenDay = parsePercent(secondary?["used_percent"] ?? rateLimits["seven_day_percent"])
            let resetsAt = parseEpochDate(primary?["resets_at"] ?? secondary?["resets_at"])

            if fiveHour != nil || sevenDay != nil {
                quotaSnapshot = QuotaSnapshotRecord(
                    provider: .codex,
                    fiveHourUtilization: fiveHour,
                    sevenDayUtilization: sevenDay,
                    resetsAt: resetsAt
                )
            }
        }

        if inputTokens == 0 && cachedTokens == 0 && outputTokens == 0 && quotaSnapshot == nil {
            return nil
        }

        return CodexRolloutMetrics(
            inputTokens: inputTokens,
            cachedInputTokens: cachedTokens,
            outputTokens: outputTokens,
            quotaSnapshot: quotaSnapshot
        )
    }

    private static func parsePercent(_ raw: Any?) -> Double? {
        if let d = raw as? Double {
            return d > 1.0 ? d / 100.0 : d
        }
        if let i = raw as? Int {
            return Double(i) / 100.0
        }
        return nil
    }

    private static func parseEpochDate(_ raw: Any?) -> Date? {
        if let d = raw as? Double {
            return d > 10_000_000_000
                ? Date(timeIntervalSince1970: d / 1000.0)
                : Date(timeIntervalSince1970: d)
        }
        if let i = raw as? Int {
            let d = Double(i)
            return d > 10_000_000_000
                ? Date(timeIntervalSince1970: d / 1000.0)
                : Date(timeIntervalSince1970: d)
        }
        return nil
    }
}
