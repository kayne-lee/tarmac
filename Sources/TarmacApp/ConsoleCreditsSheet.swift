import SwiftUI
import TarmacCore

/// Opt-in for the monthly Console API credit. The key goes straight to the Keychain.
struct ConsoleCreditsSheet: View {
    let store: TarmacWorkspaceStore

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Text("Claude Max includes $100 of Console API credit a month, which expires unused. Sessions you mark for it run headless with your Console API key instead of your subscription.")
            LabeledContent("Spent by Tarmac this month") {
                Text(((try? store.database?.consoleSpendUsd()) ?? 0).formatted(.currency(code: "USD")))
            }
            Text("Tarmac refuses new prompts at $100. It cannot see what other tools spend with the key, and a running turn can go over, so also set a spend limit in the Console.")
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField(store.hasConsoleCredits ? "Replace API key" : "API key", text: $key)
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            if store.hasConsoleCredits {
                ToolbarItem(placement: .destructiveAction) { Button("Remove Key", role: .destructive) { save("") } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save(trimmedKey) }.disabled(trimmedKey.isEmpty)
            }
        }
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save(_ key: String) {
        do {
            try store.setConsoleKey(key)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
