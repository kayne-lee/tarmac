import Foundation
import Testing
@testable import TarmacCore

@Suite("AttentionInbox")
struct AttentionInboxTests {
    @Test("Groups sessions into four deterministic buckets and cycles Cmd+Shift+U over Needs You then Ready to Review")
    func bucketsAndCmdShiftUNavigation() throws {
        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-inbox-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: dbPath) }

        let db = try TarmacDatabase(path: dbPath)
        let project = ProjectRecord(id: "p1", name: "Tarmac", rootPath: "/tmp/tarmac")
        try db.upsertProject(project)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let sNeeds1 = SessionRecord(
            id: "s-needs-1", projectId: project.id, title: "Needs Approval 1",
            provider: .claude, model: "claude-opus-4-6",
            status: .waitingApproval, attentionBucket: .needsYou, updatedAt: t0.addingTimeInterval(30)
        )
        let sReview = SessionRecord(
            id: "s-review-1", projectId: project.id, title: "Ready Diff",
            provider: .codex, model: "gpt-5.4",
            status: .completed, attentionBucket: .readyToReview, updatedAt: t0.addingTimeInterval(20)
        )
        let sWorking = SessionRecord(
            id: "s-working-1", projectId: project.id, title: "Running Tests",
            provider: .claude, model: "claude-sonnet-4-6",
            status: .running, attentionBucket: .working, updatedAt: t0.addingTimeInterval(10)
        )
        let sDone = SessionRecord(
            id: "s-done-1", projectId: project.id, title: "Merged PR",
            provider: .codex, model: "gpt-5.4",
            status: .settled, attentionBucket: .done, updatedAt: t0
        )

        for s in [sDone, sWorking, sReview, sNeeds1] {
            try db.upsertSession(s)
        }

        let approval = PendingApprovalRecord(
            id: "appr-1",
            sessionId: sNeeds1.id,
            requestId: "req-1",
            toolName: "Bash",
            summary: "Bash: swift test",
            rawPayloadJson: #"{"command":"swift test"}"#
        )
        try db.upsertApproval(approval)

        try db.appendMessage(
            MessageRecord(
                sessionId: sWorking.id,
                role: "assistant",
                content: "Done",
                inputTokens: 1_000,
                cacheReadTokens: 89_000,
                cacheWriteTokens: 10_000,
                outputTokens: 200
            )
        )

        let snapshot = try db.fetchAttentionInboxSnapshot()
        #expect(snapshot.needsYou.map(\.id) == ["s-needs-1"])
        #expect(snapshot.readyToReview.map(\.id) == ["s-review-1"])
        #expect(snapshot.working.map(\.id) == ["s-working-1"])
        #expect(snapshot.done.map(\.id) == ["s-done-1"])
        #expect(snapshot.cacheHitRatio == 0.89)

        // Cmd+Shift+U cycles: nil -> s-needs-1 -> s-review-1 -> s-needs-1
        #expect(AttentionInboxNavigator.nextActionableSessionId(from: snapshot, after: nil) == "s-needs-1")
        #expect(AttentionInboxNavigator.nextActionableSessionId(from: snapshot, after: "s-needs-1") == "s-review-1")
        #expect(AttentionInboxNavigator.nextActionableSessionId(from: snapshot, after: "s-review-1") == "s-needs-1")

        // Resolving the pending approval inline transitions s-needs-1 back to Working
        try db.resolveApprovalInStore(approvalId: approval.id, allow: true)
        let afterResolve = try db.fetchAttentionInboxSnapshot()
        #expect(afterResolve.needsYou.isEmpty)
        #expect(afterResolve.working.map(\.id).contains("s-needs-1"))
        #expect(AttentionInboxNavigator.nextActionableSessionId(from: afterResolve, after: nil) == "s-review-1")
    }
}
