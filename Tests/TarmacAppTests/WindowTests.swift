import AppKit
import GhosttyTerminal
import Testing
@testable import TarmacApp
@testable import TarmacCore

/// Uses real windows and live terminals: what breaks here is AppKit moving views around.
@MainActor
@Suite("Windows", .serialized)
struct WindowTests {
    private func withStore(_ body: (TarmacWorkspaceStore, URL) async throws -> Void) async throws {
        // Never takes the focus from whoever is working on this Mac.
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tarmac-app-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try TarmacDatabase(path: dir.appendingPathComponent("t.sqlite").path)
        try database.upsertProject(ProjectRecord(id: "p", name: "P", rootPath: dir.path))
        for id in ["a", "b"] {
            try database.upsertSession(SessionRecord(id: id, projectId: "p", title: id, provider: .claude, model: ""))
        }
        try await body(TarmacWorkspaceStore(databasePath: dir.appendingPathComponent("t.sqlite").path), dir)
    }

    private func open(_ store: TarmacWorkspaceStore, _ sessionId: String) -> TarmacWindowController {
        let controller = TarmacWindowController(store: store, initialSessionId: sessionId)
        controller.window?.alphaValue = 0
        controller.window?.ignoresMouseEvents = true
        controller.window?.orderBack(nil)
        return controller
    }

