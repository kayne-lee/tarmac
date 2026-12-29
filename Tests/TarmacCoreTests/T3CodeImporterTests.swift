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
        #expect(result.importedScriptsByProjectId["proj-1"]?.count == 2)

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
        #expect(result.importedSessions.first?.nativeSessionId == "sess-123")
    }
}
