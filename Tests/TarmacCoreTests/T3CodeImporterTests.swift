import CryptoKit
import Foundation
import GRDB
import Testing
@testable import TarmacCore

@Suite("T3CodeImporter")
struct T3CodeImporterTests {
    @Test("Imports T3 projects, threads, worktrees, native session IDs, and t3.json without mutating source DB")
    func importsReadOnlyWithoutMutatingFixture() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-t3-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let repoDir = rootDir.appendingPathComponent("sample-repo")
        let worktreeDir = rootDir.appendingPathComponent("sample-worktree")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)

        // Write <repo>/t3.json
        let t3Config = T3ProjectConfig(scripts: [
            .init(name: "dev", command: "npm run dev", runOnWorktreeCreate: false, stopOnSettle: true),
            .init(name: "setup", command: "npm ci", runOnWorktreeCreate: true)
        ])
        let t3JsonData = try JSONEncoder().encode(t3Config)
        try t3JsonData.write(to: repoDir.appendingPathComponent("t3.json"))

        // Build a realistic T3 statev2.sqlite fixture
        let fixtureDbPath = rootDir.appendingPathComponent("statev2.sqlite").path
        let fixtureQueue = try DatabaseQueue(path: fixtureDbPath)
        try fixtureQueue.write { db in
            try db.execute(sql: """
                CREATE TABLE projection_projects (
                    project_id TEXT PRIMARY KEY,
                    title TEXT,
                    workspace_root TEXT,
                    scripts_json TEXT,
                    created_at TEXT,
                    updated_at TEXT,
                    deleted_at TEXT
                );
                CREATE TABLE projection_threads (
                    thread_id TEXT PRIMARY KEY,
                    project_id TEXT,
                    title TEXT,
                    branch TEXT,
                    worktree_path TEXT,
                    model_selection_json TEXT,
                    pending_approval_count INTEGER,
                    settled_at TEXT,
                    created_at TEXT,
                    updated_at TEXT,
                    deleted_at TEXT
                );
                CREATE TABLE projection_thread_sessions (
                    thread_id TEXT PRIMARY KEY,
                    status TEXT,
                    provider_name TEXT,
                    provider_session_id TEXT,
                    provider_thread_id TEXT
                );
                CREATE TABLE provider_session_runtime (
                    thread_id TEXT PRIMARY KEY,
                    provider_name TEXT,
                    status TEXT,
                    resume_cursor_json TEXT
                );
                """)

            try db.execute(
                sql: """
                    INSERT INTO projection_projects
                    (project_id, title, workspace_root, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [
                    "proj-1",
                    "Sample Repo",
                    repoDir.path,
                    "2026-12-28T10:00:00Z",
                    "2026-12-29T10:00:00Z"
                ]
            )

            // Thread 1: Claude with pending approval + worktree
            try db.execute(
                sql: """
                    INSERT INTO projection_threads
                    (thread_id, project_id, title, branch, worktree_path, model_selection_json, pending_approval_count, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    "thr-claude",
                    "proj-1",
                    "Fix auth race",
                    "fix/auth-race",
                    worktreeDir.path,
                    #"{"provider":"claudeAgent","model":"claude-opus-4-6","options":{"effort":"high"}}"#,
                    1,
                    "2026-12-29T09:00:00Z",
                    "2026-12-29T10:05:00Z"
                ]
            )
            try db.execute(
                sql: """
                    INSERT INTO projection_thread_sessions
                    (thread_id, status, provider_name, provider_session_id)
                    VALUES (?, ?, ?, ?)
                    """,
                arguments: ["thr-claude", "running", "claudeAgent", "claude-sess-xyz"]
            )

            // Thread 2: Codex session with resume cursor in provider_session_runtime
            try db.execute(
                sql: """
                    INSERT INTO projection_threads
                    (thread_id, project_id, title, branch, worktree_path, model_selection_json, pending_approval_count, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    "thr-codex",
                    "proj-1",
                    "Audit SQL migrations",
                    "main",
                    repoDir.path,
                    #"{"provider":"codex","model":"gpt-5.4"}"#,
                    0,
                    "2026-12-29T08:00:00Z",
                    "2026-12-29T09:30:00Z"
                ]
            )
            try db.execute(
                sql: """
                    INSERT INTO provider_session_runtime
                    (thread_id, provider_name, status, resume_cursor_json)
                    VALUES (?, ?, ?, ?)
                    """,
                arguments: ["thr-codex", "codex", "completed", #"{"threadId":"codex-thr-999"}"#]
            )

            // Thread 3: Soft-deleted thread should be skipped
            try db.execute(
                sql: """
                    INSERT INTO projection_threads
                    (thread_id, project_id, title, created_at, updated_at, deleted_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    "thr-deleted",
                    "proj-1",
                    "Deleted thread",
                    "2026-12-28T08:00:00Z",
                    "2026-12-28T09:00:00Z",
                    "2026-12-28T10:00:00Z"
                ]
            )
        }

        // Compute SHA-256 of the fixture DB before import
        let beforeHash = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: fixtureDbPath)))

        let tarmacDbPath = rootDir.appendingPathComponent("tarmac.sqlite").path
        let tarmacDb = try TarmacDatabase(path: tarmacDbPath)
        let importer = T3CodeImporter(database: tarmacDb)

        let result = try importer.importFromT3(sourceDatabasePath: fixtureDbPath)

        // Verify read-only safety: source DB bytes are 100% untouched
        let afterHash = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: fixtureDbPath)))
        #expect(beforeHash == afterHash)

        #expect(result.importedProjects.count == 1)
        #expect(result.importedWorktrees.count == 1)
        #expect(result.importedSessions.count == 2)

        let claudeSession = try #require(result.importedSessions.first { $0.id == "thr-claude" })
        #expect(claudeSession.provider == .claude)
        #expect(claudeSession.nativeSessionId == "claude-sess-xyz")
        #expect(claudeSession.effortLevel == "high")
        #expect(claudeSession.attentionBucket == .needsYou)
        #expect(claudeSession.worktreeId != nil)

        let codexSession = try #require(result.importedSessions.first { $0.id == "thr-codex" })
        #expect(codexSession.provider == .codex)
        #expect(codexSession.nativeSessionId == "codex-thr-999")
        #expect(codexSession.attentionBucket == .readyToReview)
        #expect(codexSession.worktreeId == nil)
    }

    @Test("Reads the current T3 schema, survives settled worktrees and never overwrites local edits")
    func importsCurrentSchemaIdempotently() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-t3-v2-\(UUID().uuidString)")
        let worktree = rootDir.appendingPathComponent("wt").path
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let sourcePath = rootDir.appendingPathComponent("statev2.sqlite").path
        // A pool keeps the source in WAL mode with a live writer, like a running T3 Code.
        let source = try DatabasePool(path: sourcePath)
        func payload(_ worktree: String, settled: Bool) -> String {
            """
            {"branch":"feat/x","worktreePath":"\(worktree)","settledAt":\(settled ? "\"2026-12-29T10:00:00.000Z\"" : "null"),
             "modelSelection":{"instanceId":"claudeAgent","model":"claude-opus-5-5","options":[{"id":"effort","value":"high"}]}}
            """
        }
        try source.write { db in
            try db.execute(sql: """
                CREATE TABLE projection_projects (project_id TEXT, title TEXT, workspace_root TEXT, scripts_json TEXT);
                CREATE TABLE projection_threads (thread_id TEXT, project_id TEXT, title TEXT);
                CREATE TABLE orchestration_v2_projection_threads (
                    thread_id TEXT, project_id TEXT, title TEXT, default_provider TEXT, active_provider_thread_id TEXT,
                    created_at TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT);
                CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT, payload_json TEXT);
                CREATE TABLE orchestration_v2_projection_provider_sessions (
                    provider_session_id TEXT, thread_id TEXT, provider TEXT, status TEXT, model TEXT);
                """)
            try db.execute(
                sql: "INSERT INTO projection_projects VALUES ('p1', 'Demo', ?, ?)",
                arguments: ["/tmp/demo-\(UUID())", #"[{"name":"setup","command":"npm ci","runOnWorktreeCreate":true}]"#]
            )
            for (id, path, settled) in [("old", "/nonexistent/wt", true), ("live", worktree, false), ("shared", worktree, true)] {
                try db.execute(
                    sql: """
                        INSERT INTO orchestration_v2_projection_threads VALUES
                        (?, 'p1', ?, 'claudeAgent', ?, '2026-12-29T08:00:00.000Z', '2026-12-29T09:00:00.000Z', NULL, NULL, ?)
                        """,
                    arguments: [id, id, "provider-thread:\(id)", payload(path, settled: settled)]
                )
                try db.execute(
                    sql: "INSERT INTO orchestration_v2_projection_provider_threads VALUES (?, ?)",
                    arguments: ["provider-thread:\(id)", #"{"nativeThreadRef":{"nativeId":"native-\#(id)"}}"#]
                )
                try db.execute(
                    sql: "INSERT INTO orchestration_v2_projection_provider_sessions VALUES (?, ?, 'claudeAgent', 'ready', NULL)",
                    arguments: ["provider-session:\(id)", id]
                )
            }
        }

        let db = try TarmacDatabase(path: rootDir.appendingPathComponent("tarmac.sqlite").path)
        let importer = T3CodeImporter(database: db)
        let first = try importer.importFromT3(sourceDatabasePath: sourcePath)
        #expect(first.importedSessions.count == 3)
        #expect(first.importedWorktrees.count == 2)
        #expect(try db.fetchActiveWorktrees().map(\.path) == [worktree])
        #expect(try db.fetchProjects().first?.scripts?.first?.command == "npm ci")

        var live = try #require(first.importedSessions.first { $0.id == "live" })
        #expect(live.nativeSessionId == "native-live")
        #expect(live.model == "claude-opus-5-5")
        #expect(live.effortLevel == "high")
        #expect(live.attentionBucket == .readyToReview)
        #expect(first.importedSessions.first { $0.id == "old" }?.status == .settled)

        live.title = "Renamed in Tarmac"
        try db.upsertSession(live)
        let second = try importer.importFromT3(sourceDatabasePath: sourcePath)
        #expect(second.importedSessions.isEmpty && second.importedWorktrees.isEmpty && second.importedProjects.isEmpty)
        #expect(try db.fetchAttentionInboxSessions().contains { $0.title == "Renamed in Tarmac" })

        // Settled in Tarmac, then T3 moves the project, switches provider and reuses the path.
        var settled = try #require(try db.fetchActiveWorktrees().first)
        settled.settledAt = Date()
        try db.upsertWorktree(settled)
        try source.write { db in
            try db.execute(sql: "UPDATE projection_projects SET workspace_root = '/tmp/moved'")
            try db.execute(
                sql: """
                    INSERT INTO orchestration_v2_projection_threads VALUES
                    ('new', 'p1', 'new', 'codex', NULL, '2026-12-29T08:00:00Z', '2026-12-29T09:00:00Z', NULL, NULL, ?)
                    """,
                arguments: [payload(worktree, settled: false)]
            )
            try db.execute(sql: """
                INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('x', 'new', 'claudeAgent', 'stopped', 'old')
                """)
        }
        let third = try importer.importFromT3(sourceDatabasePath: sourcePath)
        let added = try #require(third.importedSessions.first)
        #expect(added.provider == .codex)
        #expect(try db.fetchActiveWorktrees().map(\.id) == [added.worktreeId])
    }

    @Test("Handles minimal or drifted T3 schemas gracefully via dynamic PRAGMA table_info")
    func handlesSchemaDriftGracefully() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-t3-drift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let fixtureDbPath = rootDir.appendingPathComponent("minimal.sqlite").path
        let fixtureQueue = try DatabaseQueue(path: fixtureDbPath)
        try fixtureQueue.write { db in
            // Minimal schema missing optional columns like scripts_json, pending_approval_count, worktree_path
            try db.execute(sql: """
                CREATE TABLE projection_projects (
                    project_id TEXT PRIMARY KEY,
                    workspace_root TEXT NOT NULL
                );
                CREATE TABLE orchestration_v2_projection_threads (
                    thread_id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    title TEXT,
                    default_provider TEXT,
                    active_provider_thread_id TEXT
                );
                """)
            try db.execute(
                sql: "INSERT INTO projection_projects (project_id, workspace_root) VALUES ('p1', '/tmp/minimal-repo')"
            )
            try db.execute(
                sql: """
                    INSERT INTO orchestration_v2_projection_threads
                    (thread_id, project_id, title, default_provider, active_provider_thread_id)
                    VALUES ('t1', 'p1', 'Drifted schema thread', 'claude', 'sess-123')
                    """
            )
        }

        let tarmacDb = try TarmacDatabase(path: rootDir.appendingPathComponent("tarmac.sqlite").path)
        let importer = T3CodeImporter(database: tarmacDb)
        let result = try importer.importFromT3(sourceDatabasePath: fixtureDbPath)

        #expect(result.importedProjects.count == 1)
        #expect(result.importedProjects.first?.name == "minimal-repo")
        #expect(result.importedSessions.count == 1)
        // T3's internal provider-thread id is not something a CLI can resume.
        #expect(result.importedSessions.first?.nativeSessionId == nil)
    }
}
