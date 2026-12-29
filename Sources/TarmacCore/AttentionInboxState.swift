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
    /// Share of prompt tokens served from cache over the last five hours.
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

/// One rate-limit window that has not reset yet.
public struct QuotaWindow: Sendable, Equatable {
    public static let fiveHours: TimeInterval = 5 * 3600
    public static let sevenDays: TimeInterval = 7 * 86_400

    public var utilization: Double
    public var resetsAt: Date?
    public var duration: TimeInterval

    /// Utilization at reset if use continues at the current rate. Nil while the window is too
    /// young (under 5%) for the rate to mean anything.
    public func projectedUtilization(at now: Date = Date()) -> Double? {
        guard let resetsAt else { return nil }
        let elapsed = 1 - resetsAt.timeIntervalSince(now) / duration
        return elapsed >= 0.05 && elapsed <= 1 ? utilization / elapsed : nil
    }
}

extension QuotaSnapshotRecord {
    public func fiveHourWindow(at now: Date = Date()) -> QuotaWindow? {
        Self.window(fiveHourUtilization, resetsAt, QuotaWindow.fiveHours, capturedAt, now)
    }

    public func sevenDayWindow(at now: Date = Date()) -> QuotaWindow? {
        Self.window(sevenDayUtilization, sevenDayResetsAt, QuotaWindow.sevenDays, capturedAt, now)
    }

    private static func window(
        _ utilization: Double?, _ resetsAt: Date?, _ duration: TimeInterval, _ capturedAt: Date, _ now: Date
    ) -> QuotaWindow? {
        guard let utilization, resetsAt ?? capturedAt.addingTimeInterval(duration) > now else { return nil }
        return QuotaWindow(utilization: utilization, resetsAt: resetsAt, duration: duration)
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
                WHERE createdAt > ?
                """,
            arguments: [Date().addingTimeInterval(-QuotaWindow.fiveHours)]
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
