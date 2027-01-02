import SwiftUI
import TarmacCore

/// Transcript, pending approvals and prompt field of one session.
struct SessionView: View {
    let store: TarmacWorkspaceStore
    let session: SessionRecord
    /// Changes whenever the prompt field should have the keyboard. Nil while another pane has the focus or something covers the chat.
    let focusRequest: Int?
    /// False by the time something else in the pane, such as selected transcript text, has the keyboard.
    let needsKeyboard: () -> Bool

    @State private var messages: [MessageRecord] = []
    /// Kept here, as `approvals` may show the cards in another container once one is open.
    @State private var openApprovalId: String?
    @FocusState private var isComposerFocused: Bool

    private var isWorking: Bool {
        session.status == .running || session.status == .waitingApproval
    }

    var body: some View {
        VStack(spacing: 0) {
            transcript
            approvals
            if store.handedOffSessionIds.contains(session.id) {
                Text("This session is open in a terminal. End it there to continue here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else if session.status != .settled {
                composer
            }
        }
        .task(id: session.id) {
            if focusRequest != nil { isComposerFocused = true }
            guard let updates = store.database?.messageUpdates(sessionId: session.id) else { return }
            do {
                for try await latest in updates { messages = latest }
            } catch {
                store.report(error)
            }
        }
        .onChange(of: session.id) { messages = [] }
        .onChange(of: focusRequest) { if focusRequest != nil { takeKeyboard() } }
    }

    /// Never sets `isComposerFocused` to false: SwiftUI then takes the keyboard from whichever pane just got it.
    private func takeKeyboard() {
        guard needsKeyboard() else { return }
        isComposerFocused = true
        // The same update may still move this pane into the window, or end the focus of another one.
        Task { if needsKeyboard() { isComposerFocused = true } }
    }

    private var draft: String {
        get { store.drafts[session.id] ?? "" }
        nonmutating set { store.drafts[session.id] = newValue }
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(messages, id: \.id) { MessageRow(role: $0.role, text: $0.content, receipt: SavingsReceipt(for: $0)) }
                if let live = store.liveText[session.id], !live.isEmpty {
                    MessageRow(role: "assistant", text: live, isLive: true)
                } else if session.status == .running {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
    }

    @ViewBuilder
    private var approvals: some View {
        let pending = store.snapshot.pendingApprovalsBySessionId[session.id] ?? []
        if !pending.isEmpty {
            let cards = VStack(alignment: .leading, spacing: 8) {
                ForEach(pending, id: \.id) { approval in
                    InlineApprovalCard(
                        approval: approval,
                        showsShortcuts: approval.id == pending.first?.id,
                        isOpen: Binding(
                            get: { openApprovalId == approval.id },
                            set: { openApprovalId = $0 ? approval.id : nil }
                        )
                    ) { allow in store.resolveApproval(approval, allow: allow) }
                }
            }
            .padding([.horizontal, .top], 12)
            // The first card, the one the shortcuts answer, stays at the top when there is no room for all.
            ViewThatFits(in: .vertical) {
                cards
                ScrollView { cards }
            }
            .layoutPriority(1) // What the shortcuts allow must be readable, so the transcript gives way.
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message \(session.provider.rawValue)", text: Binding(get: { draft }, set: { draft = $0 }), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...8)
                .focused($isComposerFocused)
                .onSubmit(send)
            if isWorking {
                Button("Stop") { store.interrupt(session) }
            } else {
                Button("Send", action: send)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
    }

    private func send() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isWorking, !store.sendingSessionIds.contains(session.id) else { return }
        draft = ""
        Task {
            // Give the text back when it could not be sent.
            if await !store.send(prompt, to: session.id), draft.isEmpty { draft = prompt }
        }
    }
}

private struct MessageRow: View {
    let role: String
    let text: String
    /// Parsing the whole reply again for every new word would get slower and slower.
    var isLive = false
    var receipt: SavingsReceipt?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(role.capitalized)
                .font(.caption.bold())
                .foregroundStyle(role == "system" ? .red : .secondary)
            Text(isLive ? AttributedString(text) : markdown)
                .textSelection(.enabled)
            if let receipt {
                Text(caption(receipt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("Estimated from API list prices. On a subscription this is quota value, not money.")
            }
        }
    }

    private func caption(_ receipt: SavingsReceipt) -> String {
        func usd(_ value: Double) -> String { value.formatted(.currency(code: "USD").precision(.fractionLength(3))) }
        let saved = receipt.savedUsd
        return "≈ \(usd(receipt.actualUsd)) API value"
            + (abs(saved) < 0.0005 ? "" : " • \(usd(abs(saved))) \(saved > 0 ? "less" : "more") than Opus 5.5")
            + (receipt.coldWritePenaltyUsd < 0.0005 ? "" : " • includes \(usd(receipt.coldWritePenaltyUsd)) for the model switch")
    }

    private var markdown: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
