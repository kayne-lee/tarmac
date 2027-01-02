import AppKit
import GhosttyTerminal
import Observation
import SwiftUI
import TarmacCore

/// Per-window layout state so multiple `Cmd+N` windows can display independent split trees
/// while sharing a single reactive `TarmacWorkspaceStore`.
@MainActor
@Observable
final class WindowSplitState {
    let store: TarmacWorkspaceStore
    let registry = PaneViewControllerRegistry()
    private(set) var rootNode: SplitNode
    private(set) var zoomedPaneId: UUID? {
        didSet { if zoomedPaneId != oldValue { focusRequest += 1 } }
    }
    private(set) var terminals: [UUID: [PaneTerminal]] = [:]
    var focusedPaneId: UUID {
        didSet {
            guard focusedPaneId != oldValue else { return }
            registry.releaseKeyboard(oldValue)
            focusRequest += 1
        }
    }
    /// Counts up to give the keyboard to what the focused pane shows, also when the focus went away and came right back.
    private(set) var focusRequest = 0
    var isCreatingSession = false
    var isEditingConsoleCredits = false
    /// The session whose model sheet is open.
    var switchingSessionId: String?
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored var containerWidth: Double = 1000.0

    init(store: TarmacWorkspaceStore, initialSessionId: String? = nil) {
        let initialPane = PaneLeaf(sessionId: initialSessionId)
        self.store = store
        rootNode = .leaf(initialPane)
        focusedPaneId = initialPane.id
    }

    /// The session in the focused pane. Menu shortcuts and the inbox act on it.
    var selectedSessionId: String? {
        rootNode.leaf(withId: focusedPaneId)?.sessionId
    }

    func showsFocus(on paneId: UUID) -> Bool {
        focusedPaneId == paneId && rootNode.allLeaves.count > 1
    }

    /// The request `Cmd+Y` answers. Nil unless its card is on screen.
    var visibleApproval: PendingApprovalRecord? {
        guard let pane = rootNode.leaf(withId: focusedPaneId), pane.mode == .chat, let sessionId = pane.sessionId,
              zoomedPaneId == nil || zoomedPaneId == pane.id
        else { return nil }
        return store.snapshot.pendingApprovalsBySessionId[sessionId]?.first
    }

    /// `Cmd+Option+Arrow`. Leaves zoom, as the pane to go to is hidden by it.
    func focusPane(_ direction: PaneDirection) {
        guard let next = SplitLayoutEngine.neighbor(of: focusedPaneId, towards: direction, in: rootNode) else { return NSSound.beep() }
        zoomedPaneId = nil
        focusedPaneId = next
    }

    /// `Option+Tab`.
    func focusNextPane() {
        let ids = rootNode.allLeaves.map(\.id)
        guard ids.count > 1, let index = ids.firstIndex(of: focusedPaneId) else { return NSSound.beep() }
        zoomedPaneId = nil
        focusedPaneId = ids[(index + 1) % ids.count]
    }

    /// Lists report nil when a row moves between sections; that must not empty the pane.
    func select(_ sessionId: String?) {
        guard let sessionId, sessionId != selectedSessionId else { return }
        updatePane(focusedPaneId) {
            $0.sessionId = sessionId
            $0.mode = .chat
        }
    }

    /// `Cmd+Shift+U` — jumps directly to the next `Needs You` or `Ready to Review` session.
    func jumpToNextAttentionSession() {
        select(AttentionInboxNavigator.nextActionableSessionId(from: store.snapshot, after: selectedSessionId))
    }

    func splitFocused(axis: SplitAxis) {
        do {
            let result = try SplitLayoutEngine.split(
                root: rootNode,
                targetPaneId: focusedPaneId,
                axis: axis,
                newSessionId: selectedSessionId,
                containerWidth: containerWidth
            )
            rootNode = result.root
            focusedPaneId = result.newPaneId
            zoomedPaneId = nil
        } catch {
            store.report(error)
        }
    }

