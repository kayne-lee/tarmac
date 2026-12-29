import Foundation
import GRDB
import Testing
@testable import TarmacCore

@Suite("TarmacDatabase")
struct TarmacDatabaseTests {
    private func makeTempDB() throws -> (TarmacDatabase, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-tests-\(UUID().uuidString)", isDirectory: true)
        let dbURL = dir.appendingPathComponent("tarmac.sqlite")
        let db = try TarmacDatabase(path: dbURL.path)
        return (db, dir)
    }

    @Test("Initializes SQLite in WAL mode and runs v1 migrations")
    func initializesWalMode() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let journalMode = try db.pool.read { conn in
            try String.fetchOne(conn, sql: "PRAGMA journal_mode")
        }
        #expect(journalMode?.lowercased() == "wal")

        let tables = try db.pool.read { try String.fetchSet($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        #expect(tables.isSuperset(of: [
            "projects", "worktrees", "sessions", "messages", "pending_approvals", "quota_snapshots"
        ]))
        #expect(throws: DatabaseError.self) {
            try db.upsertSession(SessionRecord(projectId: "missing", title: "x", provider: .claude, model: "m"))
        }
    }

    @Test("Allocates deterministic non-colliding PORT_BASE blocks per active worktree")
    func allocatesUniquePortBases() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let project = ProjectRecord(name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)

        func add(_ slug: String) throws -> WorktreeRecord {
            try db.insertWorktree { port in
                WorktreeRecord(projectId: project.id, slug: slug, branchName: slug, path: "/tmp/wt/\(slug)", portBase: port)
            }
        }
        var first = try add("a")
        #expect(first.portBase == 10_000)
        #expect(try add("b").portBase == 10_010)

        // A settled worktree gives back both its port block and its path.
        first.settledAt = Date()
        try db.upsertWorktree(first)
        #expect(try add("a").portBase == 10_000)
        #expect(throws: DatabaseError.self) { try add("a") }
    }

    @Test("Concurrent worktree inserts never share a port block")
    func allocatesPortsConcurrently() async throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = ProjectRecord(name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)

        let ports = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<20 {
                group.addTask {
                    try db.insertWorktree { port in
                        WorktreeRecord(projectId: project.id, slug: "\(i)", branchName: "\(i)", path: "/tmp/\(i)", portBase: port)
                    }.portBase
                }
            }
            return try await group.reduce(into: Set<Int>()) { $0.insert($1) }
        }
        #expect(ports.count == 20)
    }

    @Test("Sorts Attention Inbox by bucket priority then recency")
    func sortsAttentionInbox() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let project = ProjectRecord(name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)

        let now = Date()
        let doneSession = SessionRecord(
            projectId: project.id,
            title: "Done task",
            provider: .claude,
            model: "sonnet",
            status: .completed,
            attentionBucket: .done,
            updatedAt: now.addingTimeInterval(100)
        )
        let workingSession = SessionRecord(
            projectId: project.id,
            title: "Working task",
            provider: .codex,
            model: "gpt-6.3-astra",
            status: .running,
            attentionBucket: .working,
            updatedAt: now
        )
        let needsYouSession = SessionRecord(
            projectId: project.id,
            title: "Blocked task",
            provider: .claude,
            model: "opus",
            status: .waitingApproval,
            attentionBucket: .needsYou,
            updatedAt: now.addingTimeInterval(-50)
        )

        try db.upsertSession(doneSession)
        try db.upsertSession(workingSession)
        try db.upsertSession(needsYouSession)

        let sorted = try db.fetchAttentionInboxSessions()
        #expect(sorted.map(\.title) == ["Blocked task", "Working task", "Done task"])
    }

    @Test("Persists messages, pending approvals, and latest quota snapshots")
    func persistsMessagesApprovalsAndQuotas() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let project = ProjectRecord(name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)

        let session = SessionRecord(
            projectId: project.id,
            title: "Auth refactor",
            provider: .claude,
            model: "sonnet"
        )
        try db.upsertSession(session)

        try db.appendMessage(MessageRecord(
            sessionId: session.id,
            role: "assistant",
            content: "Implemented token check",
            inputTokens: 1200,
            cacheReadTokens: 40_000,
            cacheWriteTokens: 0,
            outputTokens: 320,
            costUsd: 0.014
        ))

        let approval = PendingApprovalRecord(
            sessionId: session.id,
            requestId: "req-1",
            toolName: "Bash",
            summary: "swift test",
            rawPayloadJson: "{\"command\":\"swift test\"}"
        )
        try db.upsertApproval(approval)

        try db.recordQuotaSnapshot(QuotaSnapshotRecord(
            provider: .claude,
            fiveHourUtilization: 0.42,
            sevenDayUtilization: 0.18,
            resetsAt: Date().addingTimeInterval(3600)
        ))

        #expect(try db.fetchMessages(sessionId: session.id).count == 1)
        #expect(try db.fetchPendingApprovals().count == 1)
        let latest = try db.latestQuotaSnapshot(provider: .claude)
        #expect(latest?.fiveHourUtilization == 0.42)
    }
}