    private func waitUntil(_ isDone: () -> Bool) async {
        for _ in 0..<300 where !isDone() { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(isDone())
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    @Test("Splitting, zooming and closing keep live terminals and pane widths", .timeLimit(.minutes(1)))
    func keepsTerminals() async throws {
        try await withStore { store, dir in
            let controller = open(store, "a")
            let state = controller.splitState
            let first = state.focusedPaneId
            state.toggleShell()
            await waitUntil { state.terminals[first]?.first?.state.surface != nil }
            let view = try #require(state.terminals[first]?.first?.state.attachedPlatformView)
            let surface = try #require(state.terminals[first]?.first?.state.surface)
            await waitUntil { view.window != nil && controller.window?.firstResponder === view }

            state.splitFocused(axis: .horizontal)
            let host = { self.views(SplitHostNSView.self, in: controller.window?.contentView).first }
            await waitUntil { (host()?.subviews.first as? NSSplitView)?.arrangedSubviews.count == 2 }
            let split = try #require(host()?.subviews.first as? NSSplitView)
            split.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            #expect(state.focusedPaneId != first)
            #expect(view.window != nil)
            #expect(split.arrangedSubviews.allSatisfy { $0.frame.width >= 450 })
            split.setPosition(10, ofDividerAt: 0)
            #expect(split.arrangedSubviews[0].frame.width == 450)

            // Other updates leave the arrangement and the divider alone.
            state.select("b")
            store.report(HandoffError.notStarted)
            try await Task.sleep(for: .milliseconds(100))
            #expect(host()?.subviews.first === split)
            #expect(split.arrangedSubviews[0].frame.width == 450)

            state.toggleZoomFocusedPane()
            await waitUntil { view.window == nil }
            state.toggleZoomFocusedPane()
            await waitUntil { view.window != nil }
            state.closePane(state.focusedPaneId)
            await waitUntil { !(host()?.subviews.first is NSSplitView) }
            #expect(view.window != nil)

            // The shell also outlives the chat and other sessions in its pane.
            state.toggleShell()
            state.select("b")
            state.select("a")
            state.toggleShell()
            try await Task.sleep(for: .milliseconds(100))
            #expect(state.terminals[first]?.count == 1)
            #expect(state.terminals[first]?.first?.state.surface === surface)
            controller.close()
        }
    }

    private func expectUsablePanes(_ state: WindowSplitState, _ count: Int) async {
        await waitUntil {
            let shown = state.rootNode.allLeaves
                .map { state.registry.view(for: $0.id, splitState: state) }
                .filter { $0.window != nil }
            return shown.count == count && shown.allSatisfy { $0.frame.width >= 450 && $0.frame.height >= 120 }
        }
    }

    @Test("Nested splits and unzooming keep every pane at a usable size", .timeLimit(.minutes(1)))
    func laysOutNestedSplits() async throws {
        try await withStore { store, _ in
            for (axes, width) in [([SplitAxis.horizontal, .horizontal], 1700.0), ([.horizontal, .vertical], 1320), ([.vertical, .horizontal], 1320)] {
                let controller = open(store, "a")
                controller.window?.setContentSize(NSSize(width: width, height: 840))
                let state = controller.splitState
                await expectUsablePanes(state, 1)
                await waitUntil { state.containerWidth > (axes == [.horizontal, .horizontal] ? 1352 : 901) }
                for (index, axis) in axes.enumerated() {
                    state.splitFocused(axis: axis)
                    await expectUsablePanes(state, index + 2)
                }
                state.toggleZoomFocusedPane()
                await expectUsablePanes(state, 1)
                state.toggleZoomFocusedPane()
                await expectUsablePanes(state, 3)
                controller.close()
            }
        }
    }

    @Test("Closing a window while its session moves to the CLI gives the session back", .timeLimit(.minutes(1)))
    func closesDuringHandoff() async throws {
        try await withStore { store, _ in
            try store.database?.updateSession(id: "a") { $0.nativeSessionId = "n" }
            let controller = open(store, "a")
            controller.splitState.toggleResume()
            controller.close()
            try await Task.sleep(for: .milliseconds(300))
            #expect(controller.splitState.terminals.isEmpty)
            #expect(store.handedOffSessionIds.isEmpty)
        }
    }

    @Test("Windows select on their own and free everything when closed", .timeLimit(.minutes(1)))
    func separatesWindows() async throws {
        try await withStore { store, _ in
            var one: TarmacWindowController? = open(store, "a")
            let two = open(store, "a")
            two.splitState.select("b")
            #expect(one?.splitState.selectedSessionId == "a")
            one?.splitState.toggleShell()
            await waitUntil { one?.splitState.terminals.values.first?.first?.state.surface != nil }
            weak let view = one?.splitState.terminals.values.first?.first?.state.attachedPlatformView
            weak let closed = one
            one?.close()
            one = nil
            await waitUntil { view == nil && closed == nil }
            two.close()
        }
    }

    @Test("Continuing in the CLI needs an idle session and blocks prompts until it ends", .timeLimit(.minutes(1)))
    func handsOff() async throws {
        try await withStore { store, _ in
            let database = try #require(store.database)
            #expect(await store.beginHandoff("a") == nil)
            try database.updateSession(id: "a") { $0.nativeSessionId = "n"; $0.status = .running }
            #expect(await store.beginHandoff("a") == nil)
            try database.updateSession(id: "a") { $0.status = .completed }
            #expect(await store.beginHandoff("a")?.nativeSessionId == "n")
            #expect(await store.beginHandoff("a") == nil)
            #expect(await !store.send("hi", to: "a"))
            store.endHandoff("a")
            #expect(store.handedOffSessionIds.isEmpty)
        }
    }

    private func focusable(_ view: NSView) -> [NSView] {
        (view.acceptsFirstResponder ? [view] : []) + view.subviews.flatMap(focusable)
    }

    @Test("The keyboard never stays in a hidden terminal or an unfocused pane", .timeLimit(.minutes(1)))
    func movesKeyboard() async throws {
        try await withStore { store, _ in
            let database = try #require(store.database)
            try database.appendMessage(MessageRecord(
                sessionId: "b", role: "assistant", content: String(repeating: "Selectable words in the transcript. ", count: 60)
            ))
            let controller = open(store, "a")
            let window = try #require(controller.window), state = controller.splitState
            let first = state.focusedPaneId
            state.toggleShell()
            await waitUntil { window.firstResponder is TerminalView }
            state.toggleDiff()
            #expect(!state.registry.hasKeyboard(first))
            try await Task.sleep(for: .milliseconds(200))
            #expect(!(window.firstResponder is TerminalView))

            // Back in the shell, the focus moves by keyboard to the prompt of another pane and back.
            state.toggleShell()
            await waitUntil { window.firstResponder is TerminalView }
            state.splitFocused(axis: .horizontal)
            let second = state.focusedPaneId
            state.select("b")
            await waitUntil { state.registry.hasKeyboard(second) }
            state.focusPane(.left)
            #expect(state.focusedPaneId == first)
            await waitUntil { window.firstResponder is TerminalView }
            state.focusNextPane()
            #expect(state.focusedPaneId == second)
            await waitUntil { state.registry.hasKeyboard(second) }

            // Clicking the transcript of an unfocused pane keeps the keyboard, and so the selection, there.
            state.focusNextPane()
            await waitUntil { window.firstResponder is TerminalView }
            let pane = state.registry.view(for: second, splitState: state)
            // The text view that SwiftUI lays over selectable text; a click makes it first responder.
            let transcript = try #require(focusable(pane).first { !($0 is NSControl) && $0.frame.width > 300 })
            window.makeFirstResponder(transcript)
            #expect(state.focusedPaneId == second)
            try await Task.sleep(for: .milliseconds(200))
            #expect(window.firstResponder === transcript)
            controller.close()
        }
    }

    /// Updates the views before it returns, as the event loop does for a real key press.
    private func atOnce(_ change: () -> Void) {
        CATransaction.begin()
        change()
        CATransaction.commit()
    }

    @Test("The prompt field gets the keyboard however fast panes and modes change", .timeLimit(.minutes(1)))
    func keepsKeyboard() async throws {
        try await withStore { store, _ in
            let controller = open(store, "a")
            let window = try #require(controller.window), state = controller.splitState
            @MainActor func expectPrompt(_ paneId: UUID, _ comment: Comment) async throws {
                try await Task.sleep(for: .milliseconds(200))
                let focused = state.focusedPaneId, isTyping = window.firstResponder is NSTextView && state.registry.hasKeyboard(paneId)
                #expect(focused == paneId && isTyping, comment)
            }
            let first = state.focusedPaneId
            state.splitFocused(axis: .horizontal)
            let second = state.focusedPaneId
            try await expectPrompt(second, "split")
            atOnce { state.focusPane(.left) }
            try await expectPrompt(first, "left")
            atOnce { state.focusPane(.right) }
            try await expectPrompt(second, "right")
            atOnce { state.focusPane(.left); state.focusPane(.right) }
            try await expectPrompt(second, "there and back")
            atOnce { state.toggleDiff(); state.toggleDiff() }
            try await expectPrompt(second, "changes on and off")
            for paneId in [second, first] {
                atOnce { state.toggleZoomFocusedPane() }
                try await expectPrompt(paneId, "zoom")
                atOnce { state.toggleZoomFocusedPane() }
                try await expectPrompt(paneId, "end of zoom")
                atOnce { state.focusNextPane() }
            }
            // Another pane changing what it shows leaves the keyboard alone.
            try await expectPrompt(second, "next pane")
            let transcript = NSTextView()
            window.contentView?.addSubview(transcript)
            window.makeFirstResponder(transcript)
            atOnce { state.toggleDiff(first) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(window.firstResponder === transcript)
            transcript.removeFromSuperview()
            atOnce { state.toggleDiff(first); state.focusPane(.left); state.focusPane(.right) }
            // A shell that gets ready late does not pull the focus back.
            atOnce { state.toggleShell() }
            atOnce { state.focusPane(.left) }
            try await expectPrompt(first, "left the new shell")
            atOnce { state.focusPane(.right) }
            await waitUntil { window.firstResponder is TerminalView }
            atOnce { state.toggleShell() }
            state.closeTerminals(paneId: second, sessionId: "a")
            // The shell asks for the keyboard when it is ready, which is after it was hidden again.
            for delay in [0, 1, 5, 20] {
                atOnce { state.toggleShell() }
                try await Task.sleep(for: .milliseconds(delay))
                atOnce { state.toggleShell() }
                try await expectPrompt(second, "shell hidden after \(delay) ms")
                state.closeTerminals(paneId: second, sessionId: "a")
            }
            controller.close()
        }
    }

    @Test("Option+Tab reaches the menu while typing", .timeLimit(.minutes(1)))
    func optionTab() async throws {
        final class Target: NSObject {
            var count = 0
            @objc func hit() { count += 1 }
        }
        try await withStore { store, _ in
            let target = Target()
            let menu = NSMenu(), item = NSMenuItem(), submenu = NSMenu()
            submenu.autoenablesItems = false
            let next = submenu.addItem(withTitle: "Next", action: #selector(Target.hit), keyEquivalent: "\t")
            next.keyEquivalentModifierMask = .option
            next.target = target
            item.submenu = submenu
            menu.addItem(item)
            NSApp.mainMenu = menu
            defer { NSApp.mainMenu = nil }

            let controller = open(store, "a")
            let window = try #require(controller.window)
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 1, windowNumber: window.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
            ))
            await waitUntil { window.firstResponder is NSTextView }
            window.sendEvent(event)
            #expect(target.count == 1 && (store.drafts["a"] ?? "").isEmpty)
            controller.splitState.toggleShell()
            await waitUntil { window.firstResponder is TerminalView }
            window.sendEvent(event)
            #expect(target.count == 2)
            controller.close()
        }
    }

    @Test("Shortcuts only answer a request whose card is on screen", .timeLimit(.minutes(1)))
    func gatesApprovals() async throws {
        try await withStore { store, _ in
            try store.database?.upsertApproval(PendingApprovalRecord(
                id: "x", sessionId: "a", requestId: "r", toolName: "Bash", summary: "ls", rawPayloadJson: "{}"
            ))
            await waitUntil { store.snapshot.pendingApprovalsBySessionId["a"] != nil }
            let state = WindowSplitState(store: store, initialSessionId: "a")
            #expect(state.visibleApproval?.id == "x")
            state.toggleDiff()
            #expect(state.visibleApproval == nil)
            state.toggleDiff()
            state.toggleZoomFocusedPane()
            #expect(state.visibleApproval?.id == "x")
            state.select("b")
            #expect(state.visibleApproval == nil)
        }
    }

    @Test("Menu shortcuts work while a terminal has the keyboard", .timeLimit(.minutes(1)))
    func menuBeatsTerminal() async throws {
        final class Target: NSObject {
            var count = 0
            @objc func hit() { count += 1 }
        }
        try await withStore { store, _ in
            let target = Target()
            let menu = NSMenu(), item = NSMenuItem(), submenu = NSMenu()
            submenu.autoenablesItems = false
            submenu.addItem(withTitle: "Split", action: #selector(Target.hit), keyEquivalent: "d").target = target
            item.submenu = submenu
            menu.addItem(item)
            NSApp.mainMenu = menu
            defer { NSApp.mainMenu = nil }

            let controller = open(store, "a")
            controller.splitState.toggleShell()
            let terminal = { controller.splitState.terminals.values.first?.first?.state.attachedPlatformView }
            await waitUntil { terminal() != nil && controller.window?.firstResponder === terminal() }
            let window = try #require(controller.window)
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1, windowNumber: window.windowNumber,
                context: nil, characters: "d", charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2
            ))
            #expect(window.performKeyEquivalent(with: event))
            #expect(target.count == 1)
            controller.close()
        }
    }
}
