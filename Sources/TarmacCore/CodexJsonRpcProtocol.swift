import Foundation

public enum CodexApprovalDecision: String, Sendable, Equatable {
    case accept
    case acceptForSession
    case decline
    case cancel
}

/// A JSON-RPC id. Codex sends integers and ignores replies whose id has another JSON type.
public enum CodexRpcId: Sendable, Equatable, CustomStringConvertible {
    case int(Int)
    case string(String)

    init?(_ raw: Any?) {
        switch raw {
        case let value as String: self = .string(value)
        case let value as Int: self = .int(value)
        default: return nil
        }
    }

    var jsonValue: Any {
        switch self {
        case let .int(value): return value
        case let .string(value): return value
        }
    }

    public var description: String {
        switch self {
        case let .int(value): return String(value)
        case let .string(value): return value
        }
    }
}

public enum CodexServerMessage: Sendable, Equatable {
    case response(id: String, resultJson: String?, errorMessage: String?)
    case approvalRequest(
        id: CodexRpcId,
        method: String,
        threadId: String?,
        toolName: String,
        summary: String,
        rawParamsJson: String
    )
    /// A server request Tarmac has no UI for. It still needs a reply, or the turn hangs.
    case unsupportedRequest(id: CodexRpcId, method: String)
    /// The server no longer waits for an answer to this request.
    case requestResolved(threadId: String?, requestId: CodexRpcId)
    case textDelta(threadId: String?, itemId: String?, delta: String)
    case turnStarted(threadId: String?, turnId: String)
    case turnCompleted(threadId: String?, status: String, errorMessage: String?)
    case tokenUsage(threadId: String?, total: CodexTokenUsage, last: CodexTokenUsage)
    case rateLimits(QuotaSnapshotRecord)
    case notification(method: String)
}

public struct CodexTokenUsage: Sendable, Equatable {
    /// Includes cached tokens.
    public var inputTokens = 0
    public var cachedInputTokens = 0
    public var outputTokens = 0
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
        isReadOnly: Bool = false,
        permissionMode: PermissionMode = .supervised,
        environment: [String: String] = [:]
    ) throws -> Data {
        var params: [String: Any] = ["cwd": cwd, "config": shellConfig(environment)]
        if !model.isEmpty { params["model"] = model }
        params.merge(policy(isReadOnly, permissionMode)) { $1 }
        return try encodeRequest(id: id, method: "thread/start", params: params)
    }

    public static func encodeThreadResume(
        id: String,
        threadId: String,
        cwd: String,
        model: String,
        isReadOnly: Bool = false,
        permissionMode: PermissionMode = .supervised,
        environment: [String: String] = [:]
    ) throws -> Data {
        var params: [String: Any] = [
            "threadId": threadId,
            "cwd": cwd,
            "config": shellConfig(environment)
        ]
        if !model.isEmpty { params["model"] = model }
        params.merge(policy(isReadOnly, permissionMode)) { $1 }
        return try encodeRequest(id: id, method: "thread/resume", params: params)
    }

    /// `never` also denies requests to leave the sandbox, so no approval can widen it.
    private static func policy(_ isReadOnly: Bool, _ mode: PermissionMode) -> [String: Any] {
        if isReadOnly { return ["sandbox": "read-only", "approvalPolicy": "never"] }
        let policy = mode.codexPolicy
        return ["sandbox": policy.sandbox, "approvalPolicy": policy.approvals, "approvalsReviewer": policy.reviewer]
    }

    /// All threads share one app-server process, so per-worktree variables such as PORT_BASE go
    /// through the thread's shell config instead of the process environment.
    private static func shellConfig(_ environment: [String: String]) -> [String: Any] {
        Dictionary(uniqueKeysWithValues: environment.map { ("shell_environment_policy.set.\($0.key)", $0.value) })
    }

    public static func encodeTurnInterrupt(id: String, threadId: String, turnId: String) throws -> Data {
        try encodeRequest(id: id, method: "turn/interrupt", params: ["threadId": threadId, "turnId": turnId])
    }

    public static func encodeThreadUnsubscribe(id: String, threadId: String) throws -> Data {
        try encodeRequest(id: id, method: "thread/unsubscribe", params: ["threadId": threadId])
    }

    public static func encodeThreadList(id: String) throws -> Data {
        try encodeRequest(id: id, method: "thread/list", params: [:])
    }

    public static func encodeModelList(id: String) throws -> Data {
        try encodeRequest(id: id, method: "model/list", params: [:])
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

    /// Permission requests are answered with the granted subset, all others with a decision.
    public static func encodeApprovalResponse(
        id: CodexRpcId,
        method: String,
        paramsJson: String,
        decision: CodexApprovalDecision
    ) throws -> Data {
        guard method == "item/permissions/requestApproval" else {
            return try encodeReply(id: id, key: "result", value: ["decision": decision.rawValue])
        }
        let params = try JSONSerialization.jsonObject(with: Data(paramsJson.utf8)) as? [String: Any]
        let isGranted = decision == .accept || decision == .acceptForSession
        return try encodeReply(id: id, key: "result", value: [
            "permissions": isGranted ? params?["permissions"] ?? [:] : [:],
            "scope": decision == .acceptForSession ? "session" : "turn"
        ])
    }

    public static func encodeErrorResponse(id: CodexRpcId, message: String) throws -> Data {
        try encodeReply(id: id, key: "error", value: ["code": -32601, "message": message])
    }

    private static func encodeReply(id: CodexRpcId, key: String, value: [String: Any]) throws -> Data {
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id.jsonValue, key: value]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) + [0x0A]
    }

    public static func parseLine(_ line: String) -> CodexServerMessage? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        let rpcId = CodexRpcId(json["id"])
        let method = json["method"] as? String

        // 1. Server-initiated JSON-RPC request (has both id and method)
        if let rpcId, let method {
            let params = (json["params"] as? [String: Any]) ?? [:]
            if method.hasPrefix("item/") && method.hasSuffix("/requestApproval") {
                let threadId = (params["threadId"] as? String) ?? (params["thread_id"] as? String)
                let toolName = method.contains("commandExecution")
                    ? "CommandExecution"
                    : (method.contains("fileChange") ? "FileChange" : method)
                let summary = summarizeApproval(toolName: toolName, params: params)
                let rawParams = encodeJsonString(params) ?? "{}"
                return .approvalRequest(
                    id: rpcId,
                    method: method,
                    threadId: threadId,
                    toolName: toolName,
                    summary: summary,
                    rawParamsJson: rawParams
                )
            }
            return .unsupportedRequest(id: rpcId, method: method)
        }

        // 2. Response to a client request (has id, no method)
        if let idString = rpcId?.description {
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

            switch method {
            case "item/agentMessage/delta":
                guard let delta = params["delta"] as? String else { break }
                return .textDelta(threadId: threadId, itemId: params["itemId"] as? String, delta: delta)

            case "turn/started":
                guard let turnId = (params["turn"] as? [String: Any])?["id"] as? String else { break }
                return .turnStarted(threadId: threadId, turnId: turnId)

            case "turn/completed":
                let turn = params["turn"] as? [String: Any]
                return .turnCompleted(
                    threadId: threadId,
                    status: turn?["status"] as? String ?? "completed",
                    errorMessage: (turn?["error"] as? [String: Any])?["message"] as? String
                )

            case "serverRequest/resolved":
                guard let requestId = CodexRpcId(params["requestId"]) else { break }
                return .requestResolved(threadId: threadId, requestId: requestId)

            case "thread/tokenUsage/updated":
                guard let usage = params["tokenUsage"] as? [String: Any],
                      let total = usage["total"] as? [String: Any],
                      let last = usage["last"] as? [String: Any]
                else { break }
                func tokens(_ counts: [String: Any]) -> CodexTokenUsage {
                    CodexTokenUsage(
                        inputTokens: counts["inputTokens"] as? Int ?? 0,
                        cachedInputTokens: counts["cachedInputTokens"] as? Int ?? 0,
                        outputTokens: counts["outputTokens"] as? Int ?? 0
                    )
                }
                return .tokenUsage(threadId: threadId, total: tokens(total), last: tokens(last))

            case "account/rateLimits/updated":
                guard let limits = params["rateLimits"] as? [String: Any],
                      let snapshot = CodexRateLimits.snapshot(from: limits)
                else { break }
                return .rateLimits(snapshot)

            default:
                break
            }
            return .notification(method: method)
        }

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

