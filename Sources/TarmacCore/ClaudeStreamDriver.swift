import Foundation

public enum ClaudeDriverError: Error, LocalizedError, Sendable {
    case sessionNotFound(String)
    case processStartFailed(String)
    case stdinWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .sessionNotFound(id):
            return "Claude session '\(id)' is not active"
        case let .processStartFailed(reason):
            return "Failed to launch claude CLI: \(reason)"
        case let .stdinWriteFailed(reason):
            return "Failed to write to claude stdin: \(reason)"
        }
    }
}

/// Drives unmodified local `claude` CLI instances over bidirectional `stream-json` stdio
/// with inline `control_request` / `control_response` permissions and live `rate_limit_event` telemetry.
public actor ClaudeStreamDriver {
    private struct ActiveProcess {
        let process: Process
        let stdinHandle: FileHandle
        let readerTask: Task<Void, Never>
        var nativeSessionId: String?
        var latestContextTokens: Int
        var pendingInputsByRequestId: [String: String]
    }

    private let database: TarmacDatabase?
    private let claudeExecutable: String
    private let overflowApiKeyProvider: (@Sendable () -> String?)?
    private var active: [String: ActiveProcess] = [:]
    private let eventContinuation: AsyncStream<AgentSessionEvent>.Continuation
    public nonisolated let eventStream: AsyncStream<AgentSessionEvent>

    public init(
        database: TarmacDatabase? = nil,
        claudeExecutable: String = "/usr/bin/env",
        overflowApiKeyProvider: (@Sendable () -> String?)? = nil
    ) {
        self.database = database
        self.claudeExecutable = claudeExecutable
        self.overflowApiKeyProvider = overflowApiKeyProvider
        var continuation: AsyncStream<AgentSessionEvent>.Continuation!
        self.eventStream = AsyncStream { continuation = $0 }
        self.eventContinuation = continuation
    }

    public func launch(_ request: LaunchSessionRequest, currentContextTokens: Int = 0) throws {
        let process = Process()
        let cliArgs = ClaudeLaunchBuilder.arguments(for: request)
        if claudeExecutable == "/usr/bin/env" {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["claude"] + cliArgs
        } else {
            process.executableURL = URL(fileURLWithPath: claudeExecutable)
            process.arguments = cliArgs
        }

        process.currentDirectoryURL = URL(fileURLWithPath: request.workingDirectory)
        let overflowKey = request.usesApiCreditOverflow ? overflowApiKeyProvider?() : nil
        process.environment = ClaudeLaunchBuilder.environment(
            request: request,
            overflowApiKey: overflowKey,
            currentContextTokens: currentContextTokens
        )

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw ClaudeDriverError.processStartFailed(error.localizedDescription)
        }

        let sessionId = request.sessionId
        let stdoutHandle = stdoutPipe.fileHandleForReading

        let readerTask = Task { [weak self] in
            do {
                for try await line in stdoutHandle.bytes.lines {
                    guard let self else { break }
                    await self.handleStdoutLine(sessionId: sessionId, line: line)
                }
            } catch {
                // Pipe closed on exit
            }
            process.waitUntilExit()
            if let self {
                await self.handleExit(sessionId: sessionId, exitCode: process.terminationStatus)
            }
        }

        active[sessionId] = ActiveProcess(
            process: process,
            stdinHandle: stdinPipe.fileHandleForWriting,
            readerTask: readerTask,
            nativeSessionId: request.nativeSessionId,
            latestContextTokens: currentContextTokens,
            pendingInputsByRequestId: [:]
        )
    }

    public func sendPrompt(sessionId: String, prompt: String) throws {
        guard let entry = active[sessionId] else {
            throw ClaudeDriverError.sessionNotFound(sessionId)
        }
        let data = try ClaudeStdinEncoder.encodeUserPrompt(prompt)
        do {
            try entry.stdinHandle.write(contentsOf: data)
        } catch {
            throw ClaudeDriverError.stdinWriteFailed(error.localizedDescription)
        }
    }

    public func resolveApproval(sessionId: String, requestId: String, allow: Bool) throws {
        guard var entry = active[sessionId] else {
            throw ClaudeDriverError.sessionNotFound(sessionId)
        }

        var updatedInput: [String: Any]?
        if allow,
           let rawInput = entry.pendingInputsByRequestId.removeValue(forKey: requestId),
           let data = rawInput.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            updatedInput = dict
        } else {
            entry.pendingInputsByRequestId.removeValue(forKey: requestId)
        }
        active[sessionId] = entry

        let data = try ClaudeStdinEncoder.encodeControlResponse(
            requestId: requestId,
            allow: allow,
            updatedInput: updatedInput
        )
        do {
            try entry.stdinHandle.write(contentsOf: data)
        } catch {
            throw ClaudeDriverError.stdinWriteFailed(error.localizedDescription)
        }
    }

    public func interrupt(sessionId: String) {
        guard let entry = active[sessionId] else { return }
        entry.process.interrupt()
    }

    public func terminate(sessionId: String) {
        guard let entry = active.removeValue(forKey: sessionId) else { return }
        try? entry.stdinHandle.close()
        if entry.process.isRunning {
            entry.process.terminate()
        }
        entry.readerTask.cancel()
    }

    public func drainAll() {
        for sessionId in Array(active.keys) {
            terminate(sessionId: sessionId)
        }
    }

    // MARK: - Event Handling

    private func handleStdoutLine(sessionId: String, line: String) {
        guard let parsed = ClaudeStreamParser.parseLine(line) else { return }

        switch parsed {
        case let .systemInit(nativeId, _):
            active[sessionId]?.nativeSessionId = nativeId

        case let .textDelta(delta):
            eventContinuation.yield(.textDelta(sessionId: sessionId, delta: delta))

        case let .controlRequest(req):
            active[sessionId]?.pendingInputsByRequestId[req.requestId] = req.toolInputJson
            let approval = PendingApprovalRecord(
                sessionId: sessionId,
                requestId: req.requestId,
                toolName: req.toolName,
                summary: req.summary,
                rawPayloadJson: req.toolInputJson,
                status: .pending
            )
            try? database?.upsertApproval(approval)
            eventContinuation.yield(.approvalRequested(approval))

        case let .rateLimit(rate):
            let snapshot = QuotaSnapshotRecord(
                provider: .claude,
                fiveHourUtilization: rate.fiveHourUtilization,
                sevenDayUtilization: rate.sevenDayUtilization,
                resetsAt: rate.resetsAt
            )
            try? database?.recordQuotaSnapshot(snapshot)
            eventContinuation.yield(.quotaUpdated(snapshot))

        case let .turnResult(result):
            if let nativeId = result.sessionId {
                active[sessionId]?.nativeSessionId = nativeId
            }
            active[sessionId]?.latestContextTokens = result.totalPromptTokens
            if !result.resultText.isEmpty || result.outputTokens > 0 {
                let message = MessageRecord(
                    sessionId: sessionId,
                    role: "assistant",
                    content: result.resultText,
                    inputTokens: result.inputTokens,
                    cacheReadTokens: result.cacheReadTokens,
                    cacheWriteTokens: result.cacheWriteTokens,
                    outputTokens: result.outputTokens,
                    costUsd: result.costUsd
                )
                try? database?.appendMessage(message)
            }
            eventContinuation.yield(.turnCompleted(sessionId: sessionId, costUsd: result.costUsd))

        case .unknown:
            break
        }
    }

    private func handleExit(sessionId: String, exitCode: Int32) {
        active.removeValue(forKey: sessionId)
        eventContinuation.yield(.sessionExited(sessionId: sessionId, exitCode: exitCode))
    }
}
