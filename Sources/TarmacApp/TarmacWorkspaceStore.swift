import Foundation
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

    private(set) var database: TarmacDatabase?
    private(set) var supervisor: LocalSessionSupervisor?
    private var observationCancellable: AnyDatabaseCancellable?

    init() {
        do {
            let db = try TarmacDatabase(path: TarmacDatabase.defaultPath())
            let sup = LocalSessionSupervisor(database: db)
            let initialSnapshot = try db.fetchAttentionInboxSnapshot()
            self.database = db
            self.supervisor = sup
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
        } catch {
            self.statusBanner = "Failed to open Tarmac DB: \(error.localizedDescription)"
        }
    }

    var selectedSession: SessionRecord? {
        guard let selectedSessionId else { return nil }
        return snapshot.session(withId: selectedSessionId)
    }

    func worktree(for session: SessionRecord) -> WorktreeRecord? {
        guard let worktreeId = session.worktreeId, let database else { return nil }
        return (try? database.fetchActiveWorktrees())?.first { $0.id == worktreeId }
    }

    func projectRoot(for projectId: String) -> String? {
        guard let database else { return nil }
        return (try? database.fetchProjects())?.first { $0.id == projectId }?.rootPath
    }

    var overflowAlert: QuotaOverflowAlert? {
        QuotaPolicyEngine.evaluateOverflowAlert(
            for: snapshot.claudeQuota ?? snapshot.codexQuota,
            consoleCreditsConfigured: true
        )
    }

    /// `Cmd+Shift+R`: Spawns a read-only cross-model review session on the opposite provider (Claude <-> Codex).
    func triggerCrossModelReview(for session: SessionRecord? = nil) {
        guard let target = session ?? selectedSession, let database else { return }
        let workingDir = worktree(for: target)?.path
            ?? projectRoot(for: target.projectId)
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let request = PhasePipelineEngine.buildCrossModelReviewRequest(
            fromSession: target,
            workingDirectory: workingDir
        )
        let reviewSession = SessionRecord(
            id: request.sessionId,
            projectId: target.projectId,
            worktreeId: target.worktreeId,
            title: "Review: \(target.title)",
            provider: request.provider,
            model: request.model,
            effortLevel: request.effortLevel,
            status: .idle,
            attentionBucket: .readyToReview
        )
        try? database.upsertSession(reviewSession)
        selectedSessionId = reviewSession.id
        statusBanner = "Spawned read-only \(request.provider.rawValue.uppercased()) cross-review (\(request.model))"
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

    /// Inline 1-keystroke `[Allow]` / `[Deny]` approval resolution without stealing focus.
    func resolveApproval(_ approval: PendingApprovalRecord, allow: Bool) {
        if let database {
            try? database.resolveApprovalInStore(approvalId: approval.id, allow: allow)
        }
        if let supervisor {
            Task {
                try? await supervisor.resolveApproval(
                    sessionId: approval.sessionId,
                    requestId: approval.requestId,
                    allow: allow
                )
            }
        }
    }

    func importFromT3Code() {
        guard let database else { return }
        let importer = T3CodeImporter(database: database)
        do {
            let result = try importer.importFromT3()
            statusBanner = "Imported \(result.importedProjects.count) projects, \(result.importedSessions.count) sessions in \(Int(result.elapsedMilliseconds))ms (read-only)"
        } catch {
            statusBanner = error.localizedDescription
        }
    }
}
