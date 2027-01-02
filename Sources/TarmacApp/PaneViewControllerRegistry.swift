import AppKit
import GhosttyTerminal
import SwiftUI
import TarmacCore

/// Stable per-pane `NSViewController` registry so reparenting inside recursive `NSSplitView`
/// hierarchies never destroys live `GhosttyKit` Metal surfaces.
@MainActor
final class PaneViewControllerRegistry {
    private var controllers: [UUID: NSViewController] = [:]

    func view(for paneId: UUID, splitState: WindowSplitState) -> NSView {
        if let existing = controllers[paneId] { return existing.view }
        let hosting = NSHostingController(rootView: PaneView(paneId: paneId, splitState: splitState))
        hosting.sizingOptions = []
        controllers[paneId] = hosting
        return hosting.view
    }

    func paneId(containing view: NSView) -> UUID? {
        controllers.first { view.isDescendant(of: $0.value.view) }?.key
    }

    /// True while something in the pane, such as selected transcript text, has the keyboard.
    func hasKeyboard(_ paneId: UUID) -> Bool {
        guard let view = controllers[paneId]?.view, let responder = view.window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: view)
    }

    /// Takes the keyboard away from a pane, so keys never reach something hidden or not focused.
    func releaseKeyboard(_ paneId: UUID) {
        if hasKeyboard(paneId) { controllers[paneId]?.view.window?.makeFirstResponder(nil) }
    }

    func prune(keeping activeIds: Set<UUID>) {
        for (id, controller) in controllers where !activeIds.contains(id) {
            controller.view.removeFromSuperview()
            controllers[id] = nil
        }
    }
}

/// A live terminal of one pane. It keeps running while the pane shows something else.
@MainActor
struct PaneTerminal: Identifiable {
    let id = UUID()
    let sessionId: String?
    let mode: PaneDisplayMode
    let state: TerminalViewState

    init(sessionId: String?, mode: PaneDisplayMode, options: TerminalSurfaceOptions, mayTakeKeyboard: @escaping () -> Bool) {
        self.sessionId = sessionId
        self.mode = mode
        state = TerminalViewState()
        state.configuration = options
        state.makePlatformView = {
            let view = MenuFirstTerminalView(frame: .zero)
            view.mayTakeKeyboard = mayTakeKeyboard
            return view
        }
    }
}

/// Ghostty binds ⌘N, ⌘T, ⌘D and more itself, and views see keys before the menu does.
private final class MenuFirstTerminalView: TerminalView {
    var mayTakeKeyboard: () -> Bool = { true }

