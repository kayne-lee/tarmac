import AppKit
import GhosttyTerminal
import SwiftUI
import TarmacCore

/// Stable per-pane `NSViewController` registry so reparenting inside recursive `NSSplitView`
/// hierarchies never destroys live `GhosttyKit` Metal surfaces or drops keyboard focus.
@MainActor
final class PaneViewControllerRegistry {
    private var controllers: [UUID: PaneHostViewController] = [:]

    func controller(
        for pane: PaneLeaf,
        store: TarmacWorkspaceStore,
        isFocused: Bool,
        onFocus: @escaping (UUID) -> Void,
        onToggleTerminal: @escaping (UUID, PaneDisplayMode) -> Void,
        onClose: @escaping (UUID) -> Void
    ) -> PaneHostViewController {
        let controller: PaneHostViewController
        if let existing = controllers[pane.id] {
            controller = existing
        } else {
            controller = PaneHostViewController(paneId: pane.id)
            controllers[pane.id] = controller
        }

        controller.update(
            pane: pane,
            store: store,
            isFocused: isFocused,
            onFocus: onFocus,
            onToggleTerminal: onToggleTerminal,
            onClose: onClose
        )
        return controller
    }

    func prune(keeping activeIds: Set<UUID>) {
        for (id, controller) in controllers where !activeIds.contains(id) {
            controller.teardown()
            controllers.removeValue(forKey: id)
        }
    }
}

@MainActor
final class PaneHostViewController: NSViewController {
    let paneId: UUID
    private let terminalState = TerminalViewState()
    private var hostingView: NSHostingView<PaneSurfaceHostView>?
    private var lastTerminalConfigKey: String?

    init(paneId: UUID) {
        self.paneId = paneId
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        self.view = container
    }

    func update(
        pane: PaneLeaf,
        store: TarmacWorkspaceStore,
        isFocused: Bool,
        onFocus: @escaping (UUID) -> Void,
        onToggleTerminal: @escaping (UUID, PaneDisplayMode) -> Void,
        onClose: @escaping (UUID) -> Void
    ) {
        let session = pane.sessionId.flatMap { store.snapshot.session(withId: $0) }
        let worktree = session.flatMap { store.worktree(for: $0) }
        let workingDirectory = worktree?.path
            ?? session.flatMap { store.projectRoot(for: $0.projectId) }
            ?? FileManager.default.homeDirectoryForCurrentUser.path

        var envVars: [String: String] = ["TARMAC_PANE_ID": pane.id.uuidString]
        if let worktree {
            for (k, v) in WorktreeSandbox.environmentForWorktree(portBase: worktree.portBase, slug: worktree.slug) {
                envVars[k] = v
            }
        }

        let command: String?
        switch pane.mode {
        case .chat, .terminalShell:
            command = nil
        case .terminalResume:
            command = session.map { SplitLayoutEngine.resumeCommand(for: $0) }
        }

        let configKey = "\(workingDirectory)|\(command ?? "")|\(envVars["PORT_BASE"] ?? "")"
        if lastTerminalConfigKey != configKey {
            lastTerminalConfigKey = configKey
            terminalState.configuration = TerminalSurfaceOptions(
                backend: .exec,
                workingDirectory: workingDirectory,
                envVars: envVars,
                command: command,
                waitAfterCommand: command != nil
            )
        }

        // Pause Ghostty display link when pane is in structured chat mode, preserving scrollback.
        terminalState.isSurfaceVisible = (pane.mode != .chat)
        if pane.mode != .chat && isFocused {
            terminalState.requestFocus()
        }

        let rootView = PaneSurfaceHostView(
            pane: pane,
            session: session,
            worktree: worktree,
            pendingApprovals: session.flatMap { store.snapshot.pendingApprovalsBySessionId[$0.id] } ?? [],
            terminalState: terminalState,
            isFocused: isFocused,
            onFocus: { onFocus(pane.id) },
            onToggleTerminal: { mode in onToggleTerminal(pane.id, mode) },
            onClose: { onClose(pane.id) },
            onResolveApproval: { approval, allow in
                store.resolveApproval(approval, allow: allow)
            }
        )

        if let hostingView {
            hostingView.rootView = rootView
        } else {
            let hosting = NSHostingView(rootView: rootView)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: view.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            self.hostingView = hosting
        }
    }

