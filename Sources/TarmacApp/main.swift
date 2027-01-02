import AppKit
import SwiftUI
import TarmacCore

@MainActor
final class TarmacAppDelegate: NSObject, NSApplicationDelegate {
    private var windowControllers: [TarmacWindowController] = []
    private var settingsWindow: NSWindow?
    private lazy var workspaceStore = TarmacWorkspaceStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        openNewWindow()

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Closing the last window and then keeping the agents running leaves the app without one.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openNewWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workflow = workspaceStore.workflow else { return .terminateNow }
        let working = workspaceStore.snapshot.working.count
            + workspaceStore.snapshot.needsYou.count { $0.status == .waitingApproval }
        if working > 0 {
            let alert = NSAlert()
            alert.messageText = working == 1 ? "An agent is still working" : "\(working) agents are still working"
            alert.informativeText = "Quitting stops them. You can continue the sessions later."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        Task {
            try? await workflow.stopAllProcesses()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Nil while a sheet is open, so shortcuts never act on a pane behind it.
    private var activeSplitState: WindowSplitState? {
        windowControllers.first { $0.window === NSApp.keyWindow }?.splitState
    }

    private func openNewWindow(initialSessionId: String? = nil) {
        let controller = TarmacWindowController(store: workspaceStore, initialSessionId: initialSessionId)
        controller.onClose = { [weak self] closed in
            self?.windowControllers.removeAll { $0 === closed }
        }
        if let lastFrame = windowControllers.last?.window?.frame {
            controller.window?.setFrameOrigin(NSPoint(x: lastFrame.origin.x + 28, y: lastFrame.origin.y - 28))
        } else {
            controller.window?.center()
        }
        controller.showWindow(nil)
        windowControllers.append(controller)
    }

    // MARK: - Menu Actions

    @objc private func newWindow(_ sender: Any?) {
        openNewWindow(initialSessionId: activeSplitState?.selectedSessionId)
    }

    @objc private func newSession(_ sender: Any?) { activeSplitState?.isCreatingSession = true }
    @objc private func splitRight(_ sender: Any?) { activeSplitState?.splitFocused(axis: .horizontal) }
    @objc private func splitDown(_ sender: Any?) { activeSplitState?.splitFocused(axis: .vertical) }
    @objc private func closePane(_ sender: Any?) {
        // A sheet or the last pane has nothing to close but its window.
        guard let state = activeSplitState, state.rootNode.allLeaves.count > 1 else {
            NSApp.keyWindow?.performClose(sender)
            return
        }
        state.closePane(state.focusedPaneId)
    }
    @objc private func toggleZoom(_ sender: Any?) { activeSplitState?.toggleZoomFocusedPane() }
    @objc private func focusLeft(_ sender: Any?) { activeSplitState?.focusPane(.left) }
    @objc private func focusRight(_ sender: Any?) { activeSplitState?.focusPane(.right) }
    @objc private func focusUp(_ sender: Any?) { activeSplitState?.focusPane(.up) }
    @objc private func focusDown(_ sender: Any?) { activeSplitState?.focusPane(.down) }
    @objc private func focusNextPane(_ sender: Any?) { activeSplitState?.focusNextPane() }
    @objc private func toggleShell(_ sender: Any?) { activeSplitState?.toggleShell() }
    @objc private func toggleResume(_ sender: Any?) { activeSplitState?.toggleResume() }
    @objc private func toggleDiff(_ sender: Any?) { activeSplitState?.toggleDiff() }
    @objc private func startReview(_ sender: Any?) { activeSplitState?.startReview() }
    @objc private func executePlan(_ sender: Any?) {
        guard let sessionId = activeSplitState?.selectedSessionId else { return NSSound.beep() }
        workspaceStore.execute(sessionId)
    }
    @objc private func switchModel(_ sender: Any?) {
        guard let state = activeSplitState, let sessionId = state.selectedSessionId else { return NSSound.beep() }
        state.switchingSessionId = sessionId
    }
    @objc private func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(store: workspaceStore)))
            window.title = "Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
    @objc private func editConsoleCredits(_ sender: Any?) { activeSplitState?.isEditingConsoleCredits = true }
    @objc private func allowApproval(_ sender: Any?) { resolveFirstApproval(allow: true) }
    @objc private func denyApproval(_ sender: Any?) { resolveFirstApproval(allow: false) }

    private func resolveFirstApproval(allow: Bool) {
        // Holding the keys must not answer requests that were never on screen.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        guard let approval = activeSplitState?.visibleApproval else { return NSSound.beep() }
        workspaceStore.resolveApproval(approval, allow: allow)
    }

