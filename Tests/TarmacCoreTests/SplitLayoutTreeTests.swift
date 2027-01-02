import Foundation
import Testing
@testable import TarmacCore

@Suite("SplitLayoutTree")
struct SplitLayoutTreeTests {
    @Test("Enforces hard >=450pt minimum pane width guardrail and auto-unified diff fallback below 600pt")
    func enforcesMinWidthAndUnifiedDiffGuardrails() throws {
        let initial = PaneLeaf(sessionId: "s1")
        let root = SplitNode.leaf(initial)

        // On a 14-inch MacBook canvas (~1270pt after sidebar), 2 horizontal panes (635pt each) succeed
        let twoPanes = try SplitLayoutEngine.split(
            root: root,
            targetPaneId: initial.id,
            axis: .horizontal,
            newSessionId: "s2",
            containerWidth: 1270
        )
        #expect(twoPanes.root.allLeaves.count == 2)
        #expect(SplitLayoutGuardrails.minimumRequiredWidth(for: twoPanes.root) == 901)

        // A 3rd horizontal column requires 1352pt (> 1270pt) and must be refused
        #expect(throws: SplitLayoutError.belowMinimumWidth(required: 1352, available: 1270)) {
            try SplitLayoutEngine.split(
                root: twoPanes.root,
                targetPaneId: twoPanes.newPaneId,
                axis: .horizontal,
                newSessionId: "s3",
                containerWidth: 1270
            )
        }

        // On a wide external monitor (1512pt), a 3rd horizontal pane succeeds
        let threePanes = try SplitLayoutEngine.split(
            root: twoPanes.root,
            targetPaneId: twoPanes.newPaneId,
            axis: .horizontal,
            newSessionId: "s3",
            containerWidth: 1512
        )
        #expect(threePanes.root.allLeaves.count == 3)

        // Vertical splits do not consume horizontal width
        let verticalSplit = try SplitLayoutEngine.split(
            root: twoPanes.root,
            targetPaneId: twoPanes.newPaneId,
            axis: .vertical,
            newSessionId: "s4",
            containerWidth: 1270
        )
        #expect(verticalSplit.root.allLeaves.count == 3)

        // Auto-unified diff fallback below 600pt
        #expect(SplitLayoutGuardrails.diffLayoutStyle(forPaneWidth: 599) == .unified)
        #expect(SplitLayoutGuardrails.diffLayoutStyle(forPaneWidth: 600) == .sideBySide)
    }

    @Test("Supports pane close, Cmd+Shift+Enter zoom toggle, and Cmd+Shift+T --resume handoff commands")
    func supportsCloseZoomAndResumeCommands() throws {
        let initial = PaneLeaf(sessionId: "s1")
        let splitRes = try SplitLayoutEngine.split(
            root: .leaf(initial),
            targetPaneId: initial.id,
            axis: .horizontal,
            newSessionId: "s2",
            containerWidth: 1200
        )

        // Toggle zoom on and off
        let zoomed = SplitLayoutEngine.toggleZoom(currentZoomedPaneId: nil, targetPaneId: splitRes.newPaneId)
        #expect(zoomed == splitRes.newPaneId)
        let unzoomed = SplitLayoutEngine.toggleZoom(currentZoomedPaneId: zoomed, targetPaneId: splitRes.newPaneId)
        #expect(unzoomed == nil)

        // Closing second pane collapses back to initial leaf
        let collapsed = try #require(SplitLayoutEngine.close(root: splitRes.root, paneId: splitRes.newPaneId))
        #expect(collapsed == .leaf(initial))

        var request = LaunchSessionRequest(
            sessionId: "s", projectId: "p", workingDirectory: "/tmp", provider: .claude,
            model: "claude-opus-4-6", effortLevel: "high"
        )
        #expect(SplitLayoutEngine.resumeCommand(for: request) == nil)

        // Run the command with stand-in CLIs: quoting has to survive two shells.
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bin) }
        for tool in ["claude", "codex"] {
            let file = bin.appendingPathComponent(tool)
            try "#!/bin/sh\necho \(tool) \"$@\" key=$ANTHROPIC_API_KEY".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        // Login shells reorder PATH, so put the stand-ins first from the profile.
        try "PATH='\(bin.path)':$PATH".write(to: bin.appendingPathComponent(".profile"), atomically: true, encoding: .utf8)
        func output(_ request: LaunchSessionRequest) throws -> String {
            let command = try #require(SplitLayoutEngine.resumeCommand(for: request, shell: "/bin/sh"))
            return try ProcessGroupReaper.runCommand(
                executable: "/bin/sh", arguments: ["-c", command], workingDirectory: "/tmp",
                environment: ["PATH": "/usr/bin:/bin", "HOME": bin.path, "ANTHROPIC_API_KEY": "secret"]
            ).stdout
        }
        request.nativeSessionId = "sess'; echo x"
        #expect(try output(request).contains(
            "claude --resume sess'; echo x --permission-mode default --effort high --model claude-opus-4-6 key=\n"
        ))
        request.provider = .codex
        request.model = ""
        #expect(try output(request).contains(
            "codex resume sess'; echo x -c sandbox_mode=read-only -c approval_policy=untrusted -c approvals_reviewer=user -c model_reasoning_effort=high"
        ))

        var settings = ProviderSettings()
        settings.homePath = "/tmp/my home"
        settings.launchArguments = "--flag 'two words'"
        let custom = try #require(SplitLayoutEngine.resumeCommand(for: request, settings: settings, shell: "/bin/sh"))
        #expect(custom.contains("CODEX_HOME=/tmp/my home") && custom.contains("two words"))
    }

    @Test("Finds the neighbouring pane in every direction")
    func findsNeighbors() {
        // A tall pane on the left; on the right a short pane above a tall one.
        let left = PaneLeaf(), top = PaneLeaf(), bottom = PaneLeaf()
        let root = SplitNode.split(
            id: UUID(), axis: .horizontal, ratio: 0.5, first: .leaf(left),
            second: .split(id: UUID(), axis: .vertical, ratio: 0.3, first: .leaf(top), second: .leaf(bottom))
        )
        func neighbor(_ pane: PaneLeaf, _ direction: PaneDirection) -> UUID? {
            SplitLayoutEngine.neighbor(of: pane.id, towards: direction, in: root)
        }
        #expect(neighbor(left, .right) == bottom.id)
        #expect(neighbor(top, .left) == left.id)
        #expect(neighbor(top, .down) == bottom.id)
        #expect(neighbor(bottom, .up) == top.id)
        #expect(neighbor(left, .left) == nil)
        #expect(neighbor(left, .down) == nil)
        #expect(neighbor(bottom, .right) == nil)
    }
}
