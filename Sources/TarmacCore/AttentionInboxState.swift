import Foundation
import GRDB

/// Reactive snapshot powering Tarmac's Attention Inbox rail and Quota HUD across all windows.
public struct AttentionInboxSnapshot: Sendable, Equatable {
    public var needsYou: [SessionRecord]
    public var readyToReview: [SessionRecord]
    public var working: [SessionRecord]
    public var done: [SessionRecord]
    public var pendingApprovalsBySessionId: [String: [PendingApprovalRecord]]
    public var claudeQuota: QuotaSnapshotRecord?
    public var codexQuota: QuotaSnapshotRecord?
    public var cacheHitRatio: Double?
    public var projectCount: Int

    public init(
        needsYou: [SessionRecord] = [],
        readyToReview: [SessionRecord] = [],
        working: [SessionRecord] = [],
        done: [SessionRecord] = [],
        pendingApprovalsBySessionId: [String: [PendingApprovalRecord]] = [:],
        claudeQuota: QuotaSnapshotRecord? = nil,
        codexQuota: QuotaSnapshotRecord? = nil,
        cacheHitRatio: Double? = nil,
        projectCount: Int = 0
    ) {
        self.needsYou = needsYou
        self.readyToReview = readyToReview
        self.working = working
        self.done = done
        self.pendingApprovalsBySessionId = pendingApprovalsBySessionId
        self.claudeQuota = claudeQuota
        self.codexQuota = codexQuota
        self.cacheHitRatio = cacheHitRatio
        self.projectCount = projectCount
    }

    public var totalSessionCount: Int {
        needsYou.count + readyToReview.count + working.count + done.count
    }

    public var actionableSessions: [SessionRecord] {
        needsYou + readyToReview
    }

    public func session(withId id: String) -> SessionRecord? {
        (needsYou + readyToReview + working + done).first { $0.id == id }
    }
}

/// Deterministic keyboard navigation for `Cmd+Shift+U` ("Jump to Next Blocked / Review Session").
public enum AttentionInboxNavigator {
    /// Returns the next session in priority order (`Needs You` first, then `Ready to Review`),
    /// cycling cleanly after `currentSessionId` without stealing focus unless invoked by the user.
    public static func nextActionableSessionId(
        from snapshot: AttentionInboxSnapshot,
        after currentSessionId: String?
    ) -> String? {
        let queue = snapshot.actionableSessions
        guard !queue.isEmpty else { return nil }

        guard let currentSessionId,
              let idx = queue.firstIndex(where: { $0.id == currentSessionId })
        else {
            return queue.first?.id
        }

        let nextIndex = (idx + 1) % queue.count
        return queue[nextIndex].id
    }
}

extension TarmacDatabase {
    /// Builds a consistent `AttentionInboxSnapshot` inside a single SQLite read transaction.
    public func fetchAttentionInboxSnapshot() throws -> AttentionInboxSnapshot {
        try pool.read { db in
            try Self.buildAttentionInboxSnapshot(in: db)
        }
    }

    /// Starts a live GRDB `ValueObservation` so all open Tarmac windows stay reactively in sync.
    @MainActor
    public func observeAttentionInbox(
        onError: @escaping @MainActor @Sendable (Error) -> Void,
        onChange: @escaping @MainActor @Sendable (AttentionInboxSnapshot) -> Void
    ) -> AnyDatabaseCancellable {
        let observation = ValueObservation.tracking { db in
            try Self.buildAttentionInboxSnapshot(in: db)
        }
        return observation.start(
            in: pool,
            scheduling: .immediate,
            onError: onError,
            onChange: onChange
        )
    }

    /// Resolves a pending approval inline and moves the session back to `.working` if no
    /// other pending approvals remain for that session.
    public func resolveApprovalInStore(approvalId: String, allow: Bool) throws {
        try pool.write { db in
            guard var approval = try PendingApprovalRecord.fetchOne(db, key: approvalId) else {
                return
            }
            approval.status = allow ? .allowed : .denied
            approval.resolvedAt = Date()
            try approval.update(db)

            let remainingCount = try PendingApprovalRecord
                .filter(Column("sessionId") == approval.sessionId)
                .filter(Column("status") == ApprovalStatus.pending.rawValue)
                .fetchCount(db)

            if remainingCount == 0,
               var session = try SessionRecord.fetchOne(db, key: approval.sessionId)
            {
                session.status = .running
                session.attentionBucket = .working
                session.updatedAt = Date()
                try session.update(db)
            }
        }
    }

    private static func buildAttentionInboxSnapshot(in db: Database) throws -> AttentionInboxSnapshot {
        let sessions = try SessionRecord.order(Column("updatedAt").desc).fetchAll(db)
        let pendingApprovals = try PendingApprovalRecord
            .filter(Column("status") == ApprovalStatus.pending.rawValue)
            .order(Column("createdAt").asc)
            .fetchAll(db)

        var approvalsBySession: [String: [PendingApprovalRecord]] = [:]
        for approval in pendingApprovals {
            approvalsBySession[approval.sessionId, default: []].append(approval)
        }

        var needsYou: [SessionRecord] = []
        var readyToReview: [SessionRecord] = []
        var working: [SessionRecord] = []
        var done: [SessionRecord] = []

        for session in sessions {
            if !(approvalsBySession[session.id]?.isEmpty ?? true) {
                needsYou.append(session)
            } else {
                switch session.attentionBucket {
                case .needsYou: needsYou.append(session)
                case .readyToReview: readyToReview.append(session)
                case .working: working.append(session)
                case .done: done.append(session)
                }
            }
        }

        let claudeQuota = try QuotaSnapshotRecord
            .filter(Column("provider") == AgentProvider.claude.rawValue)
            .order(Column("capturedAt").desc)
            .fetchOne(db)

        let codexQuota = try QuotaSnapshotRecord
            .filter(Column("provider") == AgentProvider.codex.rawValue)
            .order(Column("capturedAt").desc)
            .fetchOne(db)

        let row = try Row.fetchOne(
            db,
            sql: """
                SELECT
                    COALESCE(SUM(inputTokens), 0) AS totalInput,
                    COALESCE(SUM(cacheReadTokens), 0) AS totalCacheRead,
                    COALESCE(SUM(cacheWriteTokens), 0) AS totalCacheWrite
                FROM messages
                """
        )
        let totalInput = (row?["totalInput"] as Int?) ?? 0
        let totalCacheRead = (row?["totalCacheRead"] as Int?) ?? 0
        let totalCacheWrite = (row?["totalCacheWrite"] as Int?) ?? 0
        let denom = totalInput + totalCacheRead + totalCacheWrite
        let cacheHitRatio: Double? = denom > 0 ? Double(totalCacheRead) / Double(denom) : nil

        let projectCount = try ProjectRecord.fetchCount(db)

        return AttentionInboxSnapshot(
            needsYou: needsYou,
            readyToReview: readyToReview,
            working: working,
            done: done,
            pendingApprovalsBySessionId: approvalsBySession,
            claudeQuota: claudeQuota,
            codexQuota: codexQuota,
            cacheHitRatio: cacheHitRatio,
            projectCount: projectCount
        )
    }
}