    func closePane(_ paneId: UUID) {
        guard rootNode.allLeaves.count > 1,
              let updated = SplitLayoutEngine.close(root: rootNode, paneId: paneId)
        else { return }
        removeTerminals(paneId) { _ in true }
        rootNode = updated
        if focusedPaneId == paneId { focusedPaneId = updated.allLeaves[0].id }
        if zoomedPaneId == paneId { zoomedPaneId = nil }
    }

    func toggleZoomFocusedPane() {
        zoomedPaneId = SplitLayoutEngine.toggleZoom(currentZoomedPaneId: zoomedPaneId, targetPaneId: focusedPaneId)
    }

    func toggleDiff(_ paneId: UUID? = nil) {
        guard let pane = rootNode.leaf(withId: paneId ?? focusedPaneId), pane.sessionId != nil else { return }
        updatePane(pane.id) { $0.mode = pane.mode == .diff ? .chat : .diff }
    }

    /// `Cmd+Shift+R`. Shows the reviewer in the pane the shortcut was used in.
    func startReview() {
        let paneId = focusedPaneId
        guard let sessionId = selectedSessionId else { return NSSound.beep() }
        Task {
            guard let reviewId = await store.startReview(of: sessionId),
                  rootNode.leaf(withId: paneId)?.sessionId == sessionId
            else { return }
            updatePane(paneId) {
                $0.sessionId = reviewId
                $0.mode = .chat
            }
        }
    }

    // MARK: - Terminals

    /// `Cmd+T`. The shell keeps running while the pane shows the chat.
    func toggleShell(_ paneId: UUID? = nil) {
        guard let pane = rootNode.leaf(withId: paneId ?? focusedPaneId) else { return }
        if pane.mode != .terminalShell, terminal(in: pane, mode: .terminalShell) == nil {
            do {
                let request = try pane.sessionId.flatMap { try store.database?.launchRequest(sessionId: $0) }
                addTerminal(to: pane, mode: .terminalShell, request: request, command: nil)
            } catch {
                return store.report(error)
            }
        }
        updatePane(pane.id) { $0.mode = pane.mode == .terminalShell ? .chat : .terminalShell }
    }

    /// `Cmd+Shift+T`. Continues the session in its own CLI; the second press ends that CLI.
    func toggleResume(_ paneId: UUID? = nil) {
        guard let pane = rootNode.leaf(withId: paneId ?? focusedPaneId), let sessionId = pane.sessionId else { return }
        if let running = terminal(in: pane, mode: .terminalResume) {
            if pane.mode == .terminalResume {
                removeTerminals(pane.id) { $0.id == running.id }
            } else {
                updatePane(pane.id) { $0.mode = .terminalResume }
            }
            return
        }
        guard !store.handedOffSessionIds.contains(sessionId) else { return store.report(HandoffError.openInTerminal) }
        Task {
            guard let request = await store.beginHandoff(sessionId) else { return }
            // The window or pane may be gone, or show another session by now.
            guard !isClosed, let current = rootNode.leaf(withId: pane.id), current.sessionId == sessionId,
                  let command = SplitLayoutEngine.resumeCommand(for: request, settings: store.settings[request.provider])
            else { return store.endHandoff(sessionId) }
            addTerminal(to: current, mode: .terminalResume, request: request, command: command)
            updatePane(pane.id) { $0.mode = .terminalResume }
        }
    }

    func closeTerminals(paneId: UUID, sessionId: String?) {
        removeTerminals(paneId) { $0.sessionId == sessionId }
    }

    /// Ends everything the window runs.
    func close() {
        isClosed = true
        for paneId in Array(terminals.keys) { removeTerminals(paneId) { _ in true } }
        registry.prune(keeping: [])
    }

    private func terminal(in pane: PaneLeaf, mode: PaneDisplayMode) -> PaneTerminal? {
        terminals[pane.id]?.first { $0.mode == mode && $0.sessionId == pane.sessionId }
    }

