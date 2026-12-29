import AppKit
import GhosttyKit
import GhosttyTerminal
import SwiftUI
import TarmacCore

@MainActor
final class TarmacAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var database: TarmacDatabase?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let dbStatus: String
        do {
            let db = try TarmacDatabase(path: TarmacDatabase.defaultPath())
            self.database = db
            let projectCount = try db.fetchProjects().count
            let sessionCount = try db.fetchAttentionInboxSessions().count
            dbStatus = "WAL Ready • \(projectCount) projects • \(sessionCount) sessions"
        } catch {
            dbStatus = "DB Error: \(error.localizedDescription)"
        }

        let contentView = TarmacShellView(databaseStatus: dbStatus)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780),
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
}

struct TarmacShellView: View {
    let databaseStatus: String

    var body: some View {
        NavigationSplitView {
            List {
                Section("Needs You") {
                    Text("No pending approvals")
                        .foregroundStyle(.secondary)
                }
                Section("Ready to Review") {
                    Text("No diffs awaiting review")
                        .foregroundStyle(.secondary)
                }
                Section("Working") {
                    Text("0 active agents")
                        .foregroundStyle(.secondary)
                }
                Section("Done") {
                    Text("No recent sessions")
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            VStack(spacing: 12) {
                Image(systemName: "airplane.departure")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("Tarmac")
                    .font(.title.bold())
                Text("Native Swift 6 + libghostty cockpit for Claude Code & Codex")
                    .foregroundStyle(.secondary)
                Text(databaseStatus)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

let app = NSApplication.shared
let delegate = TarmacAppDelegate()
app.delegate = delegate
app.run()
