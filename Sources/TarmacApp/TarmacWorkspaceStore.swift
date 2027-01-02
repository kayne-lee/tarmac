import AppKit
import GRDB
import Observation
import TarmacCore

enum HandoffError: Error, LocalizedError {
    case turnInProgress, notStarted, billedToCredits, readOnly, openInTerminal

    var errorDescription: String? {
        switch self {
        case .turnInProgress: "Wait for the current turn to finish, or stop it, before continuing in the CLI"
        case .notStarted: "Send a first prompt before continuing this session in the CLI"
        case .billedToCredits: "This session is billed to Console credits; the CLI would bill your subscription"
        case .readOnly: "This session is read-only; the CLI would let the agent change files"
        case .openInTerminal: "This session is open in a terminal. End it there first."
        }
    }
}

/// What a fresh session that carries out a plan runs on.
struct ExecutionTarget: Equatable {
    var provider = AgentProvider.claude
    /// Empty for the CLI's own default.
    var model = "claude-sonnet-5-5"
    var effort = "medium"
    /// Nil keeps the permissions of the planning session.
    var permissionMode: PermissionMode?
    var usesConsoleCredits = false
}

/// Shared reactive store across all Tarmac windows backed by GRDB `ValueObservation`.
@MainActor
@Observable
final class TarmacWorkspaceStore {
    private(set) var snapshot = AttentionInboxSnapshot()
    private(set) var statusBanner: String?
    /// Text of turns still in progress. Finished turns come from the database.
    private(set) var liveText: [String: String] = [:]
    private(set) var sendingSessionIds: Set<String> = []
    private(set) var settlingSessionIds: Set<String> = []
    /// Sessions continued in a CLI. Two processes must never write to one agent session.
    private(set) var handedOffSessionIds: Set<String> = []
    /// Sessions that are writing a handoff, and where the plan goes next.
    private(set) var pendingExecutions: [String: ExecutionTarget] = [:]
    /// Remembered apart from the Keychain, which may ask for permission on every read.
    private(set) var hasConsoleCredits = UserDefaults.standard.bool(forKey: "hasConsoleCredits")
    var settings = TarmacSettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            guard settings.codex != oldValue.codex else { return }
            codexModels = []
            Task { await supervisor?.applyCodexSettings() }
        }
    }
    private var codexModels: [AgentModel] = []
    /// Unsent prompts by session id.
    var drafts: [String: String] = [:]

    private(set) var database: TarmacDatabase?
    private(set) var supervisor: LocalSessionSupervisor?
    private(set) var workflow: SessionWorkflow?
    private var observationCancellable: AnyDatabaseCancellable?

    init(databasePath: String = TarmacDatabase.defaultPath()) {
        do {
            let db = try TarmacDatabase(path: databasePath)
            let sup = LocalSessionSupervisor(database: db, settings: { TarmacSettings.load() })
            let workflow = SessionWorkflow(database: db, supervisor: sup)
            try workflow.recoverAfterRestart()
            if let quota = CodexRolloutParser.latestQuota(settings: settings.codex) { try db.recordQuotaSnapshot(quota) }
            let initialSnapshot = try db.fetchAttentionInboxSnapshot()
            self.database = db
            self.supervisor = sup
            self.workflow = workflow
            self.snapshot = initialSnapshot
            self.observationCancellable = db.observeAttentionInbox(
                onError: { [weak self] error in
                    self?.statusBanner = "DB Error: \(error.localizedDescription)"
                },
                onChange: { [weak self] newSnapshot in
                    // Zero background focus-stealing: updates never change what a window has selected.
                    self?.snapshot = newSnapshot
                }
            )
            Task { [weak self] in
                for await event in sup.events() { self?.handle(event) }
            }
        } catch {
            self.statusBanner = "Failed to open Tarmac DB: \(error.localizedDescription)"
        }
    }

    func report(_ error: Error) {
        statusBanner = error.localizedDescription
    }

    private func handle(_ event: AgentSessionEvent) {
        switch event {
        case let .textDelta(sessionId, delta):
            liveText[sessionId, default: ""] += delta
        case let .turnCompleted(sessionId, _, _), let .sessionExited(sessionId, _):
            liveText[sessionId] = nil
            finishHandoff(event, sessionId)
        case .approvalRequested, .approvalCancelled, .quotaUpdated:
            break
        }
    }

    /// Returns false when the prompt did not reach the agent.
    func send(_ prompt: String, to sessionId: String) async -> Bool {
        guard let supervisor, !handedOffSessionIds.contains(sessionId),
              sendingSessionIds.insert(sessionId).inserted
        else { return false }
        defer { sendingSessionIds.remove(sessionId) }
        do {
            try await supervisor.sendPrompt(sessionId: sessionId, prompt: prompt)
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// Ends Tarmac's own agent process between turns, so a CLI can continue the session.
    func beginHandoff(_ sessionId: String) async -> LaunchSessionRequest? {
        guard let supervisor, let database, !handedOffSessionIds.contains(sessionId) else { return nil }
        do {
            let status = try database.fetchSession(id: sessionId)?.status
            guard status != .running, status != .waitingApproval, !sendingSessionIds.contains(sessionId) else {
                throw HandoffError.turnInProgress
            }
            let request = try database.launchRequest(sessionId: sessionId)
            guard request.nativeSessionId?.isEmpty == false else { throw HandoffError.notStarted }
            guard !request.usesApiCreditOverflow else { throw HandoffError.billedToCredits }
            guard !request.isReadOnly else { throw HandoffError.readOnly }
            handedOffSessionIds.insert(sessionId)
            await supervisor.terminate(sessionId: sessionId)
            return request
        } catch {
            report(error)
            return nil
        }
    }

    func endHandoff(_ sessionId: String) {
        handedOffSessionIds.remove(sessionId)
    }

    func models(for provider: AgentProvider) -> [AgentModel] {
        provider == .claude ? AgentModel.claude : codexModels
    }

    func loadModels(for provider: AgentProvider) async {
        guard provider == .codex, codexModels.isEmpty, settings.codex.isEnabled, let supervisor else { return }
        do { codexModels = try await supervisor.models(for: .codex) } catch { report(error) }
    }

    // MARK: - Quota stretching

    func setConsoleKey(_ key: String) throws {
        try ConsoleKeychain.setApiKey(key)
        hasConsoleCredits = !key.isEmpty
        UserDefaults.standard.set(hasConsoleCredits, forKey: "hasConsoleCredits")
    }

    func switchModel(_ sessionId: String, model: String, effort: String, permissionMode: PermissionMode) {
        guard !handedOffSessionIds.contains(sessionId) else { return report(HandoffError.openInTerminal) }
        // Between "send" and "running" the database still says idle.
        guard sendingSessionIds.insert(sessionId).inserted else { return report(HandoffError.turnInProgress) }
        Task {
            defer { sendingSessionIds.remove(sessionId) }
            do {
                try await workflow?.switchModel(of: sessionId, model: model, effortLevel: effort, permissionMode: permissionMode)
            } catch {
                report(error)
            }
        }
    }

    /// Asks the agent for a handoff. `finishHandoff` starts the fresh session once it is written.
    func execute(_ sessionId: String, with target: ExecutionTarget? = nil) {
        let target = target ?? (settings.claude.isEnabled
            ? ExecutionTarget() : ExecutionTarget(provider: .codex, model: settings.codex.defaultModel))
        // Before the handoff turn is spent.
        guard settings[target.provider].isEnabled else { return report(SessionWorkflowError.providerDisabled(target.provider)) }
        guard !handedOffSessionIds.contains(sessionId) else { return report(HandoffError.openInTerminal) }
        guard let session = snapshot.session(withId: sessionId), session.status != .running,
              session.status != .waitingApproval, !sendingSessionIds.contains(sessionId), pendingExecutions[sessionId] == nil
        else { return report(SessionWorkflowError.turnInProgress) }
        guard session.nativeSessionId?.isEmpty == false else { return report(SessionWorkflowError.noPlan) }
        pendingExecutions[sessionId] = target
        statusBanner = "“\(session.title)” is writing a handoff…"
        Task {
            if await !send(HandoffDocument.request, to: sessionId) { pendingExecutions[sessionId] = nil }
        }
    }

    private func finishHandoff(_ event: AgentSessionEvent, _ sessionId: String) {
        guard let target = pendingExecutions.removeValue(forKey: sessionId), let workflow else { return }
        guard case .turnCompleted(_, _, failed: false) = event else { return report(SessionWorkflowError.noHandoff) }
        Task {
            do {
                let prepared = try await workflow.prepareExecution(
                    of: sessionId, provider: target.provider, model: target.model,
                    effortLevel: target.effort, permissionMode: target.permissionMode, usesConsoleCredits: target.usesConsoleCredits
                )
                await start(prepared)
            } catch {
                report(error)
            }
        }
    }

    /// `Cmd+Shift+R`. Returns the reviewing session.
    func startReview(of sessionId: String) async -> String? {
        guard !handedOffSessionIds.contains(sessionId) else {
            report(HandoffError.openInTerminal)
            return nil
        }
        guard let workflow else { return nil }
        do {
            guard let reviewer = snapshot.session(withId: sessionId)?.provider.opposite else { throw SessionWorkflowError.notFound }
            guard settings[reviewer].isEnabled else { throw SessionWorkflowError.providerDisabled(reviewer) }
            let prepared = try await workflow.prepareReview(of: sessionId, model: settings[reviewer].defaultModel)
            Task { await start(prepared) }
            return prepared.session.id
        } catch {
            report(error)
            return nil
        }
    }

    private func start(_ prepared: PreparedSession) async {
        if await send(prepared.prompt, to: prepared.session.id) {
            statusBanner = "Started “\(prepared.session.title)”"
        } else {
            // Launching can fail, for example without the CLI. Keep the text for another try.
            drafts[prepared.session.id] = prepared.prompt
        }
    }

    func interrupt(_ session: SessionRecord) {
        pendingExecutions[session.id] = nil
        Task {
            do { try await supervisor?.interrupt(sessionId: session.id) } catch { report(error) }
        }
    }

    /// The database is updated only after the agent received the answer.
    func resolveApproval(_ approval: PendingApprovalRecord, allow: Bool) {
        Task {
            do {
                try await supervisor?.resolveApproval(
                    sessionId: approval.sessionId,
                    requestId: approval.requestId,
                    allow: allow
                )
            } catch {
                report(error)
            }
        }
    }

    func settle(_ session: SessionRecord) {
        guard !handedOffSessionIds.contains(session.id) else { return report(HandoffError.openInTerminal) }
        guard settlingSessionIds.insert(session.id).inserted else { return }
        pendingExecutions[session.id] = nil
        Task {
            defer { settlingSessionIds.remove(session.id) }
            do {
                try await workflow?.settle(sessionId: session.id)
            } catch {
                // The agent may have been stopped in the middle of a turn.
                if snapshot.session(withId: session.id)?.status != .running { liveText[session.id] = nil }
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "Settle “\(session.title)” anyway?"
                alert.informativeText = "\(error.localizedDescription)\n\nSettling deletes the worktree and everything in it that is not on a branch, for good."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Delete and Settle").hasDestructiveAction = true
                guard alert.runModal() == .alertSecondButtonReturn else { return }
                do { try await workflow?.settle(sessionId: session.id, force: true) } catch { report(error) }
            }
            liveText[session.id] = nil
        }
    }

    func importFromT3Code() {
        guard let database else { return }
        statusBanner = "Importing from T3 Code…"
        Task {
            do {
                let result = try await Task.detached { try T3CodeImporter(database: database).importFromT3() }.value
                statusBanner = "Imported \(result.importedProjects.count) projects and \(result.importedSessions.count) sessions"
                    + (result.warnings.isEmpty ? "" : ", skipped \(result.warnings.count) threads from other agents")
            } catch {
                report(error)
            }
        }
    }
}
