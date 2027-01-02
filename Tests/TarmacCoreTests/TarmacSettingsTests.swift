import Foundation
import Testing
@testable import TarmacCore

@Suite("TarmacSettings")
struct TarmacSettingsTests {
    private func request(_ mode: PermissionMode, isReadOnly: Bool = false) -> LaunchSessionRequest {
        LaunchSessionRequest(
            sessionId: "s", projectId: "p", workingDirectory: "/tmp", provider: .claude, model: "",
            isReadOnly: isReadOnly, permissionMode: mode
        )
    }

    @Test("Splits launch arguments like a shell")
    func splitsArguments() {
        func split(_ text: String) -> [String] {
            var settings = ProviderSettings()
            settings.launchArguments = text
            return settings.launchArgumentList
        }
        #expect(split("") == [])
        #expect(split("  --chrome\n --name 'a b' ") == ["--chrome", "--name", "a b"])
        #expect(split(#"--x="1 2" a\ b '' "it's" '\n'"#) == ["--x=1 2", "a b", "", "it's", #"\n"#])
    }

    @Test("Saved settings survive, also when a newer version adds more")
    func loadsSettings() throws {
        let name = "tarmac-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(TarmacSettings.load(from: defaults) == TarmacSettings())
        defaults.set(Data(#"{"claude":{"binaryPath":"/x"},"defaultEffort":"max"}"#.utf8), forKey: "settings")
        var settings = TarmacSettings.load(from: defaults)
        #expect(settings.claude.binaryPath == "/x" && settings.claude.isEnabled && settings.defaultEffort == "max")
        settings.codex.isEnabled = false
        settings.claude.autoCompactTokens = 300_000
        settings.save(to: defaults)
        #expect(TarmacSettings.load(from: defaults) == settings)
        #expect(settings.enabledProviders == [.claude])
    }

    @Test("Takes over only what T3 Code says about providers Tarmac runs")
    func readsT3Settings() throws {
        var settings = TarmacSettings()
        try T3SettingsReader.merge(Data(#"{"providerInstances":{"cursor":{"driver":"cursor","enabled":true}}}"#.utf8), into: &settings)
        #expect(settings == TarmacSettings())
        try T3SettingsReader.merge(Data(#"""
        {"providerInstances":{
            "claudeAgent":{"driver":"claudeAgent","config":{"binaryPath":"~/bin/claude","launchArgs":"--chrome","autoCompactWindow":"300000"}},
            "work":{"driver":"claudeAgent","config":{"homePath":"/work"}},
            "codex":{"driver":"codex","enabled":false}},
         "defaultModelSelection":{"instanceId":"work","model":"claude-opus-5-6","options":[{"id":"effort","value":"xhigh"}]},
         "defaultRuntimeMode":"auto-accept-edits","defaultThreadEnvMode":"local"}
        """#.utf8), into: &settings)
        #expect(settings.claude.binaryPath == "~/bin/claude" && settings.claude.launchArguments == "--chrome")
        #expect(settings.claude.autoCompactTokens == 300_000 && settings.claude.homePath.isEmpty && !settings.codex.isEnabled)
        #expect(settings.defaultProvider == .claude && settings.claude.defaultModel == "claude-opus-5-6")
        #expect(settings.defaultEffort == "xhigh" && settings.defaultPermissionMode == .autoAcceptEdits && !settings.usesWorktree)
        #expect(throws: (any Error).self) { try T3SettingsReader.merge(Data("{".utf8), into: &settings) }
    }

    @Test("Claude gets the permission mode, and a reviewer stays restricted whatever the settings say")
    func claudeArguments() throws {
        var settings = ProviderSettings()
        settings.launchArguments = "--dangerously-skip-permissions"
        settings.autoCompactTokens = 300_000
        settings.homePath = "~/claude-work"
        func mode(_ arguments: [String]) throws -> String {
            arguments[try #require(arguments.firstIndex(of: "--permission-mode")) + 1]
        }
        let modes = try PermissionMode.allCases.map { try mode(ClaudeLaunchBuilder.arguments(for: request($0))) }
        #expect(modes == ["default", "acceptEdits", "auto", "bypassPermissions"])
        let arguments = ClaudeLaunchBuilder.arguments(for: request(.auto), settings: settings)
        #expect(arguments.first == "--dangerously-skip-permissions" && arguments.contains("300000"))
        let reviewer = ClaudeLaunchBuilder.arguments(for: request(.fullAccess, isReadOnly: true), settings: settings)
        #expect(!reviewer.contains("--dangerously-skip-permissions"))
        #expect(try mode(reviewer) == "default")
        let environment = ClaudeLaunchBuilder.environment(base: [:], request: request(.auto), settings: settings)
        #expect(environment["CLAUDE_CONFIG_DIR"] == NSHomeDirectory() + "/claude-work")
        settings.autoCompactTokens = 5
        #expect(!ClaudeLaunchBuilder.arguments(for: request(.auto), settings: settings).contains("--autocompact"))
    }

    @Test("Codex gets the policy T3 Code uses for each mode, and a reviewer stays read-only")
    func codexPolicies() throws {
        func policy(_ mode: PermissionMode, isReadOnly: Bool = false) throws -> [String?] {
            for data in [
                try CodexRpcCodec.encodeThreadStart(id: "1", cwd: "/", model: "", isReadOnly: isReadOnly, permissionMode: mode),
                try CodexRpcCodec.encodeThreadResume(id: "1", threadId: "t", cwd: "/", model: "", isReadOnly: isReadOnly, permissionMode: mode)
            ] {
                let params = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["params"] as? [String: Any])
                let found = ["sandbox", "approvalPolicy", "approvalsReviewer"].map { params[$0] as? String }
                if params["threadId"] != nil { return found }
            }
            return []
        }
        #expect(try policy(.supervised) == ["read-only", "untrusted", "user"])
        #expect(try policy(.autoAcceptEdits) == ["workspace-write", "on-request", "user"])
        #expect(try policy(.auto) == ["workspace-write", "on-request", "auto_review"])
        #expect(try policy(.fullAccess) == ["danger-full-access", "never", "user"])
        #expect(try policy(.fullAccess, isReadOnly: true) == ["read-only", "never", nil])
    }

    @Test("A provider that is turned off starts nothing")
    func refusesDisabledProvider() async {
        let supervisor = LocalSessionSupervisor(settings: {
            var settings = TarmacSettings()
            settings.claude.isEnabled = false
            return settings
        })
        await #expect(throws: SessionWorkflowError.providerDisabled(.claude)) { try await supervisor.launch(request(.auto)) }
    }
}
