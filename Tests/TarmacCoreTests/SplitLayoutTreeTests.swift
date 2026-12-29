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
        #expect(SplitLayoutGuardrails.minimumRequiredWidth(for: twoPanes.root) == 900)

        // A 3rd horizontal column requires 1350pt (> 1270pt) and must be refused
        #expect(throws: SplitLayoutError.belowMinimumWidth(required: 1350, available: 1270)) {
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

        // --resume handoff commands for Claude and Codex
        let claudeSession = SessionRecord(
            projectId: "p1", title: "Claude", provider: .claude, model: "claude-opus-4-6",
            nativeSessionId: "sess-abc"
        )
        #expect(SplitLayoutEngine.resumeCommand(for: claudeSession) == "claude --resume 'sess-abc'")

        let codexSession = SessionRecord(
            projectId: "p1", title: "Codex", provider: .codex, model: "gpt-5.4",
            nativeSessionId: "thr-999"
        )
        #expect(SplitLayoutEngine.resumeCommand(for: codexSession) == "codex resume 'thr-999'")
    }
}
