import SwiftUI
import TarmacCore

struct NewSessionSheet: View {
    let store: TarmacWorkspaceStore
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var projects: [ProjectRecord] = []
    @State private var projectId: String?
    @State private var prompt = ""
    @State private var provider: AgentProvider
    @State private var model: String
    @State private var effort: String
    @State private var permissionMode: PermissionMode
    @State private var usesWorktree: Bool
    @State private var usesConsoleCredits = false
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(store: TarmacWorkspaceStore, onCreated: @escaping (String) -> Void) {
        self.store = store
        self.onCreated = onCreated
        let settings = store.settings
        let provider = settings[settings.defaultProvider].isEnabled
            ? settings.defaultProvider : settings.enabledProviders.first ?? settings.defaultProvider
        _provider = State(initialValue: provider)
        _model = State(initialValue: settings[provider].defaultModel)
        _effort = State(initialValue: settings.defaultEffort)
        _permissionMode = State(initialValue: settings.defaultPermissionMode)
        _usesWorktree = State(initialValue: settings.usesWorktree)
    }

    var body: some View {
        Form {
            HStack {
                Picker("Project", selection: $projectId) {
                    if projectId == nil { Text("Choose a folder").tag(String?.none) }
                    ForEach(projects, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                }
                Button("Open Folder…", action: openFolder)
            }
            TextField("Task", text: $prompt, axis: .vertical)
                .lineLimit(4...10)
            Picker("Agent", selection: $provider) {
                ForEach(store.settings.enabledProviders, id: \.self) { Text($0.title).tag($0) }
            }
            .onChange(of: provider) { model = store.settings[provider].defaultModel }
            ModelField(store: store, provider: provider, model: $model)
            EffortPicker(store: store, provider: provider, model: model, effort: $effort)
            PermissionPicker(mode: $permissionMode)
            Toggle("Work in an isolated worktree", isOn: $usesWorktree)
            if provider == .claude, store.hasConsoleCredits {
                Toggle("Bill to Console credits instead of the subscription", isOn: $usesConsoleCredits)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .disabled(isCreating)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(isCreating)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isCreating ? "Starting…" : "Start", action: create)
                    .disabled(isCreating || projectId == nil || task.isEmpty || store.settings.enabledProviders.isEmpty)
            }
        }
        .interactiveDismissDisabled(isCreating)
        .onAppear { reloadProjects(selecting: nil) }
    }

    private var task: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func reloadProjects(selecting id: String?) {
        projects = (try? store.database?.fetchProjects()) ?? []
        projectId = id ?? projects.first?.id
    }

    private func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        do {
            reloadProjects(selecting: try store.workflow?.openProject(at: path).id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func create() {
        guard let project = projects.first(where: { $0.id == projectId }), let workflow = store.workflow else { return }
        isCreating = true
        errorMessage = nil
        Task {
            defer { isCreating = false }
            do {
                let session = try await workflow.createSession(
                    in: project,
                    title: String(task.prefix { !$0.isNewline }.prefix(60)),
                    provider: provider,
                    model: model.trimmingCharacters(in: .whitespaces),
                    effortLevel: effort,
                    permissionMode: permissionMode,
                    usesWorktree: usesWorktree,
                    usesConsoleCredits: usesConsoleCredits
                )
                onCreated(session.id)
                dismiss()
                // Launching can fail, for example without the CLI. Keep the text for another try.
                if await !store.send(task, to: session.id) { store.drafts[session.id] = task }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
