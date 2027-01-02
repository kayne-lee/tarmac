import SwiftUI
import TarmacCore

struct AttentionInboxView: View {
    let store: TarmacWorkspaceStore
    let splitState: WindowSplitState

    var body: some View {
        List(selection: Binding(get: { splitState.selectedSessionId }, set: { splitState.select($0) })) {
            bucketSection(
                title: "Needs You",
                systemImage: "exclamationmark.circle.fill",
                tint: .orange,
                sessions: store.snapshot.needsYou,
                emptyText: "No pending approvals"
            )

            bucketSection(
                title: "Ready to Review",
                systemImage: "checkmark.seal.fill",
                tint: .blue,
                sessions: store.snapshot.readyToReview,
                emptyText: "No diffs awaiting review"
            )

            bucketSection(
                title: "Working",
                systemImage: "bolt.fill",
                tint: .green,
                sessions: store.snapshot.working,
                emptyText: "0 active agents"
            )

            bucketSection(
                title: "Done",
                systemImage: "tray.full",
                tint: .secondary,
                sessions: store.snapshot.done,
                emptyText: "No recent sessions"
            )
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button {
                    splitState.jumpToNextAttentionSession()
                } label: {
                    Label("Next Blocked", systemImage: "arrow.uturn.right")
                    Spacer()
                    Text("⌘⇧U")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(store.snapshot.actionableSessions.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    @ViewBuilder
    private func bucketSection(
        title: String,
        systemImage: String,
        tint: Color,
        sessions: [SessionRecord],
        emptyText: String
    ) -> some View {
        Section {
            if sessions.isEmpty {
                Text(emptyText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(sessions, id: \.id) { session in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(tint)
                                .frame(width: 7, height: 7)
                            Text(session.title)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text(session.provider.rawValue.uppercased())
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }

                        if let approvals = store.snapshot.pendingApprovalsBySessionId[session.id],
                           !approvals.isEmpty
                        {
                            ForEach(approvals, id: \.id) { approval in
                                InlineApprovalCard(approval: approval) { allow in
                                    store.resolveApproval(approval, allow: allow)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(session.id)
                }
            }
        } header: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
                Text(title)
                Spacer()
                if !sessions.isEmpty {
                    Text("\(sessions.count)")
                        .font(.caption2.monospacedDigit().bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(tint.opacity(0.18), in: Capsule())
                }
            }
        }
    }
}

struct InlineApprovalCard: View {
    let approval: PendingApprovalRecord
    var showsShortcuts = false
    var isOpen = Binding.constant(false)
    let onResolve: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(approval.summary)
                .font(.caption.monospaced())
                .lineLimit(showsShortcuts ? 12 : 2)
                .fixedSize(horizontal: false, vertical: true)
                .help(approval.summary)

            if showsShortcuts {
                DisclosureGroup("Full request", isExpanded: isOpen) {
                    ScrollView {
                        Text(approval.rawPayloadJson)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                }
                .font(.caption)
            }

            HStack(spacing: 8) {
                Button(showsShortcuts ? "Allow ⌘Y" : "Allow") {
                    onResolve(true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.green)

                Button(showsShortcuts ? "Deny ⇧⌘Y" : "Deny") {
                    onResolve(false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.red)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}