    private func addTerminal(to pane: PaneLeaf, mode: PaneDisplayMode, request: LaunchSessionRequest?, command: String?) {
        var environment = request?.extraEnvironment ?? [:]
        environment["TARMAC_PANE_ID"] = pane.id.uuidString
        let terminal = PaneTerminal(sessionId: pane.sessionId, mode: mode, options: TerminalSurfaceOptions(
            workingDirectory: request?.workingDirectory ?? NSHomeDirectory(),
            envVars: environment,
            command: command,
            waitAfterCommand: command != nil // Keeps a failing CLI's message on screen.
        )) { [weak self] in
            guard let self, let current = rootNode.leaf(withId: pane.id) else { return false }
            if current.mode == mode, current.sessionId == pane.sessionId { return true }
            focusRequest += 1 // What had the keyboard gave it up for this terminal.
            return false
        }
        terminal.state.onClose = { [weak self, id = terminal.id] _ in
            self?.removeTerminals(pane.id, hasExited: true) { $0.id == id }
        }
        terminals[pane.id, default: []].append(terminal)
    }

    private func removeTerminals(_ paneId: UUID, hasExited: Bool = false, where shouldRemove: (PaneTerminal) -> Bool) {
        for terminal in (terminals[paneId] ?? []).filter(shouldRemove) {
            terminals[paneId]?.removeAll { $0.id == terminal.id }
            if terminal.mode == .terminalResume, let sessionId = terminal.sessionId {
                // shortcut: Ghostty does not tell when a CLI it stopped is gone, so wait. Watch its pid once Ghostty exposes it.
                let delay = hasExited ? Duration.zero : .seconds(3)
                Task { [store] in
                    try? await Task.sleep(for: delay)
                    store.endHandoff(sessionId)
                }
            }
            if let pane = rootNode.leaf(withId: paneId), pane.mode == terminal.mode, pane.sessionId == terminal.sessionId {
                updatePane(paneId) { $0.mode = .chat }
            }
        }
    }

    private func updatePane(_ paneId: UUID, _ change: (inout PaneLeaf) -> Void) {
        let oldMode = rootNode.leaf(withId: paneId)?.mode
        rootNode = SplitLayoutEngine.updatingLeaf(in: rootNode, paneId: paneId) { pane in
            var copy = pane
            change(&copy)
            return copy
        }
        if rootNode.leaf(withId: paneId)?.mode != oldMode {
            registry.releaseKeyboard(paneId)
            if paneId == focusedPaneId { focusRequest += 1 }
        }
    }
}

/// The menu sees ⌥Tab only after a text field or terminal has used it, unlike keys with ⌘.
private final class TabFirstWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.specialKey == .tab,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor
final class TarmacWindowController: NSWindowController, NSWindowDelegate {
    let splitState: WindowSplitState
    var onClose: ((TarmacWindowController) -> Void)?
    private var focusObservation: NSKeyValueObservation?

    init(store: TarmacWorkspaceStore, initialSessionId: String? = nil) {
        splitState = WindowSplitState(store: store, initialSessionId: initialSessionId)

        let window = TabFirstWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Tarmac"
        window.titlebarAppearsTransparent = true
        window.contentView = NSHostingView(rootView: TarmacShellView(store: store, splitState: splitState))
        super.init(window: window)
        window.delegate = self

        // Terminals and text fields take clicks themselves, so follow the keyboard focus instead.
        focusObservation = window.observe(\.firstResponder) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, let view = window.firstResponder as? NSView,
                      let paneId = self.splitState.registry.paneId(containing: view),
                      paneId != self.splitState.focusedPaneId
                else { return }
                self.splitState.focusedPaneId = paneId
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func windowWillClose(_ notification: Notification) {
        focusObservation = nil
        splitState.close()
        window?.contentView = nil
        onClose?(self)
    }
}
