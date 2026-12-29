import AppKit
import Observation
import SwiftUI
import TarmacCore

/// Per-window layout state so multiple `Cmd+N` windows can display independent split trees
/// while sharing a single reactive `TarmacWorkspaceStore`.
@MainActor
@Observable
final class WindowSplitState {
    var rootNode: SplitNode
    var focusedPaneId: UUID
    var zoomedPaneId: UUID?
    var containerWidth: Double = 1000.0
    var localToast: String?
    let registry = PaneViewControllerRegistry()

    init(initialSessionId: String? = nil) {
        let initialPane = PaneLeaf(sessionId: initialSessionId, mode: .chat)
        self.rootNode = .leaf(initialPane)
        self.focusedPaneId = initialPane.id
    }

    func assignSessionToFocusedPane(_ sessionId: String?) {
        rootNode = SplitLayoutEngine.updatingLeaf(in: rootNode, paneId: focusedPaneId) { pane in
            var copy = pane
            copy.sessionId = sessionId
            return copy
        }
    }

    func splitFocused(axis: SplitAxis, sessionId: String? = nil) {
        do {
            let result = try SplitLayoutEngine.split(
                root: rootNode,
                targetPaneId: focusedPaneId,
                axis: axis,
                newSessionId: sessionId,
                containerWidth: containerWidth
            )
            rootNode = result.root
            focusedPaneId = result.newPaneId
            zoomedPaneId = nil
            localToast = nil
        } catch {
            localToast = error.localizedDescription
        }
    }

    func closePane(_ paneId: UUID) {
        guard rootNode.allLeaves.count > 1 else { return }
        if let updated = SplitLayoutEngine.close(root: rootNode, paneId: paneId) {
            rootNode = updated
            if focusedPaneId == paneId {
                focusedPaneId = updated.allLeaves.first?.id ?? focusedPaneId
            }
            if zoomedPaneId == paneId {
                zoomedPaneId = nil
            }
        }
    }

    func toggleZoomFocusedPane() {
        zoomedPaneId = SplitLayoutEngine.toggleZoom(
            currentZoomedPaneId: zoomedPaneId,
            targetPaneId: focusedPaneId
        )
    }

    func toggleTerminalMode(for paneId: UUID? = nil, mode: PaneDisplayMode) {
        let targetId = paneId ?? focusedPaneId
        rootNode = SplitLayoutEngine.updatingLeaf(in: rootNode, paneId: targetId) { pane in
            var copy = pane
            copy.mode = (copy.mode == mode) ? .chat : mode
            return copy
        }
    }
}

@MainActor
final class TarmacWindowController: NSWindowController {
    let splitState: WindowSplitState
    let store: TarmacWorkspaceStore

    init(store: TarmacWorkspaceStore, initialSessionId: String? = nil) {
        self.store = store
        self.splitState = WindowSplitState(initialSessionId: initialSessionId)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Tarmac"
        window.titlebarAppearsTransparent = true
        window.contentView = NSHostingView(
            rootView: TarmacShellView(store: store, splitState: splitState)
        )
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
