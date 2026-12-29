import SwiftUI
import TarmacCore

/// Changes the model of a session, or carries its plan into a fresh one.
struct SwitchModelSheet: View {
    let store: TarmacWorkspaceStore
    let session: SessionRecord

    @Environment(\.dismiss) private var dismiss
    @State private var provider: AgentProvider
    @State private var model: String
    @State private var effort: String
    @State private var usesConsoleCredits = false

    init(store: TarmacWorkspaceStore, session: SessionRecord) {
        self.store = store
        self.session = session
        _provider = State(initialValue: session.provider)
        _model = State(initialValue: session.model)
        _effort = State(initialValue: session.effortLevel)
    }

    private var trimmedModel: String { model.trimmingCharacters(in: .whitespaces) }

    private var warning: CacheBustWarning? {
        provider == session.provider
            ? QuotaPolicyEngine.switchWarning(for: session, model: trimmedModel, effort: effort) : nil
    }

    var body: some View {
        Form {
            Picker("Agent", selection: $provider) {
                Text("Claude Code").tag(AgentProvider.claude)
                Text("Codex").tag(AgentProvider.codex)
            }
            .onChange(of: provider) { model = provider == session.provider ? session.model : "" }
            TextField("Model", text: $model, prompt: Text("CLI default"))
            Picker("Effort", selection: $effort) {
                ForEach(["low", "medium", "high"], id: \.self) { Text($0.capitalized).tag($0) }
            }
            if provider == .claude, store.hasConsoleCredits {
                Toggle("Bill the fresh session to Console credits", isOn: $usesConsoleCredits)
            }
            if let warning {
                Label(
                    "Switching here discards a warm cache: \(warning.contextTokens.formatted()) tokens must be read again"
                        + (warning.coldWriteUsd.map { ", worth about \($0.formatted(.currency(code: "USD"))) at API prices" } ?? "")
                        + ". A fresh session starts from a short handoff instead.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
            }
            Text("A fresh session gets a handoff that this agent writes first, and works in the same directory.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .automatic) {
                Button(warning == nil ? "Switch Here" : "Switch Anyway") {
                    store.switchModel(session.id, model: trimmedModel, effort: effort)
                    dismiss()
                }
                .disabled(provider != session.provider || (trimmedModel == session.model && effort == session.effortLevel))
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Execute in Fresh Session") {
                    store.execute(session.id, with: ExecutionTarget(
                        provider: provider, model: trimmedModel, effort: effort, usesConsoleCredits: usesConsoleCredits
                    ))
                    dismiss()
                }
            }
        }
    }
}
