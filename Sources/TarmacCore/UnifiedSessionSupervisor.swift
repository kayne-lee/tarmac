import Foundation

/// Default in-process Swift 6 Actor implementation of `SessionSupervisor` that unifies
/// `ClaudeStreamDriver` and `CodexAppServerDriver` behind a single clean protocol seam.
public actor LocalSessionSupervisor: SessionSupervisor {
    private let claudeDriver: ClaudeStreamDriver
    private let codexDriver: CodexAppServerDriver
    private var providerBySessionId: [String: AgentProvider] = [:]
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation
    private let mergedStream: AsyncStream<AgentSessionEvent>
    private var forwardingTasks: [Task<Void, Never>] = []

    public init(
        database: TarmacDatabase? = nil,
        claudeDriver: ClaudeStreamDriver? = nil,
        codexDriver: CodexAppServerDriver? = nil
    ) {
        let claude = claudeDriver ?? ClaudeStreamDriver(database: database)
        let codex = codexDriver ?? CodexAppServerDriver(transport: ProcessCodexTransport(), database: database)
        self.claudeDriver = claude
        self.codexDriver = codex

        let (stream, cont) = AsyncStream<AgentSessionEvent>.makeStream()
        self.mergedStream = stream
        self.continuation = cont

        let claudeEvents = claude.eventStream
        let codexEvents = codex.eventStream

        let t1 = Task.detached {
            for await event in claudeEvents {
                cont.yield(event)
            }
        }
        let t2 = Task.detached {
            for await event in codexEvents {
                cont.yield(event)
            }
        }
        self.forwardingTasks = [t1, t2]
    }

    public func launch(_ request: LaunchSessionRequest) async throws {
        switch request.provider {
        case .claude:
            try await claudeDriver.launch(request)
        case .codex:
            _ = try await codexDriver.launchSession(request)
        }
        providerBySessionId[request.sessionId] = request.provider
    }

    public func sendPrompt(sessionId: String, prompt: String) async throws {
        switch providerBySessionId[sessionId] {
        case .claude:
            try await claudeDriver.sendPrompt(sessionId: sessionId, prompt: prompt)
        case .codex:
            try await codexDriver.sendPrompt(sessionId: sessionId, prompt: prompt)
        case nil:
            throw ClaudeDriverError.sessionNotFound(sessionId)
        }
    }

    public func resolveApproval(sessionId: String, requestId: String, allow: Bool) async throws {
        switch providerBySessionId[sessionId] {
        case .claude:
            try await claudeDriver.resolveApproval(sessionId: sessionId, requestId: requestId, allow: allow)
        case .codex:
            try await codexDriver.resolveApproval(
                sessionId: sessionId,
                requestId: requestId,
                decision: allow ? .accept : .decline
            )
        case nil:
            throw ClaudeDriverError.sessionNotFound(sessionId)
        }
    }

    public func interrupt(sessionId: String) async throws {
        switch providerBySessionId[sessionId] {
        case .claude:
            try await claudeDriver.interrupt(sessionId: sessionId)
        case .codex:
            try await codexDriver.interrupt(sessionId: sessionId)
        case nil:
            throw ClaudeDriverError.sessionNotFound(sessionId)
        }
    }

    public func terminate(sessionId: String) async {
        await claudeDriver.terminate(sessionId: sessionId)
        await codexDriver.terminate(sessionId: sessionId)
        providerBySessionId[sessionId] = nil
    }

    public func isActive(sessionId: String) async -> Bool {
        if await claudeDriver.isActive(sessionId: sessionId) { return true }
        return await codexDriver.isActive(sessionId: sessionId)
    }

    public func drainForRelaunch() async {
        await claudeDriver.drainAll()
        await codexDriver.shutdown()
        for task in forwardingTasks {
            task.cancel()
        }
        forwardingTasks.removeAll()
        continuation.finish()
    }

    public nonisolated func events() -> AsyncStream<AgentSessionEvent> {
        mergedStream
    }
}
