import Foundation

public enum ClaudeDriverError: Error, LocalizedError, Sendable {
    case sessionNotFound(String)
    case processStartFailed(String)
    case stdinWriteFailed(String)
    case alreadyRunning(String)
    case missingConsoleApiKey

    public var errorDescription: String? {
        switch self {
        case let .sessionNotFound(id):
            return "Claude session '\(id)' is not active"
        case let .processStartFailed(reason):
            return "Failed to launch claude CLI: \(reason)"
        case let .stdinWriteFailed(reason):
            return "Failed to write to claude stdin: \(reason)"
        case let .alreadyRunning(id):
            return "Claude session '\(id)' is already running"
        case .missingConsoleApiKey:
            return "Credit overflow needs a Console API key in the Keychain"
        }
    }
}

/// Drives unmodified local `claude` CLI instances over bidirectional `stream-json` stdio
/// with inline `control_request` / `control_response` permissions and live `rate_limit_event` telemetry.
public actor ClaudeStreamDriver {
    private struct ActiveProcess {
        let process: StdioProcess
        var toolInputsByRequestId: [String: String] = [:]
        /// `total_cost_usd` counts up over the whole session, also across `--resume`.
        /// Nil when resuming a session whose total Tarmac never saw.
        var reportedCostUsd: Double?
        var turnText = ""
        var isInterrupted = false
    }

    private let database: TarmacDatabase?
    private let claudeExecutable: String
    private let settings: @Sendable () -> ProviderSettings
    private let overflowApiKeyProvider: @Sendable () -> String?
    private var active: [String: ActiveProcess] = [:]
    private var interruptCount = 0
    private let eventContinuation: AsyncStream<AgentSessionEvent>.Continuation
    public nonisolated let eventStream: AsyncStream<AgentSessionEvent>

    public init(
        database: TarmacDatabase? = nil,
        claudeExecutable: String = "claude",
        settings: @escaping @Sendable () -> ProviderSettings = { ProviderSettings() },
        overflowApiKeyProvider: @escaping @Sendable () -> String? = { ConsoleKeychain.apiKey() }
    ) {
        self.database = database
        self.claudeExecutable = claudeExecutable
        self.settings = settings
        self.overflowApiKeyProvider = overflowApiKeyProvider
        (eventStream, eventContinuation) = AsyncStream.makeStream()
    }

    public func launch(_ request: LaunchSessionRequest) throws {
        let sessionId = request.sessionId
        guard active[sessionId] == nil else { throw ClaudeDriverError.alreadyRunning(sessionId) }

        var overflowKey: String?
        if request.usesApiCreditOverflow {
            overflowKey = overflowApiKeyProvider()
            // Never fall back to the subscription: the user asked for this run to be billed elsewhere.
            guard overflowKey?.isEmpty == false else { throw ClaudeDriverError.missingConsoleApiKey }
        }
        let session = try database?.fetchSession(id: sessionId)
        let contextTokens = session?.contextTokens ?? 0
        let isResuming = request.nativeSessionId?.isEmpty == false
        let isUnknownContext = isResuming && contextTokens == 0

        let settings = settings()
        let process: StdioProcess
        do {
            process = try StdioProcess(
                tool: settings.executable ?? claudeExecutable,
                arguments: ClaudeLaunchBuilder.arguments(for: request, settings: settings),
                workingDirectory: request.workingDirectory,
                environment: ClaudeLaunchBuilder.environment(
                    request: request,
                    settings: settings,
                    overflowApiKey: overflowKey,
                    enableHaikuSubagents: !isUnknownContext,
                    currentContextTokens: contextTokens
                )
            )
        } catch {
            throw ClaudeDriverError.processStartFailed(error.localizedDescription)
        }
        active[sessionId] = ActiveProcess(process: process, reportedCostUsd: isResuming ? session?.nativeCostUsd : 0)

        Task { [weak self] in
            for await line in process.lines {
                await self?.handleStdoutLine(sessionId: sessionId, process: process, line: line)
            }
            let exitCode = await process.waitForExit()
            await self?.handleExit(sessionId: sessionId, process: process, exitCode: exitCode)
        }
    }

    public func isActive(sessionId: String) -> Bool {
        active[sessionId] != nil
    }

    public func sendPrompt(sessionId: String, prompt: String) throws {
        try write(ClaudeStdinEncoder.encodeUserPrompt(prompt), to: sessionId)
    }

    public func resolveApproval(sessionId: String, requestId: String, allow: Bool) throws {
        let input = active[sessionId]?.toolInputsByRequestId[requestId]
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        try write(
            ClaudeStdinEncoder.encodeControlResponse(requestId: requestId, allow: allow, updatedInput: input),
            to: sessionId
        )
        active[sessionId]?.toolInputsByRequestId[requestId] = nil
        try database?.closeApprovals(sessionId: sessionId, requestId: requestId, as: allow ? .allowed : .denied)
    }

    /// Stops the current turn. The session stays alive for the next prompt.
    public func interrupt(sessionId: String) throws {
        interruptCount += 1
        try write(ClaudeStdinEncoder.encodeInterrupt(requestId: "tarmac-interrupt-\(interruptCount)"), to: sessionId)
        active[sessionId]?.isInterrupted = true
    }

    /// Ends the process on purpose and waits for it, so no `sessionExited` event follows.
    public func terminate(sessionId: String) async {
        guard let entry = active.removeValue(forKey: sessionId) else { return }
        savePartialTurn(entry, sessionId: sessionId)
        try? database?.closeApprovals(sessionId: sessionId, as: .cancelled)
        await entry.process.stop()
    }

    public func drainAll() async {
        await withTaskGroup(of: Void.self) { group in
            for sessionId in Array(active.keys) {
                group.addTask { await self.terminate(sessionId: sessionId) }
            }
        }
    }

    private func write(_ data: Data, to sessionId: String) throws {
        guard let entry = active[sessionId] else { throw ClaudeDriverError.sessionNotFound(sessionId) }
        do {
            try entry.process.write(data)
        } catch {
            throw ClaudeDriverError.stdinWriteFailed(error.localizedDescription)
        }
    }

    private func savePartialTurn(_ entry: ActiveProcess, sessionId: String) {
        guard !entry.turnText.isEmpty else { return }
        try? database?.appendMessage(MessageRecord(sessionId: sessionId, role: "assistant", content: entry.turnText))
    }

    // MARK: - Event Handling

    private func handleStdoutLine(sessionId: String, process: StdioProcess, line: String) {
        // Lines still buffered from a terminated process must not touch its replacement.
        guard active[sessionId]?.process === process, let parsed = ClaudeStreamParser.parseLine(line) else { return }

        switch parsed {
        case let .systemInit(nativeId, model):
            // Keeping the resolved model stops a changed CLI default from switching a warm session.
            try? database?.updateSession(id: sessionId) {
                $0.nativeSessionId = nativeId
                if let model, !model.isEmpty { $0.model = model }
            }

        case let .messageStart(contextTokens):
            if contextTokens > 0 {
                try? database?.updateSession(id: sessionId) { $0.contextTokens = contextTokens }
            }
            if active[sessionId]?.turnText.isEmpty == false {
                appendText("\n\n", sessionId: sessionId)
            }

        case let .textDelta(delta):
            appendText(delta, sessionId: sessionId)

        case let .controlRequest(req):
            guard req.subtype == "can_use_tool" else {
                if let reply = try? ClaudeStdinEncoder.encodeControlError(
                    requestId: req.requestId,
                    message: "Tarmac does not support '\(req.subtype)'"
                ) { try? write(reply, to: sessionId) }
                return
            }
            active[sessionId]?.toolInputsByRequestId[req.requestId] = req.toolInputJson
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

        case let .controlCancel(requestId):
            active[sessionId]?.toolInputsByRequestId[requestId] = nil
            try? database?.closeApprovals(sessionId: sessionId, requestId: requestId, as: .cancelled)
            eventContinuation.yield(.approvalCancelled(sessionId: sessionId, requestId: requestId))

        case let .rateLimit(rate):
            guard rate.fiveHourUtilization != nil || rate.sevenDayUtilization != nil else { return }
            var snapshot = QuotaSnapshotRecord(
                provider: .claude,
                fiveHourUtilization: rate.fiveHourUtilization,
                sevenDayUtilization: rate.sevenDayUtilization,
                resetsAt: rate.resetsAt,
                sevenDayResetsAt: rate.sevenDayResetsAt
            )
            snapshot = (try? database?.recordQuotaSnapshot(snapshot)) ?? snapshot
            eventContinuation.yield(.quotaUpdated(snapshot))

        case let .turnResult(result):
            let entry = active[sessionId]
            // An unknown starting total would bill this turn for the whole session, so count 0 once.
            let previous = entry?.reportedCostUsd ?? result.costUsd
            // A lower total means the CLI started counting again.
            let costUsd = result.costUsd < previous ? result.costUsd : result.costUsd - previous
            active[sessionId]?.reportedCostUsd = result.costUsd
            active[sessionId]?.turnText = ""
            active[sessionId]?.isInterrupted = false
            let session = try? database?.fetchSession(id: sessionId)
            try? database?.updateSession(id: sessionId) {
                $0.nativeCostUsd = result.costUsd
                $0.coldTokens = 0
            }

            let text = entry?.turnText.isEmpty == false ? entry!.turnText : result.resultText
            if !text.isEmpty || result.outputTokens > 0 {
                try? database?.appendMessage(MessageRecord(
                    sessionId: sessionId,
                    role: "assistant",
                    content: text,
                    inputTokens: result.inputTokens,
                    cacheReadTokens: result.cacheReadTokens,
                    cacheWriteTokens: result.cacheWriteTokens,
                    outputTokens: result.outputTokens,
                    costUsd: costUsd,
                    model: session?.model ?? "",
                    coldWriteTokens: min(session?.coldTokens ?? 0, result.cacheWriteTokens)
                ))
            }
            eventContinuation.yield(.turnCompleted(sessionId: sessionId, costUsd: costUsd, failed: result.isError && entry?.isInterrupted != true))

        case .unknown:
            break
        }
    }

    private func appendText(_ text: String, sessionId: String) {
        active[sessionId]?.turnText += text
        eventContinuation.yield(.textDelta(sessionId: sessionId, delta: text))
    }

    private func handleExit(sessionId: String, process: StdioProcess, exitCode: Int32) {
        guard let entry = active[sessionId], entry.process === process else { return }
        active[sessionId] = nil
        savePartialTurn(entry, sessionId: sessionId)
        if exitCode != 0 {
            let reason = process.recentStderr
            try? database?.appendMessage(MessageRecord(
                sessionId: sessionId,
                role: "system",
                content: "claude exited with code \(exitCode)" + (reason.isEmpty ? "" : "\n\(reason)")
            ))
        }
        try? database?.closeApprovals(sessionId: sessionId, as: .cancelled)
        eventContinuation.yield(.sessionExited(sessionId: sessionId, exitCode: exitCode))
    }
}
