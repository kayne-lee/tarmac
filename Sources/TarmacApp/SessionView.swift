import SwiftUI
import TarmacCore

/// Transcript, pending approvals and prompt field of one session.
struct SessionView: View {
    let store: TarmacWorkspaceStore
    let session: SessionRecord

    @State private var messages: [MessageRecord] = []
    @FocusState private var isComposerFocused: Bool

    private var isWorking: Bool {
        session.status == .running || session.status == .waitingApproval
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
            approvals
            if session.status != .settled { composer }
        }
        .task(id: session.id) {
            messages = []
            isComposerFocused = true
            guard let updates = store.database?.messageUpdates(sessionId: session.id) else { return }
            do {
                for try await latest in updates { messages = latest }
            } catch {
                store.report(error)
            }
        }
    }

    private var draft: String {
        get { store.drafts[session.id] ?? "" }
        nonmutating set { store.drafts[session.id] = newValue }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).font(.headline).lineLimit(1)
                Text([
                    session.provider.rawValue,
                    session.model.isEmpty ? "default model" : session.model,
                    "effort: \(session.effortLevel)"
                ].joined(separator: " • "))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if session.status != .settled {
                Button("Settle") { store.settle(session) }
                    .help("End the agent, remove its worktree and move the session to Done. The branch is kept.")
            }
        }
        .padding(12)
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(messages, id: \.id) { MessageRow(role: $0.role, text: $0.content) }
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
            VStack(alignment: .leading, spacing: 8) {
                ForEach(pending, id: \.id) { approval in
                    InlineApprovalCard(approval: approval, showsShortcuts: approval.id == pending.first?.id) { allow in
                        store.resolveApproval(approval, allow: allow)
                    }
                }
            }
            .padding([.horizontal, .top], 12)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(role.capitalized)
                .font(.caption.bold())
                .foregroundStyle(role == "system" ? .red : .secondary)
            Text(isLive ? AttributedString(text) : markdown)
                .textSelection(.enabled)
        }
    }

    private var markdown: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