    /// Ghostty answers a focus request late, when the pane may show something else already.
    override func becomeFirstResponder() -> Bool {
        mayTakeKeyboard() && super.becomeFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

struct PaneView: View {
    let paneId: UUID
    let splitState: WindowSplitState

    private var store: TarmacWorkspaceStore { splitState.store }

    var body: some View {
        if let pane = splitState.rootNode.leaf(withId: paneId) {
            let session = pane.sessionId.flatMap { store.snapshot.session(withId: $0) }
            VStack(spacing: 0) {
                header(pane, session)
                Divider()
                content(pane, session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay {
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(splitState.showsFocus(on: paneId) ? 0.65 : 0), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { splitState.focusedPaneId = paneId }
            // Also those hidden behind another session: their worktree is gone.
            .onChange(of: (splitState.terminals[paneId] ?? []).compactMap(\.sessionId).filter {
                store.snapshot.session(withId: $0)?.status == .settled
            }) { _, settled in
                for id in settled { splitState.closeTerminals(paneId: paneId, sessionId: id) }
            }
        }
    }

    private func content(_ pane: PaneLeaf, _ session: SessionRecord?) -> some View {
        let focusRequest = splitState.focusedPaneId == paneId ? splitState.focusRequest : nil
        return ZStack {
            Group {
                if let session {
                    SessionView(
                        store: store,
                        session: session,
                        focusRequest: pane.mode == .chat ? focusRequest : nil,
                        needsKeyboard: {
                            splitState.focusedPaneId == paneId && splitState.rootNode.leaf(withId: paneId)?.mode == .chat
                                && !splitState.registry.hasKeyboard(paneId)
                        }
                    )
                } else {
                    placeholder
                }
            }
            .opacity(pane.mode == .chat ? 1 : 0)
            .allowsHitTesting(pane.mode == .chat)
            .accessibilityHidden(pane.mode != .chat)

            if pane.mode == .diff, let session {
                DiffView(store: store, session: session)
            }

            ForEach(splitState.terminals[paneId] ?? []) { terminal in
                let isShown = pane.mode == terminal.mode && pane.sessionId == terminal.sessionId
                TerminalSurfaceView(context: terminal.state)
                    .opacity(isShown ? 1 : 0)
                    .allowsHitTesting(isShown)
                    .accessibilityHidden(!isShown)
                    .onChange(of: isShown, initial: true) { terminal.state.isSurfaceVisible = isShown }
                    // Also runs when a split puts the pane back into the window.
                    .onChange(of: isShown ? focusRequest : nil, initial: true) { _, request in
                        guard request != nil else { return }
                        // Ghostty's own request may come so late that it pulls the focus back from the next pane.
                        Task {
                            guard splitState.focusedPaneId == paneId else { return }
                            if terminal.state.attachedPlatformView?.acquireProgrammaticFocus() != true { terminal.state.requestFocus() }
                        }
                    }
            }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "airplane.departure")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Select a session, or start a new one")
                .foregroundStyle(.secondary)
            Button("New Session ⇧⌘N") { splitState.isCreatingSession = true }
        }
    }

    private func header(_ pane: PaneLeaf, _ session: SessionRecord?) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(session?.title ?? "Empty Pane").font(.callout.weight(.semibold))
                if let session {
                    Button(([
                        session.provider.rawValue,
                        session.model.isEmpty ? "default model" : session.model,
                        "effort: \(session.effortLevel)",
                        session.isReadOnly ? "read-only" : session.permissionMode.title.lowercased(),
                        session.usesApiCreditOverflow ? "Console credits" : nil
                    ] as [String?]).compactMap(\.self).joined(separator: " • ")) { focused { splitState.switchingSessionId = session.id } }
                    .buttonStyle(.plain)
                    .disabled(session.status == .settled)
                    .help("Switch model, effort or permissions")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 4)

            if let session, session.status != .settled, !session.isReadOnly {
                Button(store.pendingExecutions[session.id] == nil ? "Execute" : "Handing Off…") { focused { store.execute(session.id) } }
                    .disabled(store.pendingExecutions[session.id] != nil)
                    .help("Write a short handoff of this plan and carry it out in a fresh Claude Sonnet session")
            }
            if session != nil {
                modeButton("Changes", "⇧⌘E", isOn: pane.mode == .diff) { splitState.toggleDiff(paneId) }
            }
            modeButton("Shell", "⌘T", isOn: pane.mode == .terminalShell) { splitState.toggleShell(paneId) }
            if let session {
                modeButton(pane.mode == .terminalResume ? "End CLI" : "CLI", "⇧⌘T", isOn: pane.mode == .terminalResume) {
                    splitState.toggleResume(paneId)
                }
                if session.status != .settled {
                    Button(store.settlingSessionIds.contains(session.id) ? "Settling…" : "Settle") { focused { store.settle(session) } }
                        .disabled(store.settlingSessionIds.contains(session.id))
                        .help("End the agent, remove its worktree and move the session to Done. The branch is kept.")
                }
            }
            if splitState.rootNode.allLeaves.count > 1 {
                Button { splitState.closePane(paneId) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close Pane")
                    .accessibilityLabel("Close Pane")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// Buttons take the click themselves, so the pane would not notice it.
    private func focused(_ action: () -> Void) {
        splitState.focusedPaneId = paneId
        action()
    }

    private func modeButton(_ title: String, _ shortcut: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(title) { focused(action) }
            .help("\(title) \(shortcut)")
            .tint(isOn ? .accentColor : nil)
            .buttonStyle(.bordered)
    }
}
