import AppKit
import GhosttyKit
import GhosttyTerminal
import SwiftUI
import TarmacCore

@MainActor
final class TarmacAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private lazy var workspaceStore = TarmacWorkspaceStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()

        let contentView = TarmacShellView(store: workspaceStore)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Tarmac"
        window.titlebarAppearsTransparent = true
        window.center()
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        self.window = window

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workflow = workspaceStore.workflow else { return .terminateNow }
        let working = workspaceStore.snapshot.working.count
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

    @objc private func newSession(_ sender: Any?) {
        workspaceStore.isCreatingSession = true
    }

    @objc private func allowApproval(_ sender: Any?) { resolveFirstApproval(allow: true) }
    @objc private func denyApproval(_ sender: Any?) { resolveFirstApproval(allow: false) }

    private func resolveFirstApproval(allow: Bool) {
        // Holding the keys must not answer requests that were never on screen.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        guard let sessionId = workspaceStore.selectedSessionId,
              let approval = workspaceStore.snapshot.pendingApprovalsBySessionId[sessionId]?.first
        else { return NSSound.beep() }
        workspaceStore.resolveApproval(approval, allow: allow)
    }

    @objc private func jumpToNextAttentionSession(_ sender: Any?) {
        workspaceStore.jumpToNextAttentionSession()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit Tarmac",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(shiftItem("New Session…", #selector(newSession(_:)), "n"))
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
        let allowItem = NSMenuItem(title: "Allow Request", action: #selector(allowApproval(_:)), keyEquivalent: "y")
        allowItem.target = self
        inboxMenu.addItem(allowItem)
        inboxMenu.addItem(shiftItem("Deny Request", #selector(denyApproval(_:)), "y"))
        inboxMenuItem.submenu = inboxMenu
        mainMenu.addItem(inboxMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func shiftItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = self
        return item
    }
}

struct TarmacShellView: View {
    @Bindable var store: TarmacWorkspaceStore

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                AttentionInboxView(store: store)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
            } detail: {
                if let session = store.selectedSession {
                    SessionView(store: store, session: session)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "airplane.departure")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("Tarmac")
                            .font(.title.bold())
                        Text("Native Swift 6 + libghostty cockpit for Claude Code & Codex")
                            .foregroundStyle(.secondary)
                        Text("WAL Ready • \(store.snapshot.projectCount) projects • \(store.snapshot.totalSessionCount) sessions")
                            .font(.caption.monospaced())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.quaternary, in: Capsule())
                        Button("New Session ⇧⌘N") { store.isCreatingSession = true }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            QuotaStatusBarView(
                snapshot: store.snapshot,
                statusBanner: store.statusBanner,
                onImportT3: { store.importFromT3Code() }
            )
        }
        .sheet(isPresented: $store.isCreatingSession) {
            NewSessionSheet(store: store) { store.selectedSessionId = $0 }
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
