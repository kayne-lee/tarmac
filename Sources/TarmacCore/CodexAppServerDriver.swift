import Foundation

public enum CodexDriverError: Error, LocalizedError, Sendable {
    case notConnected
    case rpcError(String)
    case threadNotMapped(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Codex app-server transport is not connected"
        case let .rpcError(msg):
            return "Codex JSON-RPC error: \(msg)"
        case let .threadNotMapped(sessionId):
            return "No Codex thread mapped for session '\(sessionId)'"
        }
    }
}

/// Transport abstraction so `CodexAppServerDriver` can run over real `codex app-server --stdio`
/// in production and deterministic in-memory transports in unit tests.
public protocol CodexTransport: Sendable {
    func start() async throws
    func send(_ data: Data) async throws
    func incomingLines() -> AsyncStream<String>
    func close() async
}

/// Real stdio transport driving unmodified `codex app-server --stdio`.
public final class ProcessCodexTransport: CodexTransport, @unchecked Sendable {
    private let codexExecutable: String
    private let workingDirectory: String
    private let environment: [String: String]
    private var process: Process?
    private var stdinHandle: FileHandle?
    private let continuation: AsyncStream<String>.Continuation
    private let stream: AsyncStream<String>

    public init(
        codexExecutable: String = "/usr/bin/env",
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.codexExecutable = codexExecutable
        self.workingDirectory = workingDirectory
        self.environment = environment
        var cont: AsyncStream<String>.Continuation!
        self.stream = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    public func start() async throws {
        let proc = Process()
        if codexExecutable == "/usr/bin/env" {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["codex", "app-server", "--stdio"]
        } else {
            proc.executableURL = URL(fileURLWithPath: codexExecutable)
            proc.arguments = ["app-server", "--stdio"]
        }
        proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        proc.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let cont = self.continuation
        Task.detached {
            do {
                for try await line in stdoutHandle.bytes.lines {
                    cont.yield(line)
                }
            } catch {
                // Pipe closed
            }
            cont.finish()
        }
    }

    public func send(_ data: Data) async throws {
        guard let stdinHandle else { throw CodexDriverError.notConnected }
        try stdinHandle.write(contentsOf: data)
    }

    public func incomingLines() -> AsyncStream<String> {
        stream
    }

    public func close() async {
        try? stdinHandle?.close()
        if let process, process.isRunning {
            process.terminate()
        }
        continuation.finish()
    }
}

/// Long-lived JSON-RPC 2.0 driver for `codex app-server --stdio`.
public actor CodexAppServerDriver {
    private let transport: any CodexTransport
    private let database: TarmacDatabase?
    private var nextRpcId: Int = 1
    private var isInitialized = false
    private var readerTask: Task<Void, Never>?
    private var pendingResponses: [String: CheckedContinuation<String?, Error>] = [:]
    private var codexThreadBySessionId: [String: String] = [:]
    private var sessionIdByCodexThread: [String: String] = [:]
    private var effortBySessionId: [String: String] = [:]

    private let eventContinuation: AsyncStream<AgentSessionEvent>.Continuation
    public nonisolated let eventStream: AsyncStream<AgentSessionEvent>

    public init(transport: any CodexTransport, database: TarmacDatabase? = nil) {
        self.transport = transport
        self.database = database
        var cont: AsyncStream<AgentSessionEvent>.Continuation!
        self.eventStream = AsyncStream { cont = $0 }
        self.eventContinuation = cont
    }

    public func connectAndInitialize() async throws {
        guard !isInitialized else { return }
        try await transport.start()

        let lines = transport.incomingLines()
        readerTask = Task { [weak self] in
            for await line in lines {
                guard let self else { break }
                await self.handleLine(line)
            }
        }

        let initId = allocateRpcId()
        let initData = try CodexRpcCodec.encodeInitialize(id: initId)
        _ = try await sendRpcAndAwaitResponse(id: initId, payload: initData)

        let initializedNotif = try CodexRpcCodec.encodeInitializedNotification()
        try await transport.send(initializedNotif)
        isInitialized = true
    }

    @discardableResult
    public func launchSession(_ request: LaunchSessionRequest) async throws -> String {
        if !isInitialized {
            try await connectAndInitialize()
        }

        let rpcId = allocateRpcId()
        let data: Data
        if let existingThreadId = request.nativeSessionId, !existingThreadId.isEmpty {
            data = try CodexRpcCodec.encodeThreadResume(
                id: rpcId,
                threadId: existingThreadId,
                cwd: request.workingDirectory,
                model: request.model,
                effort: request.effortLevel
            )
        } else {
            data = try CodexRpcCodec.encodeThreadStart(
                id: rpcId,
                cwd: request.workingDirectory,
                model: request.model,
                effort: request.effortLevel
            )
        }

        let resultJson = try await sendRpcAndAwaitResponse(id: rpcId, payload: data)
        let threadId = Self.extractThreadId(fromResultJson: resultJson)
            ?? request.nativeSessionId
            ?? "codex-\(request.sessionId)"

        codexThreadBySessionId[request.sessionId] = threadId
        sessionIdByCodexThread[threadId] = request.sessionId
        effortBySessionId[request.sessionId] = request.effortLevel
        return threadId
    }

    public func listThreads() async throws -> [String] {
        if !isInitialized {
            try await connectAndInitialize()
        }
        let rpcId = allocateRpcId()
        let data = try CodexRpcCodec.encodeThreadList(id: rpcId)
        let resultJson = try await sendRpcAndAwaitResponse(id: rpcId, payload: data)
        return Self.extractThreadIds(fromListJson: resultJson)
    }

    public func sendPrompt(sessionId: String, prompt: String) async throws {
        guard let threadId = codexThreadBySessionId[sessionId] else {
            throw CodexDriverError.threadNotMapped(sessionId)
        }
        let rpcId = allocateRpcId()
        let effort = effortBySessionId[sessionId] ?? "medium"
        let data = try CodexRpcCodec.encodeTurnStart(
            id: rpcId,
            threadId: threadId,
            prompt: prompt,
            effort: effort
        )
        _ = try await sendRpcAndAwaitResponse(id: rpcId, payload: data)
    }

    public func resolveApproval(
        sessionId: String,
        requestId: String,
        decision: CodexApprovalDecision
    ) async throws {
        let data = try CodexRpcCodec.encodeApprovalResponse(id: requestId, decision: decision)
        try await transport.send(data)
    }

    public func ingestRolloutLine(_ line: String) {
        guard let metrics = CodexRolloutParser.parseLine(line),
              let snapshot = metrics.quotaSnapshot
        else {
            return
        }
        try? database?.recordQuotaSnapshot(snapshot)
        eventContinuation.yield(.quotaUpdated(snapshot))
    }

    public func shutdown() async {
        readerTask?.cancel()
        readerTask = nil
        for (_, cont) in pendingResponses {
            cont.resume(throwing: CodexDriverError.notConnected)
        }
        pendingResponses.removeAll()
        await transport.close()
        isInitialized = false
    }

    // MARK: - Internal JSON-RPC Handling

    private func allocateRpcId() -> String {
        defer { nextRpcId += 1 }
        return "tarmac-\(nextRpcId)"
    }

    private func sendRpcAndAwaitResponse(id: String, payload: Data) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            pendingResponses[id] = continuation
            Task {
                do {
                    try await transport.send(payload)
                } catch {
                    self.failPending(id: id, error: error)
                }
            }
        }
    }

    private func failPending(id: String, error: Error) {
        if let cont = pendingResponses.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func handleLine(_ line: String) {
        guard let message = CodexRpcCodec.parseLine(line) else { return }

        switch message {
        case let .response(id, resultJson, errorMessage):
            if let cont = pendingResponses.removeValue(forKey: id) {
                if let errorMessage {
                    cont.resume(throwing: CodexDriverError.rpcError(errorMessage))
                } else {
                    cont.resume(returning: resultJson)
                }
            }

        case let .approvalRequest(id, _, threadId, toolName, summary, rawParamsJson):
            let sessionId = threadId.flatMap { sessionIdByCodexThread[$0] } ?? (threadId ?? "unknown")
            let approval = PendingApprovalRecord(
                sessionId: sessionId,
                requestId: id,
                toolName: toolName,
                summary: summary,
                rawPayloadJson: rawParamsJson,
                status: .pending
            )
            try? database?.upsertApproval(approval)
            eventContinuation.yield(.approvalRequested(approval))

        case let .textDelta(threadId, delta):
            let sessionId = threadId.flatMap { sessionIdByCodexThread[$0] } ?? (threadId ?? "unknown")
            eventContinuation.yield(.textDelta(sessionId: sessionId, delta: delta))

        case let .turnCompleted(threadId, _):
            let sessionId = threadId.flatMap { sessionIdByCodexThread[$0] } ?? (threadId ?? "unknown")
            eventContinuation.yield(.turnCompleted(sessionId: sessionId, costUsd: 0))

        case .notification:
            break
        }
    }

    private static func extractThreadId(fromResultJson json: String?) -> String? {
        guard let json,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let thread = dict["thread"] as? [String: Any], let id = thread["id"] as? String {
            return id
        }
        return (dict["threadId"] as? String) ?? (dict["id"] as? String)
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