    func teardown() {
        terminalState.isSurfaceVisible = false
        hostingView?.removeFromSuperview()
        hostingView = nil
    }
}

struct PaneSurfaceHostView: View {
    let pane: PaneLeaf
    let session: SessionRecord?
    let worktree: WorktreeRecord?
    let pendingApprovals: [PendingApprovalRecord]
    let terminalState: TerminalViewState
    let isFocused: Bool
    let onFocus: () -> Void
    let onToggleTerminal: (PaneDisplayMode) -> Void
    let onClose: () -> Void
    let onResolveApproval: (PendingApprovalRecord, Bool) -> Void

    var body: some View {
        GeometryReader { proxy in
            let diffStyle = SplitLayoutGuardrails.diffLayoutStyle(forPaneWidth: proxy.size.width)
            VStack(spacing: 0) {
                paneHeader(diffStyle: diffStyle, width: proxy.size.width)
                Divider()

                ZStack {
                    // Structured chat & inline approvals layer
                    SessionPaneChatView(
                        session: session,
                        pendingApprovals: pendingApprovals,
                        diffStyle: diffStyle,
                        onResolveApproval: onResolveApproval
                    )
                    .opacity(pane.mode == .chat ? 1 : 0)
                    .allowsHitTesting(pane.mode == .chat)

                    // Live GhosttyKit (libghostty) layer kept alive across mode flips
                    if pane.mode != .chat {
                        TerminalSurfaceView(context: terminalState)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .overlay(
                Rectangle()
                    .strokeBorder(
                        isFocused ? Color.accentColor.opacity(0.65) : Color.clear,
                        lineWidth: 2
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                onFocus()
            }
        }
    }

    @ViewBuilder
    private func paneHeader(diffStyle: DiffLayoutStyle, width: CGFloat) -> some View {
        HStack(spacing: 8) {
            Text(session?.title ?? "Empty Pane")
                .font(.caption.weight(.semibold))
                .lineLimit(1)

            if let worktree {
                Text("PORT \(worktree.portBase)")
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }

            Text(diffStyle == .unified ? "Unified Diff (<600pt)" : "Side-by-Side Diff")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)

            Spacer()

            Button(pane.mode == .terminalShell ? "Chat" : "Shell ⌘T") {
                onToggleTerminal(pane.mode == .terminalShell ? .chat : .terminalShell)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            if session != nil {
                Button("Resume ⌘⇧T") {
                    onToggleTerminal(pane.mode == .terminalResume ? .chat : .terminalResume)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .help("Close Pane")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

struct SessionPaneChatView: View {
    let session: SessionRecord?
    let pendingApprovals: [PendingApprovalRecord]
    let diffStyle: DiffLayoutStyle
    let onResolveApproval: (PendingApprovalRecord, Bool) -> Void

    var body: some View {
        if let session {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.title)
                            .font(.title3.bold())
                        Text("\(session.provider.rawValue) • \(session.model) • effort: \(session.effortLevel)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(session.attentionBucket.rawValue)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                }

                if !pendingApprovals.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Pending Approvals")
                            .font(.headline)
                        ForEach(pendingApprovals, id: \.id) { approval in
                            InlineApprovalCard(approval: approval) { allow in
                                onResolveApproval(approval, allow)
                            }
                        }
                    }
                }

                Divider()
                Text("Diff layout mode: \(diffStyle.rawValue) • Press ⌘T for worktree Ghostty shell or ⌘⇧T for --resume handoff.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "airplane.departure")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("Select a session from the Attention Inbox or press ⌘T for a Ghostty shell")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
