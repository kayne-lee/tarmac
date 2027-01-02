import Foundation
import os

public enum CodexDriverError: Error, LocalizedError, Sendable {
    case notConnected
    case rpcError(String)
    case threadNotMapped(String)
    case alreadyRunning(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Codex app-server transport is not connected"
        case let .rpcError(msg):
            return "Codex JSON-RPC error: \(msg)"
        case let .threadNotMapped(sessionId):
            return "No Codex thread mapped for session '\(sessionId)'"
        case let .alreadyRunning(sessionId):
            return "Codex session '\(sessionId)' is already running"
        }
    }
}

/// Transport abstraction so `CodexAppServerDriver` can run over real `codex app-server --stdio`
/// in production and deterministic in-memory transports in unit tests.
public protocol CodexTransport: Sendable {
    /// Connects and returns the incoming lines. The stream ends when the server goes away.
    func start() async throws -> AsyncStream<String>
    func send(_ data: Data) throws
    func close()
}

/// Real stdio transport driving unmodified `codex app-server --stdio`.
public final class ProcessCodexTransport: CodexTransport {
    private let codexExecutable: String
    private let settings: @Sendable () -> ProviderSettings
    private let process = OSAllocatedUnfairLock<StdioProcess?>(initialState: nil)

    public init(
        codexExecutable: String = "codex", settings: @escaping @Sendable () -> ProviderSettings = { ProviderSettings() }
    ) {
        self.codexExecutable = codexExecutable
        self.settings = settings
    }

    public func start() async throws -> AsyncStream<String> {
        let settings = settings()
        var environment = ProcessInfo.processInfo.environment
        if let home = settings.home { environment["CODEX_HOME"] = home }
        let started = try StdioProcess(
            tool: settings.executable ?? codexExecutable,
            arguments: ["app-server", "--stdio"] + settings.launchArgumentList,
            workingDirectory: NSHomeDirectory(),
            environment: environment
        )
        process.withLock { $0 = started }
        return started.lines
    }

    public func send(_ data: Data) throws {
        guard let process = process.withLock({ $0 }) else { throw CodexDriverError.notConnected }
        try process.write(data)
    }

    public func close() {
        process.withLock { current in
            current?.terminate()
            current = nil
        }
    }
}

