import Foundation
import GRDB

public enum TarmacDatabaseError: Error, LocalizedError, Sendable {
    case noFreePortBlock

    public var errorDescription: String? {
        "All worktree port blocks are in use. Settle a worktree to free one."
    }
}

public final class TarmacDatabase: Sendable {
    public let pool: DatabasePool

    public init(path: String) throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA busy_timeout = 5000")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }

        let directory = (path as NSString).deletingLastPathComponent
        if !directory.isEmpty {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
        }

        self.pool = try DatabasePool(path: path, configuration: config)
        try Self.migrator.migrate(pool)
    }

    public static func defaultPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.tarmac/tarmac.sqlite"
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_schema") { db in
            try db.create(table: "projects") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("rootPath", .text).notNull().unique()
                t.column("defaultBranch", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }

            try db.create(table: "worktrees") { t in
                t.primaryKey("id", .text)
                t.column("projectId", .text).notNull()
                    .references("projects", onDelete: .cascade)
                t.column("slug", .text).notNull()
                t.column("branchName", .text).notNull()
                t.column("path", .text).notNull()
                t.column("portBase", .integer).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("settledAt", .datetime)
            }
            // Settled worktrees release their path and port block for reuse.
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_worktrees_active_path ON worktrees(path) WHERE settledAt IS NULL;
                CREATE UNIQUE INDEX idx_worktrees_active_port ON worktrees(portBase) WHERE settledAt IS NULL;
                """)

            try db.create(table: "sessions") { t in
                t.primaryKey("id", .text)
                t.column("projectId", .text).notNull()
                    .references("projects", onDelete: .cascade)
                t.column("worktreeId", .text)
                    .references("worktrees", onDelete: .setNull)
                t.column("title", .text).notNull()
                t.column("provider", .text).notNull()
                t.column("model", .text).notNull()
                t.column("effortLevel", .text).notNull()
                t.column("nativeSessionId", .text)
                t.column("status", .text).notNull()
                t.column("attentionBucket", .text).notNull()
                t.column("usesApiCreditOverflow", .boolean).notNull().defaults(to: false)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(index: "idx_sessions_attention", on: "sessions", columns: ["attentionBucket", "updatedAt"])

            try db.create(table: "messages") { t in
                t.primaryKey("id", .text)
                t.column("sessionId", .text).notNull()
                    .references("sessions", onDelete: .cascade)
                t.column("role", .text).notNull()
                t.column("content", .text).notNull()
                t.column("inputTokens", .integer).notNull().defaults(to: 0)
                t.column("cacheReadTokens", .integer).notNull().defaults(to: 0)
                t.column("cacheWriteTokens", .integer).notNull().defaults(to: 0)
                t.column("outputTokens", .integer).notNull().defaults(to: 0)
                t.column("costUsd", .double).notNull().defaults(to: 0)
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(index: "idx_messages_session", on: "messages", columns: ["sessionId", "createdAt"])

            try db.create(table: "pending_approvals") { t in
                t.primaryKey("id", .text)
                t.column("sessionId", .text).notNull()
                    .references("sessions", onDelete: .cascade)
                t.column("requestId", .text).notNull()
                t.column("toolName", .text).notNull()
                t.column("summary", .text).notNull()
                t.column("rawPayloadJson", .text).notNull()
                t.column("status", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("resolvedAt", .datetime)
            }
            try db.create(index: "idx_approvals_status", on: "pending_approvals", columns: ["status", "createdAt"])

            try db.create(table: "quota_snapshots") { t in
                t.primaryKey("id", .text)
                t.column("provider", .text).notNull()
                t.column("fiveHourUtilization", .double)
                t.column("sevenDayUtilization", .double)
                t.column("resetsAt", .datetime)
                t.column("capturedAt", .datetime).notNull()
            }
            try db.create(index: "idx_quota_provider", on: "quota_snapshots", columns: ["provider", "capturedAt"])
        }

        migrator.registerMigration("v2_process_groups") { db in
            try db.create(table: "process_groups") { t in
                t.primaryKey("pgid", .integer)
                t.column("worktreeId", .text).notNull()
                    .references("worktrees", onDelete: .cascade)
                t.column("leaderStartedAt", .double).notNull()
                t.column("command", .text).notNull()
            }
        }

        migrator.registerMigration("v3_project_scripts") { db in
            try db.alter(table: "projects") { t in
                t.add(column: "scripts", .jsonText)
            }
        }

        migrator.registerMigration("v4_live_telemetry") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "contextTokens", .integer).notNull().defaults(to: 0)
                t.add(column: "nativeCostUsd", .double)
            }
            try db.alter(table: "quota_snapshots") { t in
                t.add(column: "sevenDayResetsAt", .datetime)
            }
        }

        migrator.registerMigration("v5_quota_stretching") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "isReadOnly", .boolean).notNull().defaults(to: false)
                t.add(column: "coldTokens", .integer).notNull().defaults(to: 0)
            }
            try db.alter(table: "messages") { t in
                t.add(column: "model", .text).notNull().defaults(to: "")
                t.add(column: "coldWriteTokens", .integer).notNull().defaults(to: 0)
            }
        }

        migrator.registerMigration("v6_permission_mode") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "permissionMode", .text).notNull().defaults(to: PermissionMode.supervised.rawValue)
            }
        }

        return migrator
    }

    // MARK: - Projects

    public func upsertProject(_ project: ProjectRecord) throws {
        try pool.write { db in
            try project.save(db)
        }
    }

    public func fetchProjects() throws -> [ProjectRecord] {
        try pool.read { db in
            try ProjectRecord.order(Column("updatedAt").desc).fetchAll(db)
        }
    }

    // MARK: - Worktrees

    public func upsertWorktree(_ worktree: WorktreeRecord) throws {
        try pool.write { db in
            try worktree.save(db)
        }
    }

    public func deleteWorktree(id: String) throws {
        _ = try pool.write { db in
            try WorktreeRecord.deleteOne(db, key: id)
        }
    }

    public func fetchActiveWorktrees(projectId: String? = nil) throws -> [WorktreeRecord] {
        try pool.read { db in
            var query = WorktreeRecord.filter(Column("settledAt") == nil)
            if let projectId {
                query = query.filter(Column("projectId") == projectId)
            }
            return try query.order(Column("createdAt").desc).fetchAll(db)
        }
    }

    /// Allocates a free port block and inserts the worktree in one transaction, so concurrent
    /// callers can never be handed the same block.
    @discardableResult
    public func insertWorktree(allocatingPort makeRecord: (_ portBase: Int) -> WorktreeRecord) throws -> WorktreeRecord {
        try pool.write { db in
            let worktree = makeRecord(try Self.nextAvailablePortBase(db))
            try worktree.insert(db)
            return worktree
        }
    }

    static func nextAvailablePortBase(_ db: Database) throws -> Int {
        let usedPorts = try Set(
            Int.fetchAll(db, sql: "SELECT portBase FROM worktrees WHERE settledAt IS NULL")
        )
        guard let free = stride(from: 10_000, through: 65_520, by: 10).first(where: { !usedPorts.contains($0) }) else {
            throw TarmacDatabaseError.noFreePortBlock
        }
        return free
    }

    // MARK: - Process Groups

    public func recordProcessGroup(_ group: ProcessGroupRecord) throws {
        try pool.write { db in
            try group.save(db)
        }
    }

    public func fetchProcessGroups(worktreeId: String? = nil) throws -> [ProcessGroupRecord] {
        try pool.read { db in
            guard let worktreeId else { return try ProcessGroupRecord.fetchAll(db) }
            return try ProcessGroupRecord.filter(Column("worktreeId") == worktreeId).fetchAll(db)
        }
    }

    public func deleteProcessGroup(pgid: Int32) throws {
        _ = try pool.write { db in
            try ProcessGroupRecord.deleteOne(db, key: pgid)
        }
    }

    // MARK: - Sessions & Attention Inbox

    public func upsertSession(_ session: SessionRecord) throws {
        try pool.write { db in
            try session.save(db)
        }
    }

    public func fetchSession(id: String) throws -> SessionRecord? {
        try pool.read { db in
            try SessionRecord.fetchOne(db, key: id)
        }
    }

    /// Changes only the fields `change` touches, inside one transaction. Does nothing if the
    /// session no longer exists.
    public func updateSession(id: String, _ change: (inout SessionRecord) -> Void) throws {
        try pool.write { db in
            guard var session = try SessionRecord.fetchOne(db, key: id) else { return }
            try session.updateChanges(db, modify: change)
        }
    }

    public func fetchAttentionInboxSessions() throws -> [SessionRecord] {
        let sessions = try pool.read { db in
            try SessionRecord.fetchAll(db)
        }
        return sessions.sorted { lhs, rhs in
            if lhs.attentionBucket.sortRank != rhs.attentionBucket.sortRank {
                return lhs.attentionBucket.sortRank < rhs.attentionBucket.sortRank
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    // MARK: - Messages

    public func appendMessage(_ message: MessageRecord) throws {
        try pool.write { db in
            try message.insert(db)
        }
    }

    public func fetchMessages(sessionId: String) throws -> [MessageRecord] {
        try pool.read { db in
            try MessageRecord
                .filter(Column("sessionId") == sessionId)
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }
    }

    // MARK: - Approvals

    public func upsertApproval(_ approval: PendingApprovalRecord) throws {
        try pool.write { db in
            try approval.save(db)
        }
    }

    public func fetchPendingApprovals() throws -> [PendingApprovalRecord] {
        try pool.read { db in
            try PendingApprovalRecord
                .filter(Column("status") == ApprovalStatus.pending.rawValue)
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }
    }

    /// Closes pending approvals of a session: one request, or all of them when `requestId` is nil.
    public func closeApprovals(sessionId: String, requestId: String? = nil, as status: ApprovalStatus) throws {
        _ = try pool.write { db in
            var pending = PendingApprovalRecord
                .filter(Column("sessionId") == sessionId)
                .filter(Column("status") == ApprovalStatus.pending.rawValue)
            if let requestId { pending = pending.filter(Column("requestId") == requestId) }
            try pending.updateAll(db, Column("status").set(to: status.rawValue), Column("resolvedAt").set(to: Date()))
        }
    }

    // MARK: - Quota Snapshots

    /// Providers often report one window at a time. The other window is carried over from the last
    /// snapshot until it resets, so the latest row always describes both.
    @discardableResult
    public func recordQuotaSnapshot(_ snapshot: QuotaSnapshotRecord) throws -> QuotaSnapshotRecord {
        try pool.write { db in
            var merged = snapshot
            let previous = try QuotaSnapshotRecord
                .filter(Column("provider") == snapshot.provider.rawValue)
                .order(Column("capturedAt").desc)
                .fetchOne(db)
            if let previous {
                if merged.fiveHourUtilization == nil, previous.resetsAt ?? .distantFuture > snapshot.capturedAt {
                    merged.fiveHourUtilization = previous.fiveHourUtilization
                    merged.resetsAt = previous.resetsAt
                }
                if merged.sevenDayUtilization == nil, previous.sevenDayResetsAt ?? .distantFuture > snapshot.capturedAt {
                    merged.sevenDayUtilization = previous.sevenDayUtilization
                    merged.sevenDayResetsAt = previous.sevenDayResetsAt
                }
            }
            try merged.insert(db)
            return merged
        }
    }

    public func latestQuotaSnapshot(provider: AgentProvider) throws -> QuotaSnapshotRecord? {
        try pool.read { db in
            try QuotaSnapshotRecord
                .filter(Column("provider") == provider.rawValue)
                .order(Column("capturedAt").desc)
                .fetchOne(db)
        }
    }
}
