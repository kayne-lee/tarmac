import AppKit
import GhosttyKit
import GhosttyTerminal
import SwiftUI
import TarmacCore

@MainActor
final class TarmacAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let workspaceStore = TarmacWorkspaceStore()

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
        inboxMenuItem.submenu = inboxMenu
        mainMenu.addItem(inboxMenuItem)

        NSApp.mainMenu = mainMenu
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
                    SessionDetailPlaceholderView(
                        session: session,
                        pendingApprovals: store.snapshot.pendingApprovalsBySessionId[session.id] ?? [],
                        onResolveApproval: { approval, allow in
                            store.resolveApproval(approval, allow: allow)
                        }
                    )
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
    }
}

struct SessionDetailPlaceholderView: View {
    let session: SessionRecord
    let pendingApprovals: [PendingApprovalRecord]
    let onResolveApproval: (PendingApprovalRecord, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.title)
                        .font(.title2.bold())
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
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

let app = NSApplication.shared
let delegate = TarmacAppDelegate()
app.delegate = delegate
app.run()