/// Long-lived JSON-RPC 2.0 driver for `codex app-server --stdio`. One server hosts every session.
public actor CodexAppServerDriver {
    private struct ActiveThread {
        let threadId: String
        let effort: String
        var turnId: String?
        /// From sending the prompt until `turn/started`. Codex refuses to interrupt before that.
        var isTurnStarting = false
        var turnText = ""
        var lastItemId: String?
        var turnUsage = CodexTokenUsage()
    }

    private struct ServerRequest {
        let id: CodexRpcId
        let method: String
        let paramsJson: String
    }

    private let transport: any CodexTransport
    private let database: TarmacDatabase?
    private var nextRpcId = 1
    private var connection: Task<Void, Error>?
    private var pendingResponses: [String: CheckedContinuation<String?, Error>] = [:]
    private var threads: [String: ActiveThread] = [:]
    /// Latest running total by thread id. Codex sends one before a resumed thread is in `threads`.
    private var totalUsage: [String: CodexTokenUsage] = [:]
    private var serverRequests: [String: ServerRequest] = [:]
    private var turnStartWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    private let eventContinuation: AsyncStream<AgentSessionEvent>.Continuation
    public nonisolated let eventStream: AsyncStream<AgentSessionEvent>

    public init(transport: any CodexTransport, database: TarmacDatabase? = nil) {
        self.transport = transport
        self.database = database
        (eventStream, eventContinuation) = AsyncStream.makeStream()
    }

    /// Starts the server once. Concurrent callers wait for the same handshake.
    public func connectAndInitialize() async throws {
        let task = connection ?? Task { try await self.connect() }
        connection = task
        try await task.value
    }

    private func connect() async throws {
        let current = connection
        do {
            let lines = try await transport.start()
            Task { [weak self] in
                for await line in lines {
                    await self?.handleLine(line)
                }
                await self?.handleDisconnect(of: current)
            }
            let id = allocateRpcId()
            _ = try await call(id, CodexRpcCodec.encodeInitialize(id: id))
            try transport.send(CodexRpcCodec.encodeInitializedNotification())
        } catch {
            if connection == current {
                transport.close()
                connection = nil
            }
            throw error
        }
    }

    @discardableResult
    public func launchSession(_ request: LaunchSessionRequest) async throws -> String {
        guard threads[request.sessionId] == nil else { throw CodexDriverError.alreadyRunning(request.sessionId) }
        try await connectAndInitialize()

        let server = connection
        let rpcId = allocateRpcId()
        let data: Data
        if let existingThreadId = request.nativeSessionId, !existingThreadId.isEmpty {
            data = try CodexRpcCodec.encodeThreadResume(
                id: rpcId,
                threadId: existingThreadId,
                cwd: request.workingDirectory,
                model: request.model,
                isReadOnly: request.isReadOnly,
                permissionMode: request.permissionMode,
                environment: request.extraEnvironment
            )
        } else {
            data = try CodexRpcCodec.encodeThreadStart(
                id: rpcId,
                cwd: request.workingDirectory,
                model: request.model,
                isReadOnly: request.isReadOnly,
                permissionMode: request.permissionMode,
                environment: request.extraEnvironment
            )
        }

        guard let threadId = try await Self.extractId(of: "thread", fromResultJson: call(rpcId, data)) else {
            throw CodexDriverError.rpcError("The server did not return a thread id")
        }
        // The server can die between its answer and this line.
        guard server != nil, connection == server else { throw CodexDriverError.notConnected }
        guard threads[request.sessionId] == nil else { throw CodexDriverError.alreadyRunning(request.sessionId) }
        threads[request.sessionId] = ActiveThread(threadId: threadId, effort: request.effortLevel)
        try database?.updateSession(id: request.sessionId) { $0.nativeSessionId = threadId }
        return threadId
    }

    public func isActive(sessionId: String) -> Bool {
        threads[sessionId] != nil
    }

    /// The models this account may use.
    public func listModels() async throws -> [AgentModel] {
        try await connectAndInitialize()
        let rpcId = allocateRpcId()
        struct Effort: Decodable { let reasoningEffort: String }
        struct Model: Decodable {
            let id: String
            let displayName: String
            let hidden: Bool?
            let supportedReasoningEfforts: [Effort]?
        }
        struct Page: Decodable { let data: [Model] }
        let json = try await call(rpcId, CodexRpcCodec.encodeModelList(id: rpcId)) ?? "{}"
        return try JSONDecoder().decode(Page.self, from: Data(json.utf8)).data
            .filter { $0.hidden != true }
            .map { AgentModel(id: $0.id, name: $0.displayName, efforts: $0.supportedReasoningEfforts?.map(\.reasoningEffort) ?? AgentModel.efforts) }
    }

    /// Ends an unused server, so the next session starts one with changed settings.
    public func restartIfIdle() {
        if threads.isEmpty { shutdown() }
    }

    public func listThreads() async throws -> [String] {
        try await connectAndInitialize()
        let rpcId = allocateRpcId()
        return try await Self.extractThreadIds(fromListJson: call(rpcId, CodexRpcCodec.encodeThreadList(id: rpcId)))
    }

    public func sendPrompt(sessionId: String, prompt: String) async throws {
        let thread = try activeThread(sessionId)
        let rpcId = allocateRpcId()
        threads[sessionId]?.isTurnStarting = thread.turnId == nil
        do {
            _ = try await call(rpcId, CodexRpcCodec.encodeTurnStart(
                id: rpcId,
                threadId: thread.threadId,
                prompt: prompt,
                effort: thread.effort
            ))
        } catch {
            endTurnStart(sessionId: sessionId)
            throw error
        }
    }

    public func resolveApproval(
        sessionId: String,
        requestId: String,
        decision: CodexApprovalDecision
    ) throws {
        guard let request = serverRequests[requestId] else {
            throw CodexDriverError.rpcError("Request \(requestId) is no longer waiting for an answer")
        }
        try transport.send(CodexRpcCodec.encodeApprovalResponse(
            id: request.id,
            method: request.method,
            paramsJson: request.paramsJson,
            decision: decision
        ))
        serverRequests[requestId] = nil
        let isAllowed = decision == .accept || decision == .acceptForSession
        try database?.closeApprovals(sessionId: sessionId, requestId: requestId, as: isAllowed ? .allowed : .denied)
    }

    /// Stops the current turn, if there is one. The thread stays usable.
    public func interrupt(sessionId: String) async throws {
        if try activeThread(sessionId).isTurnStarting {
            await withCheckedContinuation { turnStartWaiters[sessionId, default: []].append($0) }
        }
        guard let thread = threads[sessionId], let turnId = thread.turnId else { return }
        let rpcId = allocateRpcId()
        _ = try await call(rpcId, CodexRpcCodec.encodeTurnInterrupt(id: rpcId, threadId: thread.threadId, turnId: turnId))
    }

    /// Releases the thread on purpose, so another process can resume it. No `sessionExited` follows.
    public func terminate(sessionId: String) async {
        guard threads[sessionId] != nil else { return }
        try? await interrupt(sessionId: sessionId)
        guard let thread = threads.removeValue(forKey: sessionId) else { return }
        savePartialTurn(thread, sessionId: sessionId)
        try? database?.closeApprovals(sessionId: sessionId, as: .cancelled)
        let rpcId = allocateRpcId()
        _ = try? await call(rpcId, CodexRpcCodec.encodeThreadUnsubscribe(id: rpcId, threadId: thread.threadId))
    }

    public func ingestRolloutLine(_ line: String) {
        guard let snapshot = CodexRolloutParser.parseLine(line)?.quotaSnapshot else { return }
        record(snapshot)
    }

    public func shutdown() {
        connection = nil
        transport.close()
        for (sessionId, thread) in threads {
            savePartialTurn(thread, sessionId: sessionId)
            try? database?.closeApprovals(sessionId: sessionId, as: .cancelled)
        }
        threads.removeAll()
        for sessionId in Array(turnStartWaiters.keys) { endTurnStart(sessionId: sessionId) }
        failPendingWork()
    }

    // MARK: - Internal JSON-RPC Handling

    private func activeThread(_ sessionId: String) throws -> ActiveThread {
        guard let thread = threads[sessionId] else { throw CodexDriverError.threadNotMapped(sessionId) }
        return thread
    }

    private func endTurnStart(sessionId: String) {
        threads[sessionId]?.isTurnStarting = false
        turnStartWaiters.removeValue(forKey: sessionId)?.forEach { $0.resume() }
    }

    private func allocateRpcId() -> String {
        defer { nextRpcId += 1 }
        return "tarmac-\(nextRpcId)"
    }

    private func call(_ id: String, _ payload: Data) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try transport.send(payload)
                pendingResponses[id] = continuation
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func failPendingWork() {
        for continuation in pendingResponses.values {
            continuation.resume(throwing: CodexDriverError.notConnected)
        }
        pendingResponses.removeAll()
        serverRequests.removeAll()
        totalUsage.removeAll()
    }

    /// The server exited on its own. Every session it hosted ends with it; the next launch reconnects.
    private func handleDisconnect(of ended: Task<Void, Error>?) {
        // After a shutdown or reconnect this belongs to a server that is already accounted for.
        guard connection == ended else { return }
        let lost = threads
        shutdown()
        for sessionId in lost.keys {
            eventContinuation.yield(.sessionExited(sessionId: sessionId, exitCode: 1))
        }
    }

    private func savePartialTurn(_ thread: ActiveThread, sessionId: String) {
        guard !thread.turnText.isEmpty else { return }
        try? database?.appendMessage(MessageRecord(sessionId: sessionId, role: "assistant", content: thread.turnText))
    }

    private func record(_ snapshot: QuotaSnapshotRecord) {
        let merged = (try? database?.recordQuotaSnapshot(snapshot)) ?? snapshot
        eventContinuation.yield(.quotaUpdated(merged))
    }

    private func sessionId(forThread threadId: String?) -> String? {
        threads.first { $0.value.threadId == threadId }?.key
    }

    private func reject(_ id: CodexRpcId, _ message: String) {
        if let reply = try? CodexRpcCodec.encodeErrorResponse(id: id, message: message) {
            try? transport.send(reply)
        }
    }

    private func handleLine(_ line: String) {
        guard let message = CodexRpcCodec.parseLine(line) else { return }

        switch message {
        case let .response(id, resultJson, errorMessage):
            guard let continuation = pendingResponses.removeValue(forKey: id) else { return }
            if let errorMessage {
                continuation.resume(throwing: CodexDriverError.rpcError(errorMessage))
            } else {
                continuation.resume(returning: resultJson)
            }

        case let .approvalRequest(id, method, threadId, toolName, summary, rawParamsJson):
            guard let sessionId = sessionId(forThread: threadId) else {
                return reject(id, "Tarmac has no session for this thread")
            }
            serverRequests[id.description] = ServerRequest(id: id, method: method, paramsJson: rawParamsJson)
            let approval = PendingApprovalRecord(
                sessionId: sessionId,
                requestId: id.description,
                toolName: toolName,
                summary: summary,
                rawPayloadJson: rawParamsJson,
                status: .pending
            )
            try? database?.upsertApproval(approval)
            eventContinuation.yield(.approvalRequested(approval))

        case let .unsupportedRequest(id, method):
            reject(id, "Tarmac does not support '\(method)'")

        case let .requestResolved(threadId, requestId):
            // Also sent after our own answers, which are no longer in `serverRequests`.
            guard serverRequests.removeValue(forKey: requestId.description) != nil,
                  let sessionId = sessionId(forThread: threadId)
            else { return }
            try? database?.closeApprovals(sessionId: sessionId, requestId: requestId.description, as: .cancelled)
            eventContinuation.yield(.approvalCancelled(sessionId: sessionId, requestId: requestId.description))

        case let .textDelta(threadId, itemId, delta):
            guard let sessionId = sessionId(forThread: threadId), let thread = threads[sessionId] else { return }
            let text = (thread.turnText.isEmpty || thread.lastItemId == itemId ? "" : "\n\n") + delta
            threads[sessionId]?.turnText += text
            threads[sessionId]?.lastItemId = itemId
            eventContinuation.yield(.textDelta(sessionId: sessionId, delta: text))

        case let .turnStarted(threadId, turnId):
            guard let sessionId = sessionId(forThread: threadId) else { return }
            threads[sessionId]?.turnId = turnId
            endTurnStart(sessionId: sessionId)

        case let .tokenUsage(threadId, total, last):
            // Codex repeats an unchanged total, for example with new rate limits.
            guard let threadId, totalUsage.updateValue(total, forKey: threadId) != total,
                  let sessionId = sessionId(forThread: threadId)
            else { return }
            if threads[sessionId]?.turnId != nil {
                threads[sessionId]?.turnUsage.inputTokens += last.inputTokens
                threads[sessionId]?.turnUsage.cachedInputTokens += last.cachedInputTokens
                threads[sessionId]?.turnUsage.outputTokens += last.outputTokens
            }
            if last.inputTokens > 0 {
                try? database?.updateSession(id: sessionId) { $0.contextTokens = last.inputTokens }
            }

        case let .turnCompleted(threadId, status, errorMessage):
            guard let sessionId = sessionId(forThread: threadId), let thread = threads[sessionId] else { return }
            finishTurn(thread, sessionId: sessionId, status: status, errorMessage: errorMessage)

        case let .rateLimits(snapshot):
            record(snapshot)

        case .notification:
            break
        }
    }

    private func finishTurn(_ thread: ActiveThread, sessionId: String, status: String, errorMessage: String?) {
        let usage = thread.turnUsage
        if !thread.turnText.isEmpty || usage.outputTokens > 0 {
            try? database?.appendMessage(MessageRecord(
                sessionId: sessionId,
                role: "assistant",
                content: thread.turnText,
                inputTokens: max(0, usage.inputTokens - usage.cachedInputTokens),
                cacheReadTokens: usage.cachedInputTokens,
                outputTokens: usage.outputTokens
            ))
        }
        if let errorMessage {
            try? database?.appendMessage(MessageRecord(sessionId: sessionId, role: "system", content: errorMessage))
        }
        threads[sessionId]?.turnText = ""
        threads[sessionId]?.turnUsage = CodexTokenUsage()
        threads[sessionId]?.turnId = nil
        endTurnStart(sessionId: sessionId)
        eventContinuation.yield(.turnCompleted(sessionId: sessionId, costUsd: 0, failed: status == "failed"))
    }

    private static func extractId(of object: String, fromResultJson json: String?) -> String? {
        let result = json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        return (result?[object] as? [String: Any])?["id"] as? String
    }

    private static func extractThreadIds(fromListJson json: String?) -> [String] {
        guard let json,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return []
        }
        let items = (dict["data"] as? [[String: Any]])
            ?? (dict["threads"] as? [[String: Any]])
            ?? []
        return items.compactMap { ($0["id"] as? String) ?? ($0["threadId"] as? String) }
    }
}
