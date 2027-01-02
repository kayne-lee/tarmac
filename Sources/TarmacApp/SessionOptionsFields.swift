import SwiftUI
import TarmacCore

/// Model, effort and permission pickers, shared by new sessions, model switches and the defaults.
struct ModelField: View {
    let store: TarmacWorkspaceStore
    let provider: AgentProvider
    @Binding var model: String

    var body: some View {
        let models = store.models(for: provider)
        LabeledContent("Model") {
            HStack {
                Picker("Model", selection: $model) {
                    Text("CLI default").tag("")
                    ForEach(models) { Text($0.name).tag($0.id) }
                    if !model.isEmpty, !models.contains(where: { $0.id == model }) { Text(model).tag(model) }
                }
                .labelsHidden()
                TextField("Model name", text: $model, prompt: Text("or any model name"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
        }
        .task(id: provider) { await store.loadModels(for: provider) }
    }
}

struct EffortPicker: View {
    let store: TarmacWorkspaceStore
    let provider: AgentProvider
    let model: String
    @Binding var effort: String

    var body: some View {
        let known = store.models(for: provider).first { $0.id == model }?.efforts ?? AgentModel.efforts
        Picker("Effort", selection: $effort) {
            // Keep the chosen one visible when this model does not list it.
            ForEach(known.contains(effort) ? known : [effort] + known, id: \.self) {
                Text(AgentModel.effortTitle($0)).tag($0)
            }
        }
    }
}

struct PermissionPicker: View {
    @Binding var mode: PermissionMode

    var body: some View {
        Picker(selection: $mode) {
            ForEach(PermissionMode.allCases, id: \.self) { Text($0.title).tag($0) }
        } label: {
            Text("Permissions")
            Text(mode.explanation).foregroundStyle(mode == .fullAccess ? .orange : .secondary)
        }
    }
}

extension AgentProvider {
    var title: String { self == .claude ? "Claude Code" : "Codex" }
}
