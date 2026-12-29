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
    public var importedScriptsByProjectId: [String: [T3ProjectConfig.Script]]
    public var warnings: [String]
    public var elapsedMilliseconds: Double

    public init(
        importedProjects: [ProjectRecord] = [],
        importedWorktrees: [WorktreeRecord] = [],
        importedSessions: [SessionRecord] = [],
        importedScriptsByProjectId: [String: [T3ProjectConfig.Script]] = [:],
        warnings: [String] = [],
        elapsedMilliseconds: Double = 0
    ) {
        self.importedProjects = importedProjects
        self.importedWorktrees = importedWorktrees
        self.importedSessions = importedSessions
        self.importedScriptsByProjectId = importedScriptsByProjectId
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

        // Snapshot schema and rows inside short read-only transactions.
        let snapshot = try sourceQueue.read { db in
            try readSnapshot(from: db, maxThreadsPerProject: maxThreadsPerProject)
        }

        var result = T3ImportResult(warnings: snapshot.warnings)

        // Upsert projects (deduplicating by rootPath if already present in Tarmac).
        let existingProjects = try database.fetchProjects()
        var projectIdBySourceId: [String: String] = [:]
        var projectRootById: [String: String] = [:]

        for rawProject in snapshot.projects {
            let existing = existingProjects.first { $0.rootPath == rawProject.rootPath }
            let resolvedId = existing?.id ?? rawProject.id
            let record = ProjectRecord(
                id: resolvedId,
                name: rawProject.name,
                rootPath: rawProject.rootPath,
                defaultBranch: existing?.defaultBranch ?? "main",
                createdAt: existing?.createdAt ?? rawProject.createdAt,
                updatedAt: rawProject.updatedAt
            )
            try database.upsertProject(record)
            projectIdBySourceId[rawProject.id] = resolvedId
            projectRootById[resolvedId] = record.rootPath
            result.importedProjects.append(record)

            // Prefer on-disk <repo>/t3.json; fall back to scripts_json stored in statev2.sqlite.
            if let diskConfig = try? T3ProjectConfig.load(fromRepoRoot: record.rootPath),
               !diskConfig.scripts.isEmpty
            {
                result.importedScriptsByProjectId[resolvedId] = diskConfig.scripts
            } else if !rawProject.scripts.isEmpty {
                result.importedScriptsByProjectId[resolvedId] = rawProject.scripts
            }
        }

        // Upsert worktrees and sessions.
        let existingWorktrees = try database.fetchActiveWorktrees()
        var worktreeIdByPath: [String: String] = Dictionary(
            uniqueKeysWithValues: existingWorktrees.map { ($0.path, $0.id) }
        )

        for rawThread in snapshot.threads {
            guard let tarmacProjectId = projectIdBySourceId[rawThread.projectId] else {
                continue
            }

            let sessionBinding = snapshot.sessionBindings[rawThread.id]
            let rawProvider = sessionBinding?.provider
                ?? rawThread.providerHint
                ?? ""

            guard let provider = Self.mapProvider(rawProvider) else {
                if !rawProvider.isEmpty {
                    result.warnings.append(
                        "Skipped thread '\(rawThread.title)' with unsupported provider '\(rawProvider)'"
                    )
                }
                continue
            }

            var resolvedWorktreeId: String?
            if let worktreePath = rawThread.worktreePath,
               !worktreePath.isEmpty,
               worktreePath != projectRootById[tarmacProjectId]
            {
                if let existingId = worktreeIdByPath[worktreePath] {
                    resolvedWorktreeId = existingId
                } else {
                    let slugBase = rawThread.branch
                        ?? URL(fileURLWithPath: worktreePath).lastPathComponent
                    let slug = WorktreeSandbox.sanitizeSlug(slugBase).isEmpty
                        ? "imported-\(rawThread.id.prefix(8))"
                        : WorktreeSandbox.sanitizeSlug(slugBase)
                    let portBase = try database.nextAvailablePortBase()
                    let worktree = WorktreeRecord(
                        projectId: tarmacProjectId,
                        slug: slug,
                        branchName: rawThread.branch ?? slug,
                        path: worktreePath,
                        portBase: portBase,
                        createdAt: rawThread.createdAt,
                        settledAt: rawThread.settledAt
                    )
                    try database.upsertWorktree(worktree)
                    worktreeIdByPath[worktreePath] = worktree.id
                    resolvedWorktreeId = worktree.id
                    result.importedWorktrees.append(worktree)
                }
            }

            let model = sessionBinding?.model
                ?? rawThread.modelHint
                ?? (provider == .claude ? "claude-sonnet-4-6" : "gpt-5.4")
            let effort = rawThread.effortHint ?? "medium"
            let (status, bucket) = Self.mapStatusAndBucket(
                rawStatus: sessionBinding?.status,
                pendingApprovals: rawThread.pendingApprovalCount,
                settledAt: rawThread.settledAt
            )

            let session = SessionRecord(
                id: rawThread.id,
                projectId: tarmacProjectId,
                worktreeId: resolvedWorktreeId,
                title: rawThread.title,
                provider: provider,
                model: model,
                effortLevel: effort,
                nativeSessionId: sessionBinding?.nativeSessionId ?? rawThread.nativeSessionIdHint,
                status: status,
                attentionBucket: bucket,
                usesApiCreditOverflow: false,
                createdAt: rawThread.createdAt,
                updatedAt: rawThread.updatedAt
            )
            try database.upsertSession(session)
            result.importedSessions.append(session)
        }

        result.elapsedMilliseconds = Date().timeIntervalSince(startTime) * 1000.0
        return result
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
        let nativeSessionIdHint: String?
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

    private func readSnapshot(from db: Database, maxThreadsPerProject: Int) throws -> SourceSnapshot {
        var snapshot = SourceSnapshot()
        let tables = Set(
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        )

        // 1. Projects
        if let projectTable = ["projection_projects", "projects"].first(where: { tables.contains($0) }) {
            let cols = try tableColumns(projectTable, in: db)
            snapshot.projects = try readProjects(from: db, table: projectTable, columns: cols)
        } else {
            snapshot.warnings.append("No projects table found in T3 database.")
        }

        // 2. Session bindings (merge legacy projection_thread_sessions, v2 provider sessions, and runtime table)
        if tables.contains("projection_thread_sessions") {
            let cols = try tableColumns("projection_thread_sessions", in: db)
            try mergeSessionBindings(
                from: db,
                table: "projection_thread_sessions",
                columns: cols,
                into: &snapshot.sessionBindings
            )
        }
        if tables.contains("orchestration_v2_projection_provider_sessions") {
            let cols = try tableColumns("orchestration_v2_projection_provider_sessions", in: db)
            try mergeSessionBindings(
                from: db,
                table: "orchestration_v2_projection_provider_sessions",
                columns: cols,
                into: &snapshot.sessionBindings
            )
        }
        if tables.contains("provider_session_runtime") {
            let cols = try tableColumns("provider_session_runtime", in: db)
            try mergeRuntimeBindings(
                from: db,
                table: "provider_session_runtime",
                columns: cols,
                into: &snapshot.sessionBindings
            )
        }

        // 3. Threads (projection_threads preferred, plus orchestration_v2_projection_threads fallback)
        var seenThreadIds = Set<String>()
        for candidate in ["projection_threads", "orchestration_v2_projection_threads", "threads"] {
            guard tables.contains(candidate) else { continue }
            let cols = try tableColumns(candidate, in: db)
            let rows = try readThreads(from: db, table: candidate, columns: cols)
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

    private func tableColumns(_ table: String, in db: Database) throws -> Set<String> {
        let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))")
        return Set(rows.compactMap { $0["name"] as String? })
    }

    private func readProjects(
        from db: Database,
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

        let rows = try Row.fetchAll(db, sql: sql)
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

    private func readThreads(
        from db: Database,
        table: String,
        columns: Set<String>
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
        let deletedCol = firstColumn(["deleted_at", "deletedAt"], in: columns)

        var selectCols = [idCol, projectIdCol]
        for col in [
            titleCol, branchCol, worktreeCol, providerCol, modelSelectionCol,
            activeProviderThreadCol, pendingApprovalCol, settledCol, createdCol,
            updatedCol, deletedCol
        ].compactMap({ $0 }) {
            if !selectCols.contains(col) { selectCols.append(col) }
        }

        var sql = "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)"
        if let deletedCol {
            sql += " WHERE \(deletedCol) IS NULL"
        }

        let rows = try Row.fetchAll(db, sql: sql)
        return rows.compactMap { row in
            guard let id: String = row[idCol],
                  let projectId: String = row[projectIdCol]
            else {
                return nil
            }
            let title = titleCol.flatMap { row[$0] as String? } ?? "Imported Thread"
            let branch = branchCol.flatMap { row[$0] as String? }
            let worktreePath = worktreeCol.flatMap { row[$0] as String? }
            let modelSelection = Self.parseModelSelection(
                fromJson: modelSelectionCol.flatMap { row[$0] as String? }
            )
            let providerHint = providerCol.flatMap { row[$0] as String? } ?? modelSelection.provider
            let nativeIdHint = activeProviderThreadCol.flatMap { row[$0] as String? }
            let pendingApprovals = pendingApprovalCol.flatMap { row[$0] as Int? } ?? 0
            let settledAt = Self.parseDate(settledCol.flatMap { row[$0] })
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
                nativeSessionIdHint: nativeIdHint,
                pendingApprovalCount: pendingApprovals,
                settledAt: settledAt,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
        }
    }

    private func mergeSessionBindings(
        from db: Database,
        table: String,
        columns: Set<String>,
        into bindings: inout [String: RawSessionBinding]
    ) throws {
        guard let threadIdCol = firstColumn(["thread_id", "threadId"], in: columns) else { return }
        let providerCol = firstColumn(["provider_name", "provider"], in: columns)
        let sessionIdCol = firstColumn(["provider_session_id", "provider_thread_id"], in: columns)
        let threadSessionIdCol = firstColumn(["provider_thread_id"], in: columns)
        let modelCol = firstColumn(["model"], in: columns)
        let statusCol = firstColumn(["status"], in: columns)

        var selectCols = [threadIdCol]
        for col in [providerCol, sessionIdCol, threadSessionIdCol, modelCol, statusCol].compactMap({ $0 }) {
            if !selectCols.contains(col) { selectCols.append(col) }
        }

        let rows = try Row.fetchAll(db, sql: "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)")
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
        from db: Database,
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

        let rows = try Row.fetchAll(db, sql: "SELECT \(selectCols.joined(separator: ", ")) FROM \(table)")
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

    private static func parseModelSelection(
        fromJson json: String?
    ) -> (provider: String?, model: String?, effort: String?) {
        guard let json,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return (nil, nil, nil)
        }
        let provider = (dict["provider"] as? String) ?? (dict["providerName"] as? String)
        let model = dict["model"] as? String
        let options = dict["options"] as? [String: Any]
        let effort = (options?["reasoningEffort"] as? String)
            ?? (options?["effort"] as? String)
            ?? (dict["effort"] as? String)
        return (provider, model, effort)
    }

    private static func extractSessionId(fromCursorJson json: String?) -> String? {
        guard let json,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return (dict["sessionId"] as? String)
            ?? (dict["threadId"] as? String)
            ?? (dict["conversationId"] as? String)
    }

    private static func parseDate(_ value: DatabaseValue?) -> Date? {
        guard let value, !value.isNull else { return nil }
        if let str = String.fromDatabaseValue(value) {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: str) { return date }
            iso.formatOptions = [.withInternetDateTime]
            if let date = iso.date(from: str) { return date }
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
