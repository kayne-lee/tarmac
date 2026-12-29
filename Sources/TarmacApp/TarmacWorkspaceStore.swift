import AppKit
import GRDB
import Observation
import TarmacCore

/// Shared reactive store across all Tarmac windows backed by GRDB `ValueObservation`.
@MainActor
@Observable
final class TarmacWorkspaceStore {
    private(set) var snapshot = AttentionInboxSnapshot()
    private(set) var statusBanner: String?
    var selectedSessionId: String?
    var isCreatingSession = false
    /// Text of turns still in progress. Finished turns come from the database.
    private(set) var liveText: [String: String] = [:]
    private(set) var sendingSessionIds: Set<String> = []
    /// Unsent prompts by session id.
    var drafts: [String: String] = [:]

    private(set) var database: TarmacDatabase?
    private(set) var supervisor: LocalSessionSupervisor?
    private(set) var workflow: SessionWorkflow?
    private var observationCancellable: AnyDatabaseCancellable?

    init() {
        do {
            let db = try TarmacDatabase(path: TarmacDatabase.defaultPath())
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
                    // Zero background focus-stealing: never overwrite selectedSessionId automatically.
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

    var selectedSession: SessionRecord? {
        guard let selectedSessionId else { return nil }
        return snapshot.session(withId: selectedSessionId)
    }

    /// `Cmd+Shift+U` — jumps directly to the next `Needs You` or `Ready to Review` session.
    func jumpToNextAttentionSession() {
        if let nextId = AttentionInboxNavigator.nextActionableSessionId(
            from: snapshot,
            after: selectedSessionId
        ) {
            selectedSessionId = nextId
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
        guard let supervisor, sendingSessionIds.insert(sessionId).inserted else { return false }
        defer { sendingSessionIds.remove(sessionId) }
        do {
            try await supervisor.sendPrompt(sessionId: sessionId, prompt: prompt)
            return true
        } catch {
            report(error)
            return false
        }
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
        Task {
            do {
                try await workflow?.settle(sessionId: session.id)
            } catch {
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
