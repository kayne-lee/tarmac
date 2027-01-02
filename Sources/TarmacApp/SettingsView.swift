import SwiftUI
import TarmacCore

struct SettingsView: View {
    @Bindable var store: TarmacWorkspaceStore
    @State private var importMessage: String?

    var body: some View {
        Form {
            Section("New sessions") {
                Picker("Agent", selection: $store.settings.defaultProvider) {
                    ForEach(AgentProvider.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                EffortPicker(
                    store: store, provider: store.settings.defaultProvider,
                    model: store.settings[store.settings.defaultProvider].defaultModel, effort: $store.settings.defaultEffort
                )
                PermissionPicker(mode: $store.settings.defaultPermissionMode)
                Toggle("Work in an isolated worktree", isOn: $store.settings.usesWorktree)
            }
            ForEach(AgentProvider.allCases, id: \.self) { provider in
                Section(provider.title) { ProviderFields(store: store, provider: provider, settings: $store.settings[provider]) }
            }
            Section {
                Button("Copy from T3 Code", action: importFromT3)
            } footer: {
                Text(importMessage ?? "Takes over the provider paths, arguments and defaults you changed in T3 Code. Nothing in T3 Code is changed.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 680)
    }

    private func importFromT3() {
        do {
            var settings = store.settings
            try T3SettingsReader.merge(Data(contentsOf: T3SettingsReader.defaultURL), into: &settings)
            importMessage = settings == store.settings
                ? "Nothing to copy: T3 Code uses its defaults for everything Tarmac has a setting for."
                : "Copied from T3 Code."
            store.settings = settings
        } catch {
            importMessage = error.localizedDescription
        }
    }
}

private struct ProviderFields: View {
    let store: TarmacWorkspaceStore
    let provider: AgentProvider
    @Binding var settings: ProviderSettings

    var body: some View {
        Toggle("Enabled", isOn: $settings.isEnabled)
        if settings.isEnabled {
            ModelField(store: store, provider: provider, model: $settings.defaultModel)
            TextField("Binary path", text: $settings.binaryPath, prompt: Text(provider == .claude ? "claude" : "codex"))
            TextField(
                provider == .claude ? "CLAUDE_CONFIG_DIR path" : "CODEX_HOME path",
                text: $settings.homePath, prompt: Text(provider == .claude ? "~/.claude" : "~/.codex")
            )
            TextField(text: $settings.launchArguments, prompt: Text("None")) {
                Text("Launch arguments")
                Text("Permission flags here override the permissions of a session.").foregroundStyle(.secondary)
            }
            if provider == .claude {
                TextField("Auto-compact after (tokens)", value: $settings.autoCompactTokens, format: .number, prompt: Text("CLI default"))
                    .onSubmit {
                        // The range the CLI accepts; outside of it no session would start.
                        settings.autoCompactTokens = settings.autoCompactTokens.map { min(max($0, 100_000), 1_000_000) }
                    }
            } else {
                Text("Path and argument changes apply once no Codex session is open.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
