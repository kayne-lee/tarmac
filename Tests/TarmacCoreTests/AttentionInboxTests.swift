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
        try db.closeApprovals(sessionId: sNeeds1.id, requestId: "req-1", as: .allowed)
        try db.syncApprovalState(sessionId: sNeeds1.id)
        let afterResolve = try db.fetchAttentionInboxSnapshot()
        #expect(afterResolve.needsYou.isEmpty)
        #expect(afterResolve.working.map(\.id).contains("s-needs-1"))
        #expect(AttentionInboxNavigator.nextActionableSessionId(from: afterResolve, after: nil) == "s-review-1")
    }

    @Test("Projects quota at the current pace and drops windows that already reset")
    func quotaPace() {
        let now = Date()
        var quota = QuotaSnapshotRecord(
            provider: .claude, fiveHourUtilization: 0.4, resetsAt: now.addingTimeInterval(2.5 * 3600), capturedAt: now
        )
        #expect(quota.fiveHourWindow(at: now)?.projectedUtilization(at: now) == 0.8)
        #expect(quota.fiveHourWindow(at: now.addingTimeInterval(3 * 3600)) == nil)
        #expect(quota.sevenDayWindow(at: now) == nil)
        quota.resetsAt = now.addingTimeInterval(QuotaWindow.fiveHours)
        #expect(quota.fiveHourWindow(at: now)?.projectedUtilization(at: now) == nil)
    }

    @Test("Create, prompt, approve and settle move the session through the buckets", .timeLimit(.minutes(1)))
    func runsSessionEndToEnd() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-flow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [
            ["init", "-q", "-b", "main"],
            ["-c", "commit.gpgsign=false", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init"]
        ] {
            _ = try ProcessGroupReaper.runCommand(executable: "/usr/bin/git", arguments: args, workingDirectory: repo)
        }
        // Asks for approval, writes a file with its port once allowed, then ends the turn.
        let cli = dir.appendingPathComponent("claude").path
        try #"""
        #!/bin/sh
        echo '{"type":"system","session_id":"native-1"}'
        while read -r prompt; do
          echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}'
          read -r reply
          echo "$PORT_BASE" > out.txt
          echo '{"type":"result","result":"done","usage":{"output_tokens":1}}'
        done
        """#.write(toFile: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli)

        let db = try TarmacDatabase(path: dir.appendingPathComponent("t.sqlite").path)
        let supervisor = LocalSessionSupervisor(
            database: db, claudeDriver: ClaudeStreamDriver(database: db, claudeExecutable: cli)
        )
        let workflow = SessionWorkflow(
            database: db,
            supervisor: supervisor,
            sandbox: WorktreeSandbox(database: db, worktreesBaseDirectory: dir.appendingPathComponent("wt").path)
        )
        let project = try workflow.openProject(at: repo)
        #expect(try workflow.openProject(at: repo).id == project.id)
        let id = try await workflow.createSession(
            in: project, title: "Fix it", provider: .claude, model: "", effortLevel: "medium", usesWorktree: true
        ).id
        func bucket() throws -> AttentionBucket? { try db.fetchSession(id: id)?.attentionBucket }

        try await supervisor.sendPrompt(sessionId: id, prompt: "go")
        for await event in supervisor.events() { if case .approvalRequested = event { break } }
        #expect(try bucket() == .needsYou)
        try await supervisor.resolveApproval(sessionId: id, requestId: "r1", allow: true)
        for await event in supervisor.events() { if case .turnCompleted = event { break } }
        #expect(try bucket() == .readyToReview)
        #expect(try db.fetchMessages(sessionId: id).map(\.role) == ["user", "assistant"])

        let path = try db.launchRequest(sessionId: id).workingDirectory
        #expect(try String(contentsOfFile: path + "/out.txt", encoding: .utf8) == "10000\n")

        // Unsaved work stops the settle before the agent is ended.
        await #expect(throws: WorktreeSandboxError.self) { try await workflow.settle(sessionId: id) }
        #expect(await supervisor.isActive(sessionId: id))

        // A failing settle script leaves the session usable; a prompt during a settle never revives the agent.
        try FileManager.default.removeItem(atPath: path + "/out.txt")
        try #"{"scripts":[{"name":"s","command":"sleep 1; exit 1","runOnSettle":true}]}"#
            .write(toFile: repo + "/t3.json", atomically: true, encoding: .utf8)
        let settling = Task { try await workflow.settle(sessionId: id) }
        while try db.fetchSession(id: id)?.status != .settled { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: SessionWorkflowError.self) { try await supervisor.sendPrompt(sessionId: id, prompt: "x") }
        await #expect(throws: (any Error).self) { try await settling.value }
        #expect(try bucket() == .readyToReview)
        #expect(await !supervisor.isActive(sessionId: id))

        // Commits on a detached HEAD would be lost.
        for args in [["checkout", "-q", "--detach"], ["-c", "commit.gpgsign=false", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"]] {
            _ = try ProcessGroupReaper.runCommand(executable: "/usr/bin/git", arguments: args, workingDirectory: path)
        }
        await #expect(throws: WorktreeSandboxError.self) { try await workflow.settle(sessionId: id) }
        try await workflow.settle(sessionId: id, force: true)
        #expect(try bucket() == .done)
        #expect(await !supervisor.isActive(sessionId: id))
        #expect(!FileManager.default.fileExists(atPath: path))
        await #expect(throws: SessionWorkflowError.self) { try await supervisor.sendPrompt(sessionId: id, prompt: "x") }
    }

    @Test("Settling keeps a worktree that T3 Code created")
    func keepsForeignWorktree() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-t3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tree = dir.appendingPathComponent("t3-tree").path
        try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: true)
        let db = try TarmacDatabase(path: dir.appendingPathComponent("t.sqlite").path)
        try db.upsertProject(ProjectRecord(id: "p", name: "P", rootPath: dir.path))
        let worktree = try db.insertWorktree {
            WorktreeRecord(projectId: "p", slug: "w", branchName: "w", path: tree, portBase: $0)
        }
        try db.upsertSession(SessionRecord(id: "s", projectId: "p", worktreeId: worktree.id, title: "S", provider: .claude, model: ""))
        try await SessionWorkflow(database: db, supervisor: LocalSessionSupervisor(database: db)).settle(sessionId: "s")
        #expect(try db.fetchSession(id: "s")?.status == .settled)
        #expect(FileManager.default.fileExists(atPath: tree))
    }

    @Test("A restart clears running state and unanswerable approvals")
    func recoversAfterRestart() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-rec-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try TarmacDatabase(path: path)
        try db.upsertProject(ProjectRecord(id: "p", name: "P", rootPath: "/tmp/p"))
        try db.upsertSession(SessionRecord(
            id: "s", projectId: "p", title: "S", provider: .claude, model: "", status: .waitingApproval, attentionBucket: .needsYou
        ))
        try db.upsertApproval(PendingApprovalRecord(
            sessionId: "s", requestId: "r", toolName: "Bash", summary: "x", rawPayloadJson: "{}"
        ))
        // Quitting interrupted the first settle; the second worktree still has an open session.
        for (slug, statuses) in [("cut", [SessionStatus.settled]), ("shared", [.settled, .idle])] {
            let worktree = try db.insertWorktree {
                WorktreeRecord(projectId: "p", slug: slug, branchName: slug, path: "/owned/\(slug)", portBase: $0)
            }
            for status in statuses {
                try db.upsertSession(SessionRecord(
                    id: "\(slug)-\(status.rawValue)", projectId: "p", worktreeId: worktree.id, title: "S",
                    provider: .claude, model: "", status: status, attentionBucket: .done
                ))
            }
        }
        try SessionWorkflow(
            database: db, supervisor: LocalSessionSupervisor(database: db),
            sandbox: WorktreeSandbox(database: db, worktreesBaseDirectory: "/owned")
        ).recoverAfterRestart()
        #expect(try db.fetchPendingApprovals().isEmpty)
        #expect(try db.fetchSession(id: "s")?.attentionBucket == .readyToReview)
        #expect(try db.fetchSession(id: "cut-settled")?.attentionBucket == .readyToReview)
        #expect(try db.fetchSession(id: "shared-settled")?.status == .settled)
    }

    @Test("Nothing starts once Tarmac is quitting")
    func refusesLaunchAfterDrain() async throws {
        let supervisor = LocalSessionSupervisor()
        await supervisor.drainForRelaunch()
        await #expect(throws: SessionWorkflowError.shuttingDown) {
            try await supervisor.launch(LaunchSessionRequest(
                sessionId: "s", projectId: "p", workingDirectory: "/tmp", provider: .claude, model: ""
            ))
        }
    }

    @Test("Concurrent settles of sessions sharing a worktree remove it exactly once")
    func concurrentSettlesRemoveSharedWorktreeOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-conc-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo")
        let trees = root.appendingPathComponent("trees")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: [String]) throws {
            let res = try ProcessGroupReaper.runCommand(
                executable: "/usr/bin/git", arguments: args, workingDirectory: repo.path
            )
            #expect(res.exitCode == 0)
        }
        try git(["init", "-b", "main"])
        try git(["config", "user.email", "tarmac@example.com"])
        try git(["config", "user.name", "Tarmac"])
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git(["add", "README.md"])
        try git(["commit", "-m", "init"])

        let db = try TarmacDatabase(path: root.appendingPathComponent("t.sqlite").path)
        let project = ProjectRecord(id: "p", name: "Repo", rootPath: repo.path)
        try db.upsertProject(project)
        let sandbox = WorktreeSandbox(database: db, worktreesBaseDirectory: trees.path)
        let workflow = SessionWorkflow(
            database: db, supervisor: LocalSessionSupervisor(database: db), sandbox: sandbox
        )

        let first = try await workflow.createSession(
            in: project, title: "Plan", provider: .claude, model: "", effortLevel: "medium", usesWorktree: true
        )
        let worktreeId = try #require(first.worktreeId)
        let second = SessionRecord(
            id: "exec-2", projectId: project.id, worktreeId: worktreeId,
            title: "Execute", provider: .claude, model: ""
        )
        try db.upsertSession(second)

        async let s1: Void = workflow.settle(sessionId: first.id)
        async let s2: Void = workflow.settle(sessionId: second.id)
        _ = try await (s1, s2)

        #expect(try db.fetchSession(id: first.id)?.status == .settled)
        #expect(try db.fetchSession(id: second.id)?.status == .settled)
        #expect(try db.fetchActiveWorktrees(projectId: project.id).isEmpty)
    }

    @Test("Settling without force succeeds when the worktree directory is already missing on disk")
    func settleMissingDirectorySucceedsWithoutForce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-missing-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo")
        let trees = root.appendingPathComponent("trees")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: [String]) throws {
            let res = try ProcessGroupReaper.runCommand(
                executable: "/usr/bin/git", arguments: args, workingDirectory: repo.path
            )
            #expect(res.exitCode == 0)
        }
        try git(["init", "-b", "main"])
        try git(["config", "user.email", "tarmac@example.com"])
        try git(["config", "user.name", "Tarmac"])
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git(["add", "README.md"])
        try git(["commit", "-m", "init"])

        let db = try TarmacDatabase(path: root.appendingPathComponent("t.sqlite").path)
        let sandbox = WorktreeSandbox(database: db, worktreesBaseDirectory: trees.path)
        let workflow = SessionWorkflow(
            database: db, supervisor: LocalSessionSupervisor(database: db), sandbox: sandbox
        )
        let project = try workflow.openProject(at: repo.path)

        let session = try await workflow.createSession(
            in: project, title: "Gone", provider: .claude, model: "", effortLevel: "medium", usesWorktree: true
        )
        let worktree = try #require(try db.fetchActiveWorktrees().first)
        try FileManager.default.removeItem(atPath: worktree.path)

        try await workflow.settle(sessionId: session.id, force: false)
        #expect(try db.fetchSession(id: session.id)?.status == .settled)
        #expect(try db.fetchActiveWorktrees().isEmpty)
    }
}
