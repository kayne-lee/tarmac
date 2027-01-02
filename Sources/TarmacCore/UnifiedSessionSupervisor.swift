import Foundation

/// Default in-process Swift 6 Actor implementation of `SessionSupervisor` that unifies
/// `ClaudeStreamDriver` and `CodexAppServerDriver` behind a single clean protocol seam.
public actor LocalSessionSupervisor: SessionSupervisor {
    private let claudeDriver: ClaudeStreamDriver
    private let codexDriver: CodexAppServerDriver
    private let database: TarmacDatabase?
    private let settings: @Sendable () -> TarmacSettings
    private var providerBySessionId: [String: AgentProvider] = [:]
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation
    private let mergedStream: AsyncStream<AgentSessionEvent>
    private var isShuttingDown = false
    private var forwardingTasks: [Task<Void, Never>] = []

    public init(
        database: TarmacDatabase? = nil,
        settings: @escaping @Sendable () -> TarmacSettings = { TarmacSettings() },
        claudeDriver: ClaudeStreamDriver? = nil,
        codexDriver: CodexAppServerDriver? = nil
    ) {
        let claude = claudeDriver ?? ClaudeStreamDriver(database: database, settings: { settings().claude })
        let codex = codexDriver ?? CodexAppServerDriver(
            transport: ProcessCodexTransport(settings: { settings().codex }), database: database
        )
        self.database = database
        self.settings = settings
        self.claudeDriver = claude
        self.codexDriver = codex

        let (stream, cont) = AsyncStream<AgentSessionEvent>.makeStream()
        self.mergedStream = stream
        self.continuation = cont

        let claudeEvents = claude.eventStream
        let codexEvents = codex.eventStream

        let t1 = Task.detached {
            for await event in claudeEvents {
                try? database?.apply(event)
                cont.yield(event)
            }
        }
        let t2 = Task.detached {
            for await event in codexEvents {
                try? database?.apply(event)
                cont.yield(event)
            }
        }
        self.forwardingTasks = [t1, t2]
    }

    public func launch(_ request: LaunchSessionRequest) async throws {
        guard !isShuttingDown else { throw SessionWorkflowError.shuttingDown }
        guard settings()[request.provider].isEnabled else { throw SessionWorkflowError.providerDisabled(request.provider) }
        switch request.provider {
        case .claude:
            try await claudeDriver.launch(request)
        case .codex:
            _ = try await codexDriver.launchSession(request)
        }
        providerBySessionId[request.sessionId] = request.provider
        if isShuttingDown {
            // It started too late for the drain to see it.
            await terminate(sessionId: request.sessionId)
            throw SessionWorkflowError.shuttingDown
        }
    }

    public func sendPrompt(sessionId: String, prompt: String) async throws {
        if let session = try database?.fetchSession(id: sessionId) {
            try database?.requireConsoleCredit(for: session)
        }
        if let database, await !isActive(sessionId: sessionId) {
            let request = try database.launchRequest(sessionId: sessionId)
            do {
                try await launch(request)
            } catch {
                _ = try? database.setState(sessionId, .failed, .needsYou)
                throw error
            }
        }
        let previous = try database?.fetchSession(id: sessionId)
        // Before sending: a fast turn could otherwise finish first and then be marked as running.
        if let database, try !database.setState(sessionId, .running, .working) {
            // Settled while the agent was starting.
            await terminate(sessionId: sessionId)
            throw SessionWorkflowError.settled
        }
        do {
            try await deliver(prompt, to: sessionId)
        } catch {
            if let previous { _ = try? database?.setState(sessionId, previous.status, previous.attentionBucket) }
            throw error
        }
    }

    private func deliver(_ prompt: String, to sessionId: String) async throws {
        let sentAt = Date()
        switch providerBySessionId[sessionId] {
        case .claude:
            try await claudeDriver.sendPrompt(sessionId: sessionId, prompt: prompt)
        case .codex:
            try await codexDriver.sendPrompt(sessionId: sessionId, prompt: prompt)
        case nil:
            throw ClaudeDriverError.sessionNotFound(sessionId)
        }
        try database?.appendMessage(MessageRecord(
            sessionId: sessionId, role: "user", content: prompt, createdAt: sentAt
        ))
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
        try database?.syncApprovalState(sessionId: sessionId)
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

    public func models(for provider: AgentProvider) async throws -> [AgentModel] {
        guard provider == .codex else { return AgentModel.claude }
        guard !isShuttingDown else { throw SessionWorkflowError.shuttingDown }
        return try await codexDriver.listModels()
    }

    /// Claude sessions read their settings at every start; Codex sessions share one server.
    public func applyCodexSettings() async {
        await codexDriver.restartIfIdle()
    }

    public func isActive(sessionId: String) async -> Bool {
        if await claudeDriver.isActive(sessionId: sessionId) { return true }
        return await codexDriver.isActive(sessionId: sessionId)
    }

    public func drainForRelaunch() async {
        isShuttingDown = true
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