    @objc private func jumpToNextAttentionSession(_ sender: Any?) { activeSplitState?.jumpToNextAttentionSession() }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(item("Settings…", #selector(showSettings(_:)), ","))
        appMenu.addItem(item("Console Credits…", #selector(editConsoleCredits(_:)), ""))
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Tarmac",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("New Session…", #selector(newSession(_:)), "n", shift: true))
        fileMenu.addItem(item("New Window", #selector(newWindow(_:)), "n"))
        fileMenu.addItem(item("Close", #selector(closePane(_:)), "w"))
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Without an Edit menu, ⌘C, ⌘V and ⌘A do nothing in text fields.
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let panesMenuItem = NSMenuItem()
        let panesMenu = NSMenu(title: "Panes")
        panesMenu.addItem(item("Split Right", #selector(splitRight(_:)), "d"))
        panesMenu.addItem(item("Split Down", #selector(splitDown(_:)), "d", shift: true))
        panesMenu.addItem(item("Zoom Pane", #selector(toggleZoom(_:)), "\r", shift: true))
        panesMenu.addItem(.separator())
        for (title, action, key, modifiers) in [
            ("Focus Left", #selector(focusLeft(_:)), NSEvent.SpecialKey.leftArrow, [.command, .option]),
            ("Focus Right", #selector(focusRight(_:)), .rightArrow, [.command, .option]),
            ("Focus Up", #selector(focusUp(_:)), .upArrow, [.command, .option]),
            ("Focus Down", #selector(focusDown(_:)), .downArrow, [.command, .option]),
            ("Focus Next Pane", #selector(focusNextPane(_:)), .tab, [.option])
        ] as [(String, Selector, NSEvent.SpecialKey, NSEvent.ModifierFlags)] {
            let focusItem = item(title, action, String(key.unicodeScalar))
            focusItem.keyEquivalentModifierMask = modifiers
            panesMenu.addItem(focusItem)
        }
        panesMenu.addItem(.separator())
        panesMenu.addItem(item("Worktree Shell", #selector(toggleShell(_:)), "t"))
        panesMenu.addItem(item("Continue in CLI", #selector(toggleResume(_:)), "t", shift: true))
        panesMenu.addItem(item("Changes", #selector(toggleDiff(_:)), "e", shift: true))
        panesMenuItem.submenu = panesMenu
        mainMenu.addItem(panesMenuItem)

        let sessionMenuItem = NSMenuItem()
        let sessionMenu = NSMenu(title: "Session")
        sessionMenu.addItem(item("Cross-Model Review", #selector(startReview(_:)), "r", shift: true))
        sessionMenu.addItem(item("Execute Plan in Fresh Session", #selector(executePlan(_:)), ""))
        sessionMenu.addItem(item("Switch Model…", #selector(switchModel(_:)), ""))
        sessionMenuItem.submenu = sessionMenu
        mainMenu.addItem(sessionMenuItem)

        let inboxMenuItem = NSMenuItem()
        let inboxMenu = NSMenu(title: "Inbox")
        inboxMenu.addItem(item("Jump to Next Blocked / Review Session", #selector(jumpToNextAttentionSession(_:)), "u", shift: true))
        inboxMenu.addItem(item("Allow Request", #selector(allowApproval(_:)), "y"))
        inboxMenu.addItem(item("Deny Request", #selector(denyApproval(_:)), "y", shift: true))
        inboxMenuItem.submenu = inboxMenu
        mainMenu.addItem(inboxMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func item(_ title: String, _ action: Selector, _ key: String, shift: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = shift ? [.command, .shift] : [.command]
        item.target = self
        return item
    }
}

struct TarmacShellView: View {
    let store: TarmacWorkspaceStore
    @Bindable var splitState: WindowSplitState

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                AttentionInboxView(store: store, splitState: splitState)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
            } detail: {
                SplitContainerView(splitState: splitState, rootNode: splitState.rootNode, zoomedPaneId: splitState.zoomedPaneId)
                    .frame(minWidth: SplitLayoutGuardrails.minimumRequiredWidth(for: splitState.rootNode), minHeight: 320)
            }

            QuotaOverflowBanner(store: store, splitState: splitState)
            QuotaStatusBarView(
                snapshot: store.snapshot,
                statusBanner: store.statusBanner,
                onImportT3: { store.importFromT3Code() }
            )
        }
        .sheet(isPresented: $splitState.isCreatingSession) {
            NewSessionSheet(store: store) { splitState.select($0) }
        }
        .sheet(isPresented: $splitState.isEditingConsoleCredits) { ConsoleCreditsSheet(store: store) }
        .sheet(isPresented: Binding(
            get: { splitState.switchingSessionId != nil }, set: { if !$0 { splitState.switchingSessionId = nil } }
        )) {
            if let session = splitState.switchingSessionId.flatMap({ store.snapshot.session(withId: $0) }) {
                SwitchModelSheet(store: store, session: session)
            }
        }
    }
}

// A second instance would treat the first one's running agents and dev servers as crash leftovers.
let lockPath = (TarmacDatabase.defaultPath() as NSString).deletingLastPathComponent
try? FileManager.default.createDirectory(atPath: lockPath, withIntermediateDirectories: true)
let instanceLock = open(lockPath + "/tarmac.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
guard instanceLock == -1 || flock(instanceLock, LOCK_EX | LOCK_NB) == 0 else {
    print("Tarmac is already running.")
    exit(1)
}

let app = NSApplication.shared
let delegate = TarmacAppDelegate()
app.delegate = delegate
app.run()
