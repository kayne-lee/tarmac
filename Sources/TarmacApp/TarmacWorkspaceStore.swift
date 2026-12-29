import AppKit
import GRDB
import Observation
import TarmacCore

enum HandoffError: Error, LocalizedError {
    case turnInProgress, notStarted, billedToCredits, openInTerminal

    var errorDescription: String? {
        switch self {
        case .turnInProgress: "Wait for the current turn to finish, or stop it, before continuing in the CLI"
        case .notStarted: "Send a first prompt before continuing this session in the CLI"
        case .billedToCredits: "This session is billed to Console credits; the CLI would bill your subscription"
        case .openInTerminal: "This session is open in a terminal. End it there first."
        }
    }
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
    /// Sessions continued in a CLI. Two processes must never write to one agent session.
    private(set) var handedOffSessionIds: Set<String> = []
    /// Unsent prompts by session id.
    var drafts: [String: String] = [:]

    private(set) var database: TarmacDatabase?
    private(set) var supervisor: LocalSessionSupervisor?
    private(set) var workflow: SessionWorkflow?
    private var observationCancellable: AnyDatabaseCancellable?

    init(databasePath: String = TarmacDatabase.defaultPath()) {
        do {
            let db = try TarmacDatabase(path: databasePath)
            let sup = LocalSessionSupervisor(database: db)
            let workflow = SessionWorkflow(database: db, supervisor: sup)
            try workflow.recoverAfterRestart()
            if let quota = CodexRolloutParser.latestQuota() { try db.recordQuotaSnapshot(quota) }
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

    func interrupt(_ session: SessionRecord) {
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
        Task {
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
