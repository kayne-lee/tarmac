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
    }

    @Test("Allocates deterministic non-colliding PORT_BASE blocks per active worktree")
    func allocatesUniquePortBases() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let project = ProjectRecord(name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)

        let p1 = try db.nextAvailablePortBase()
        #expect(p1 == 10_000)

        let wt1 = WorktreeRecord(
            projectId: project.id,
            slug: "feat-a",
            branchName: "feat/a",
            path: "/tmp/wt/a",
            portBase: p1
        )
        try db.upsertWorktree(wt1)

        let p2 = try db.nextAvailablePortBase()
        #expect(p2 == 10_010)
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