/// Reads quota windows in both spellings: camelCase from app-server, snake_case from rollout files.
enum CodexRateLimits {
    static func snapshot(from limits: [String: Any], capturedAt: Date = Date()) -> QuotaSnapshotRecord? {
        // Other ids are separate per-model limits.
        guard (limits["limitId"] ?? limits["limit_id"]) as? String ?? "codex" == "codex" else { return nil }
        var snapshot = QuotaSnapshotRecord(provider: .codex, capturedAt: capturedAt)
        for (name, usualMinutes) in [("primary", 300), ("secondary", 10_080)] {
            guard let window = limits[name] as? [String: Any],
                  let percent = (window["usedPercent"] ?? window["used_percent"]) as? Double
            else { continue }
            let resetsAt = ((window["resetsAt"] ?? window["resets_at"]) as? Double).map(Date.init(timeIntervalSince1970:))
            // The slot does not say how long a window is: free plans put a 30-day one in `primary`.
            // shortcut: only 5h and 7d windows are tracked, add a column if monthly plans matter.
            switch (window["windowDurationMins"] ?? window["window_minutes"]) as? Int ?? usualMinutes {
            case 300: (snapshot.fiveHourUtilization, snapshot.resetsAt) = (percent / 100, resetsAt)
            case 10_080: (snapshot.sevenDayUtilization, snapshot.sevenDayResetsAt) = (percent / 100, resetsAt)
            default: break
            }
        }
        return snapshot.fiveHourUtilization == nil && snapshot.sevenDayUtilization == nil ? nil : snapshot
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

        let capturedAt = (json["timestamp"] as? String)
            .flatMap { try? Date($0, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }
        let quotaSnapshot = rateLimits.flatMap { CodexRateLimits.snapshot(from: $0, capturedAt: capturedAt ?? Date()) }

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

    public static func latestQuota(settings: ProviderSettings) -> QuotaSnapshotRecord? {
        let home = settings.home.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return latestQuota(sessionsDirectory: home.appendingPathComponent("sessions"))
    }

    /// Quota from the most recent rollout file, so the HUD has data before the first Codex turn.
    public static func latestQuota(
        sessionsDirectory: URL
    ) -> QuotaSnapshotRecord? {
        // <year>/<month>/<day>/rollout-<timestamp>-<id>.jsonl, so the last name at each level is newest.
        var url = sessionsDirectory
        for _ in 0..<4 {
            guard let newest = try? FileManager.default.contentsOfDirectory(atPath: url.path)
                .filter({ !$0.hasPrefix(".") }).max()
            else { return nil }
            url.appendPathComponent(newest)
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        for line in data.split(separator: 0x0A).reversed() where line.range(of: Data("\"rate_limits\"".utf8)) != nil {
            if let quota = parseLine(String(decoding: line, as: UTF8.self))?.quotaSnapshot { return quota }
        }
        return nil
    }
}
