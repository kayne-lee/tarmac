import Foundation
import GRDB

public enum T3CodeImporterError: Error, LocalizedError, Sendable {
    case databaseNotFound(String)
    case unreadableDatabase(String)

    public var errorDescription: String? {
        switch self {
        case let .databaseNotFound(path):
            return "T3 Code database not found at \(path)"
        case let .unreadableDatabase(reason):
            return "Could not read T3 Code database: \(reason)"
        }
    }
}

public struct T3ImportResult: Sendable, Equatable {
    public var importedProjects: [ProjectRecord]
    public var importedWorktrees: [WorktreeRecord]
    public var importedSessions: [SessionRecord]
    public var warnings: [String]
    public var elapsedMilliseconds: Double

    public init(
        importedProjects: [ProjectRecord] = [],
        importedWorktrees: [WorktreeRecord] = [],
        importedSessions: [SessionRecord] = [],
        warnings: [String] = [],
        elapsedMilliseconds: Double = 0
    ) {
        self.importedProjects = importedProjects
        self.importedWorktrees = importedWorktrees
        self.importedSessions = importedSessions
        self.warnings = warnings
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// Non-destructive, strictly read-only importer for T3 Code's `~/.t3/userdata/statev2.sqlite`
/// and `<repo>/t3.json`.
///
/// Safety guarantees:
/// - Always opens SQLite with `SQLITE_OPEN_READONLY` (`Configuration.readonly = true`)
/// - Enforces `PRAGMA query_only = ON` on every connection
/// - Never uses `immutable=1` (safe alongside a live T3 Code WAL writer)
/// - Uses short read transactions and dynamic `PRAGMA table_info` introspection so T3 schema
///   upgrades never crash Tarmac.
public final class T3CodeImporter: Sendable {
    private let database: TarmacDatabase

    public init(database: TarmacDatabase) {
        self.database = database
    }

    public static func defaultT3DatabasePath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.t3/userdata/statev2.sqlite"
    }

    public func importFromT3(
        sourceDatabasePath: String = T3CodeImporter.defaultT3DatabasePath(),
        maxThreadsPerProject: Int = 50
    ) throws -> T3ImportResult {
        let startTime = Date()

        guard FileManager.default.fileExists(atPath: sourceDatabasePath) else {
            throw T3CodeImporterError.databaseNotFound(sourceDatabasePath)
        }

        var readOnlyConfig = Configuration()
        readOnlyConfig.readonly = true
        readOnlyConfig.prepareDatabase { db in
            try db.execute(sql: "PRAGMA query_only = ON")
            try db.execute(sql: "PRAGMA busy_timeout = 2000")
        }

        let sourceQueue: DatabaseQueue
        do {
            sourceQueue = try DatabaseQueue(path: sourceDatabasePath, configuration: readOnlyConfig)
        } catch {
            throw T3CodeImporterError.unreadableDatabase(error.localizedDescription)
        }

        let snapshot = try readSnapshot(from: sourceQueue, maxThreadsPerProject: maxThreadsPerProject)

        var result = T3ImportResult(warnings: snapshot.warnings)

        // One transaction, so a failure cannot leave a half-finished import. Rows Tarmac already
        // has are never touched: the user may have renamed, resumed or settled them since.
        let writeResult = try database.pool.write { db in
            var written = result
            try Self.write(snapshot, to: db, result: &written)
            return written
        }
        result = writeResult
        result.elapsedMilliseconds = Date().timeIntervalSince(startTime) * 1000.0
        return result
    }

    private static func write(_ snapshot: SourceSnapshot, to db: Database, result: inout T3ImportResult) throws {
        var projectBySourceId: [String: ProjectRecord] = [:]
        for rawProject in snapshot.projects {
            if let existing = try ProjectRecord
                .filter(Column("rootPath") == rawProject.rootPath || Column("id") == rawProject.id)
                .fetchOne(db) {
                projectBySourceId[rawProject.id] = existing
                continue
            }
            let record = ProjectRecord(
                id: rawProject.id,
                name: rawProject.name,
                rootPath: rawProject.rootPath,
                scripts: rawProject.scripts.isEmpty ? nil : rawProject.scripts,
                createdAt: rawProject.createdAt,
                updatedAt: rawProject.updatedAt
            )
            try record.insert(db)
            projectBySourceId[rawProject.id] = record
            result.importedProjects.append(record)
        }

        // Active after settled, so a reused path resolves to its live worktree.
        let knownWorktrees = try WorktreeRecord
            .order(sql: "settledAt IS NULL, createdAt")
            .fetchAll(db)
        var worktreeByPath = Dictionary(knownWorktrees.map { ($0.path, $0) }) { $1 }
        let pathsInUse = Set(snapshot.threads.filter { $0.settledAt == nil }.compactMap(\.worktreePath))

        for rawThread in snapshot.threads {
            guard let project = projectBySourceId[rawThread.projectId],
                  try !SessionRecord.exists(db, key: rawThread.id)
            else { continue }

            let sessionBinding = snapshot.sessionBindings[rawThread.id]
            // The thread knows its current provider. A binding may belong to an earlier one.
            let rawProvider = rawThread.providerHint ?? sessionBinding?.provider ?? ""
            guard let provider = mapProvider(rawProvider) else {
                if !rawProvider.isEmpty {
                    result.warnings.append(
                        "Skipped thread '\(rawThread.title)' with unsupported provider '\(rawProvider)'"
                    )
                }
                continue
            }

            var worktreeId: String?
            if let path = rawThread.worktreePath, !path.isEmpty, path != project.rootPath {
                let isLive = pathsInUse.contains(path) && FileManager.default.fileExists(atPath: path)
                if let existing = worktreeByPath[path], existing.settledAt == nil || !isLive {
                    worktreeId = existing.id
                } else {
                    let slugBase = rawThread.branch ?? URL(fileURLWithPath: path).lastPathComponent
                    let sanitized = WorktreeSandbox.sanitizeSlug(slugBase)
                    let slug = sanitized.isEmpty ? "imported-\(rawThread.id.prefix(8))" : sanitized
                    let worktree = WorktreeRecord(
                        projectId: project.id,
                        slug: slug,
                        branchName: rawThread.branch ?? slug,
                        path: path,
                        portBase: try TarmacDatabase.nextAvailablePortBase(db),
                        createdAt: rawThread.createdAt,
                        settledAt: isLive ? nil : (rawThread.settledAt ?? rawThread.updatedAt)
                    )
                    try worktree.insert(db)
                    worktreeByPath[path] = worktree
                    worktreeId = worktree.id
                    result.importedWorktrees.append(worktree)
                }
            }

            let (status, bucket) = mapStatusAndBucket(
                rawStatus: sessionBinding?.status,
                pendingApprovals: rawThread.pendingApprovalCount,
                settledAt: rawThread.settledAt
            )
            let session = SessionRecord(
                id: rawThread.id,
                projectId: project.id,
                worktreeId: worktreeId,
                title: rawThread.title,
                provider: provider,
                // Empty means "use the CLI's own default model".
                model: rawThread.modelHint ?? sessionBinding?.model ?? "",
                effortLevel: rawThread.effortHint ?? "medium",
                nativeSessionId: rawThread.nativeSessionId ?? sessionBinding?.nativeSessionId,
                status: status,
                attentionBucket: bucket,
                createdAt: rawThread.createdAt,
                updatedAt: rawThread.updatedAt
            )
            try session.insert(db)
            result.importedSessions.append(session)
        }
    }

    // MARK: - Dynamic Schema Introspection & Snapshot Reading

    private struct RawProject {
        let id: String
        let name: String
        let rootPath: String
        let scripts: [T3ProjectConfig.Script]
        let createdAt: Date
        let updatedAt: Date
    }

    private struct RawThread {
        let id: String
        let projectId: String
        let title: String
        let branch: String?
        let worktreePath: String?
        let providerHint: String?
        let modelHint: String?
        let effortHint: String?
        let nativeSessionId: String?
        let pendingApprovalCount: Int
        let settledAt: Date?
        let createdAt: Date
        let updatedAt: Date
    }

    private struct RawSessionBinding {
        let provider: String?
        let nativeSessionId: String?
        let model: String?
        let status: String?
    }

    private struct SourceSnapshot {
        var projects: [RawProject] = []
        var threads: [RawThread] = []
        var sessionBindings: [String: RawSessionBinding] = [:]
        var warnings: [String] = []
    }

    private func readSnapshot(from source: DatabaseQueue, maxThreadsPerProject: Int) throws -> SourceSnapshot {
        var snapshot = SourceSnapshot()
        let tables = Set(
            try source.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        )

        // 1. Projects
        if let projectTable = ["projection_projects", "projects"].first(where: { tables.contains($0) }) {
            let cols = try tableColumns(projectTable, in: source)
            snapshot.projects = try readProjects(from: source, table: projectTable, columns: cols)
        } else {
            snapshot.warnings.append("No projects table found in T3 database.")
        }

        // 2. Session bindings (merge legacy projection_thread_sessions, v2 provider sessions, and runtime table)
        if tables.contains("projection_thread_sessions") {
            let cols = try tableColumns("projection_thread_sessions", in: source)
            try mergeSessionBindings(
                from: source,
                table: "projection_thread_sessions",
                columns: cols,
                into: &snapshot.sessionBindings
            )
        }
        if tables.contains("orchestration_v2_projection_provider_sessions") {
            let cols = try tableColumns("orchestration_v2_projection_provider_sessions", in: source)
            try mergeSessionBindings(
                from: source,
                table: "orchestration_v2_projection_provider_sessions",
                columns: cols,
                into: &snapshot.sessionBindings
            )
        }
        if tables.contains("provider_session_runtime") {
            let cols = try tableColumns("provider_session_runtime", in: source)
            try mergeRuntimeBindings(
                from: source,
                table: "provider_session_runtime",
                columns: cols,
                into: &snapshot.sessionBindings
            )
        }

        let nativeIdByProviderThread = try readNativeThreadIds(from: source, tables: tables)

        // 3. Threads (projection_threads preferred, plus orchestration_v2_projection_threads fallback)
        var seenThreadIds = Set<String>()
        for candidate in ["projection_threads", "orchestration_v2_projection_threads", "threads"] {
            guard tables.contains(candidate) else { continue }
            let cols = try tableColumns(candidate, in: source)
            let rows = try readThreads(
                from: source,
                table: candidate,
                columns: cols,
                nativeIdByProviderThread: nativeIdByProviderThread
            )
            for row in rows where !seenThreadIds.contains(row.id) {
                seenThreadIds.insert(row.id)
                snapshot.threads.append(row)
            }
        }

        // Bound threads per project by recency.
        if maxThreadsPerProject > 0 {
            var countByProject: [String: Int] = [:]
            let sorted = snapshot.threads.sorted { $0.updatedAt > $1.updatedAt }
            snapshot.threads = sorted.filter { thread in
                let count = countByProject[thread.projectId, default: 0]
                guard count < maxThreadsPerProject else { return false }
                countByProject[thread.projectId] = count + 1
                return true
            }
        }

        return snapshot
    }

    /// Every query runs in its own transaction and rows are decoded after it ends, so T3 Code's
    /// writer and checkpoints are never held up for more than a few milliseconds.
    private func fetchRows(from source: DatabaseQueue, sql: String) throws -> [Row] {
        try source.read { try Row.fetchAll($0, sql: sql) }
    }

    private func tableColumns(_ table: String, in source: DatabaseQueue) throws -> Set<String> {
        let rows = try fetchRows(from: source, sql: "PRAGMA table_info(\(table))")
        return Set(rows.compactMap { $0["name"] as String? })
    }

    private func readProjects(
        from source: DatabaseQueue,
        table: String,
        columns: Set<String>
    ) throws -> [RawProject] {
        guard let idCol = firstColumn(["project_id", "id"], in: columns),
              let pathCol = firstColumn(["workspace_root", "root_path", "rootPath"], in: columns)
        else {
            return []
        }

        let nameCol = firstColumn(["title", "name"], in: columns)
        let scriptsCol = firstColumn(["scripts_json"], in: columns)
        let createdCol = firstColumn(["created_at", "createdAt"], in: columns)
        let updatedCol = firstColumn(["updated_at", "updatedAt"], in: columns)
        let deletedCol = firstColumn(["deleted_at", "deletedAt"], in: columns)

        var selectCols = [idCol, pathCol]
        for col in [nameCol, scriptsCol, createdCol, updatedCol, deletedCol].compactMap({ $0 }) {
            if !selectCols.contains(col) { selectCols.append(col) }
        }

        var sql = "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)"
        if let deletedCol {
            sql += " WHERE \(deletedCol) IS NULL"
        }

        let rows = try fetchRows(from: source, sql: sql)
        return rows.compactMap { row in
            guard let id: String = row[idCol],
                  let rootPath: String = row[pathCol],
                  !rootPath.isEmpty
            else {
                return nil
            }
            let fallbackName = URL(fileURLWithPath: rootPath).lastPathComponent
            let name = nameCol.flatMap { row[$0] as String? } ?? fallbackName
            let scriptsJson = scriptsCol.flatMap { row[$0] as String? }
            let scripts = Self.parseScripts(fromJson: scriptsJson)
            let createdAt = Self.parseDate(createdCol.flatMap { row[$0] }) ?? Date()
            let updatedAt = Self.parseDate(updatedCol.flatMap { row[$0] }) ?? createdAt
            return RawProject(
                id: id,
                name: name.isEmpty ? fallbackName : name,
                rootPath: rootPath,
                scripts: scripts,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
        }
    }

    /// Maps T3's internal provider-thread ids to the session ids the CLIs can resume.
    private func readNativeThreadIds(from source: DatabaseQueue, tables: Set<String>) throws -> [String: String] {
        let table = "orchestration_v2_projection_provider_threads"
        guard tables.contains(table),
              try tableColumns(table, in: source).isSuperset(of: ["provider_thread_id", "payload_json"])
        else { return [:] }
        let rows = try fetchRows(from: source, sql: "SELECT provider_thread_id, payload_json FROM \(table)")
        return rows.reduce(into: [:]) { ids, row in
            guard let id: String = row["provider_thread_id"],
                  let ref = Self.jsonObject(row["payload_json"])["nativeThreadRef"] as? [String: Any],
                  let nativeId = ref["nativeId"] as? String
            else { return }
            ids[id] = nativeId
        }
    }

    private func readThreads(
        from source: DatabaseQueue,
        table: String,
        columns: Set<String>,
        nativeIdByProviderThread: [String: String]
    ) throws -> [RawThread] {
        guard let idCol = firstColumn(["thread_id", "id"], in: columns),
              let projectIdCol = firstColumn(["project_id", "projectId"], in: columns)
        else {
            return []
        }

        let titleCol = firstColumn(["title"], in: columns)
        let branchCol = firstColumn(["branch"], in: columns)
        let worktreeCol = firstColumn(["worktree_path", "worktreePath"], in: columns)
        let providerCol = firstColumn(["default_provider", "provider_name", "provider"], in: columns)
        let modelSelectionCol = firstColumn(["model_selection_json"], in: columns)
        let activeProviderThreadCol = firstColumn(["active_provider_thread_id"], in: columns)
        let pendingApprovalCol = firstColumn(["pending_approval_count"], in: columns)
        let settledCol = firstColumn(["settled_at", "settledAt"], in: columns)
        let createdCol = firstColumn(["created_at", "createdAt"], in: columns)
        let updatedCol = firstColumn(["updated_at", "updatedAt"], in: columns)
        // Current T3 versions keep most thread fields only in this JSON column.
        let payloadCol = firstColumn(["payload_json"], in: columns)
        let hiddenCols = ["deleted_at", "deletedAt", "archived_at"].filter(columns.contains)

        var selectCols = [idCol, projectIdCol]
        for col in [
            titleCol, branchCol, worktreeCol, providerCol, modelSelectionCol,
            activeProviderThreadCol, pendingApprovalCol, settledCol, createdCol,
            updatedCol, payloadCol
        ].compactMap({ $0 }) {
            if !selectCols.contains(col) { selectCols.append(col) }
        }

        var sql = "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)"
        if !hiddenCols.isEmpty {
            sql += " WHERE " + hiddenCols.map { "\($0) IS NULL" }.joined(separator: " AND ")
        }

        let rows = try fetchRows(from: source, sql: sql)
        return rows.compactMap { row in
            guard let id: String = row[idCol],
                  let projectId: String = row[projectIdCol]
            else {
                return nil
            }
            let title = titleCol.flatMap { row[$0] as String? } ?? "Imported Thread"
            let payload = Self.jsonObject(payloadCol.flatMap { row[$0] as String? })
            let branch = branchCol.flatMap { row[$0] as String? } ?? payload["branch"] as? String
            let worktreePath = worktreeCol.flatMap { row[$0] as String? } ?? payload["worktreePath"] as? String
            let modelSelection = Self.parseModelSelection(
                modelSelectionCol.map { Self.jsonObject(row[$0] as String?) }
                    ?? payload["modelSelection"] as? [String: Any] ?? [:]
            )
            let providerHint = providerCol.flatMap { row[$0] as String? } ?? modelSelection.provider
            let pendingApprovals = pendingApprovalCol.flatMap { row[$0] as Int? } ?? 0
            let settledAt = Self.parseDate(settledCol.flatMap { row[$0] })
                ?? Self.parseDate((payload["settledAt"] as? String)?.databaseValue)
            let createdAt = Self.parseDate(createdCol.flatMap { row[$0] }) ?? Date()
            let updatedAt = Self.parseDate(updatedCol.flatMap { row[$0] }) ?? createdAt

            return RawThread(
                id: id,
                projectId: projectId,
                title: title.isEmpty ? "Imported Thread" : title,
                branch: branch,
                worktreePath: worktreePath,
                providerHint: providerHint,
                modelHint: modelSelection.model,
                effortHint: modelSelection.effort,
                nativeSessionId: activeProviderThreadCol
                    .flatMap { row[$0] as String? }
                    .flatMap { nativeIdByProviderThread[$0] },
                pendingApprovalCount: pendingApprovals,
                settledAt: settledAt,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
        }
    }

    private func mergeSessionBindings(
        from source: DatabaseQueue,
        table: String,
        columns: Set<String>,
        into bindings: inout [String: RawSessionBinding]
    ) throws {
        guard let threadIdCol = firstColumn(["thread_id", "threadId"], in: columns) else { return }
        let providerCol = firstColumn(["provider_name", "provider"], in: columns)
        // In the v2 tables these columns hold T3's own ids, which no CLI can resume.
        let hasNativeIds = !table.hasPrefix("orchestration_v2")
        let sessionIdCol = hasNativeIds ? firstColumn(["provider_session_id", "provider_thread_id"], in: columns) : nil
        let threadSessionIdCol = hasNativeIds ? firstColumn(["provider_thread_id"], in: columns) : nil
        let modelCol = firstColumn(["model"], in: columns)
        let statusCol = firstColumn(["status"], in: columns)

        var selectCols = [threadIdCol]
        for col in [providerCol, sessionIdCol, threadSessionIdCol, modelCol, statusCol].compactMap({ $0 }) {
            if !selectCols.contains(col) { selectCols.append(col) }
        }

        let rows = try fetchRows(from: source, sql: "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)")
        for row in rows {
            guard let threadId: String = row[threadIdCol] else { continue }
            let provider = providerCol.flatMap { row[$0] as String? }
            let nativeId = sessionIdCol.flatMap { row[$0] as String? }
                ?? threadSessionIdCol.flatMap { row[$0] as String? }
            let model = modelCol.flatMap { row[$0] as String? }
            let status = statusCol.flatMap { row[$0] as String? }

            let existing = bindings[threadId]
            bindings[threadId] = RawSessionBinding(
                provider: provider ?? existing?.provider,
                nativeSessionId: nativeId ?? existing?.nativeSessionId,
                model: model ?? existing?.model,
                status: status ?? existing?.status
            )
        }
    }

    private func mergeRuntimeBindings(
        from source: DatabaseQueue,
        table: String,
        columns: Set<String>,
        into bindings: inout [String: RawSessionBinding]
    ) throws {
        guard let threadIdCol = firstColumn(["thread_id"], in: columns) else { return }
        let providerCol = firstColumn(["provider_name", "provider"], in: columns)
        let statusCol = firstColumn(["status"], in: columns)
        let cursorCol = firstColumn(["resume_cursor_json"], in: columns)

        var selectCols = [threadIdCol]
        for col in [providerCol, statusCol, cursorCol].compactMap({ $0 }) {
            if !selectCols.contains(col) { selectCols.append(col) }
        }

        let rows = try fetchRows(from: source, sql: "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)")
        for row in rows {
            guard let threadId: String = row[threadIdCol] else { continue }
            let provider = providerCol.flatMap { row[$0] as String? }
            let status = statusCol.flatMap { row[$0] as String? }
            let cursorSessionId = Self.extractSessionId(fromCursorJson: cursorCol.flatMap { row[$0] as String? })

            let existing = bindings[threadId]
            bindings[threadId] = RawSessionBinding(
                provider: existing?.provider ?? provider,
                nativeSessionId: existing?.nativeSessionId ?? cursorSessionId,
                model: existing?.model,
                status: existing?.status ?? status
            )
        }
    }

    // MARK: - Mapping Helpers

    private func firstColumn(_ candidates: [String], in available: Set<String>) -> String? {
        candidates.first { available.contains($0) }
    }

    private static func mapProvider(_ raw: String) -> AgentProvider? {
        let normalized = raw.lowercased()
        if normalized.contains("claude") || normalized.contains("anthropic") {
            return .claude
        }
        if normalized.contains("codex") || normalized.contains("openai") {
            return .codex
        }
        return nil
    }

    private static func mapStatusAndBucket(
        rawStatus: String?,
        pendingApprovals: Int,
        settledAt: Date?
    ) -> (SessionStatus, AttentionBucket) {
        if pendingApprovals > 0 {
            return (.waitingApproval, .needsYou)
        }
        if settledAt != nil {
            return (.settled, .done)
        }
        let status = (rawStatus ?? "").lowercased()
        switch status {
        case "running", "working", "in_progress", "starting":
            return (.running, .working)
        case "waiting", "waiting_approval", "needs_approval":
            return (.waitingApproval, .needsYou)
        case "error", "failed":
            return (.failed, .needsYou)
        case "ready", "completed":
            return (.completed, .readyToReview)
        default:
            return (.idle, .done)
        }
    }

    private static func parseScripts(fromJson json: String?) -> [T3ProjectConfig.Script] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([T3ProjectConfig.Script].self, from: data)) ?? []
    }

    private static func jsonObject(_ json: String?) -> [String: Any] {
        json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
    }

    private static func parseModelSelection(
        _ selection: [String: Any]
    ) -> (provider: String?, model: String?, effort: String?) {
        // `options` is a dictionary in older T3 versions and a list of {id, value} in current ones.
        var options = selection["options"] as? [String: Any] ?? [:]
        for option in selection["options"] as? [[String: Any]] ?? [] {
            if let id = option["id"] as? String { options[id] = option["value"] }
        }
        return (
            provider: (selection["provider"] ?? selection["providerName"] ?? selection["instanceId"]) as? String,
            model: selection["model"] as? String,
            effort: (options["reasoningEffort"] ?? options["effort"] ?? selection["effort"]) as? String
        )
    }

    private static func extractSessionId(fromCursorJson json: String?) -> String? {
        let dict = jsonObject(json)
        return (dict["sessionId"] as? String)
            ?? (dict["threadId"] as? String)
            ?? (dict["conversationId"] as? String)
    }

    private static func parseDate(_ value: DatabaseValue?) -> Date? {
        guard let value, !value.isNull else { return nil }
        if let str = String.fromDatabaseValue(value) {
            if let date = (try? Date(str, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
                ?? (try? Date(str, strategy: .iso8601)) { return date }
        }
        if let seconds = Double.fromDatabaseValue(value) {
            // Heuristic: milliseconds vs seconds since epoch.
            return seconds > 10_000_000_000
                ? Date(timeIntervalSince1970: seconds / 1000.0)
                : Date(timeIntervalSince1970: seconds)
        }
        return nil
    }
}
