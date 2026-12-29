import AppKit
import GhosttyKit
import GhosttyTerminal
import SwiftUI
import TarmacCore

@MainActor
final class TarmacAppDelegate: NSObject, NSApplicationDelegate {
    private var windowControllers: [TarmacWindowController] = []
    private let workspaceStore = TarmacWorkspaceStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        openNewWindow(initialSessionId: workspaceStore.selectedSessionId)

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private var activeWindowController: TarmacWindowController? {
        if let key = NSApp.keyWindow {
            return windowControllers.first { $0.window === key }
        }
        return windowControllers.last
    }

    private func openNewWindow(initialSessionId: String? = nil) {
        let controller = TarmacWindowController(
            store: workspaceStore,
            initialSessionId: initialSessionId
        )
        if let lastFrame = windowControllers.last?.window?.frame {
            controller.window?.setFrameOrigin(NSPoint(x: lastFrame.origin.x + 28, y: lastFrame.origin.y - 28))
        } else {
            controller.window?.center()
        }
        controller.showWindow(nil)
        windowControllers.append(controller)
    }

    // MARK: - Menu Actions

    @objc private func newWindowAction(_ sender: Any?) {
        openNewWindow(initialSessionId: workspaceStore.selectedSessionId)
    }

    @objc private func splitRightAction(_ sender: Any?) {
        activeWindowController?.splitState.splitFocused(
            axis: .horizontal,
            sessionId: workspaceStore.selectedSessionId
        )
    }

    @objc private func splitDownAction(_ sender: Any?) {
        activeWindowController?.splitState.splitFocused(
            axis: .vertical,
            sessionId: workspaceStore.selectedSessionId
        )
    }

    @objc private func toggleZoomAction(_ sender: Any?) {
        activeWindowController?.splitState.toggleZoomFocusedPane()
    }

    @objc private func toggleGhosttyShellAction(_ sender: Any?) {
        activeWindowController?.splitState.toggleTerminalMode(mode: .terminalShell)
    }

    @objc private func toggleGhosttyResumeAction(_ sender: Any?) {
        activeWindowController?.splitState.toggleTerminalMode(mode: .terminalResume)
    }

    @objc private func jumpToNextAttentionSession(_ sender: Any?) {
        workspaceStore.jumpToNextAttentionSession()
        if let nextId = workspaceStore.selectedSessionId {
            activeWindowController?.splitState.assignSessionToFocusedPane(nextId)
        }
    }

    @objc private func crossModelReviewAction(_ sender: Any?) {
        workspaceStore.triggerCrossModelReview()
        if let nextId = workspaceStore.selectedSessionId {
            activeWindowController?.splitState.assignSessionToFocusedPane(nextId)
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit Tarmac",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File Menu (Cmd+N multi-window)
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let newWinItem = NSMenuItem(
            title: "New Window",
            action: #selector(newWindowAction(_:)),
            keyEquivalent: "n"
        )
        newWinItem.keyEquivalentModifierMask = [.command]
        newWinItem.target = self
        fileMenu.addItem(newWinItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Panes Menu (Ghostty shortcuts)
        let panesMenuItem = NSMenuItem()
        let panesMenu = NSMenu(title: "Panes")

        let splitRight = NSMenuItem(
            title: "Split Right",
            action: #selector(splitRightAction(_:)),
            keyEquivalent: "d"
        )
        splitRight.keyEquivalentModifierMask = [.command]
        splitRight.target = self
        panesMenu.addItem(splitRight)

        let splitDown = NSMenuItem(
            title: "Split Down",
            action: #selector(splitDownAction(_:)),
            keyEquivalent: "d"
        )
        splitDown.keyEquivalentModifierMask = [.command, .shift]
        splitDown.target = self
        panesMenu.addItem(splitDown)

        let toggleZoom = NSMenuItem(
            title: "Toggle Zoom Pane",
            action: #selector(toggleZoomAction(_:)),
            keyEquivalent: "\r"
        )
        toggleZoom.keyEquivalentModifierMask = [.command, .shift]
        toggleZoom.target = self
        panesMenu.addItem(toggleZoom)

        panesMenu.addItem(.separator())

        let toggleShell = NSMenuItem(
            title: "Toggle Worktree Shell (Ghostty)",
            action: #selector(toggleGhosttyShellAction(_:)),
            keyEquivalent: "t"
        )
        toggleShell.keyEquivalentModifierMask = [.command]
        toggleShell.target = self
        panesMenu.addItem(toggleShell)

        let toggleResume = NSMenuItem(
            title: "Handoff to CLI --resume (Ghostty)",
            action: #selector(toggleGhosttyResumeAction(_:)),
            keyEquivalent: "t"
        )
        toggleResume.keyEquivalentModifierMask = [.command, .shift]
        toggleResume.target = self
        panesMenu.addItem(toggleResume)

        panesMenuItem.submenu = panesMenu
        mainMenu.addItem(panesMenuItem)

        // Inbox Menu (Cmd+Shift+U)
        let inboxMenuItem = NSMenuItem()
        let inboxMenu = NSMenu(title: "Inbox")
        let nextItem = NSMenuItem(
            title: "Jump to Next Blocked / Review Session",
            action: #selector(jumpToNextAttentionSession(_:)),
            keyEquivalent: "u"
        )
        nextItem.keyEquivalentModifierMask = [.command, .shift]
        nextItem.target = self
        inboxMenu.addItem(nextItem)

        let reviewItem = NSMenuItem(
            title: "Cross-Model Review (Claude ↔ Codex)",
            action: #selector(crossModelReviewAction(_:)),
            keyEquivalent: "r"
        )
        reviewItem.keyEquivalentModifierMask = [.command, .shift]
        reviewItem.target = self
        inboxMenu.addItem(reviewItem)

        inboxMenuItem.submenu = inboxMenu
        mainMenu.addItem(inboxMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

struct TarmacShellView: View {
    @Bindable var store: TarmacWorkspaceStore
    @Bindable var splitState: WindowSplitState

    var body: some View {
        VStack(spacing: 0) {
            if let alert = store.overflowAlert {
                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .foregroundStyle(.orange)
                    Text(alert.message)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button("Cross-Review ⌘⇧R") {
                        store.triggerCrossModelReview()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.14))
                Divider()
            }

            NavigationSplitView {
                AttentionInboxView(store: store)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
                    .onChange(of: store.selectedSessionId) { _, newValue in
                        if let newValue {
                            splitState.assignSessionToFocusedPane(newValue)
                        }
                    }
            } detail: {
                SplitContainerView(
                    rootNode: splitState.rootNode,
                    zoomedPaneId: splitState.zoomedPaneId,
                    focusedPaneId: splitState.focusedPaneId,
                    store: store,
                    registry: splitState.registry,
                    onFocusPane: { paneId in
                        splitState.focusedPaneId = paneId
                    },
                    onToggleTerminal: { paneId, mode in
                        splitState.toggleTerminalMode(for: paneId, mode: mode)
                    },
                    onClosePane: { paneId in
                        splitState.closePane(paneId)
                    },
                    onContainerWidthChange: { width in
                        splitState.containerWidth = width
                    }
                )
            }

            QuotaStatusBarView(
                snapshot: store.snapshot,
                statusBanner: splitState.localToast ?? store.statusBanner,
                onImportT3: { store.importFromT3Code() }
            )
        }
    }
}

let app = NSApplication.shared
let delegate = TarmacAppDelegate()
app.delegate = delegate
app.run()
