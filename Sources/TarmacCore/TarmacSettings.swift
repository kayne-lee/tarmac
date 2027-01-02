import Foundation
import GRDB

/// What an agent may do without asking. Raw values, names and meaning are the ones T3 Code uses.
public enum PermissionMode: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case supervised = "approval-required"
    case autoAcceptEdits = "auto-accept-edits"
    case auto
    case fullAccess = "full-access"

    public var title: String {
        switch self {
        case .supervised: return "Supervised"
        case .autoAcceptEdits: return "Auto-accept edits"
        case .auto: return "Auto"
        case .fullAccess: return "Full access"
        }
    }

    public var explanation: String {
        switch self {
        case .supervised: return "Asks before it changes files or runs commands"
        case .autoAcceptEdits: return "Edits files in the project without asking"
        case .auto: return "The provider decides which actions are safe and asks about the rest"
        case .fullAccess: return "Never asks. It can change or delete anything you can, also outside the project"
        }
    }

    var claudeMode: String {
        switch self {
        case .supervised: return "default"
        case .autoAcceptEdits: return "acceptEdits"
        case .auto: return "auto"
        case .fullAccess: return "bypassPermissions"
        }
    }

    var codexPolicy: (sandbox: String, approvals: String, reviewer: String) {
        switch self {
        case .supervised: return ("read-only", "untrusted", "user")
        case .autoAcceptEdits: return ("workspace-write", "on-request", "user")
        case .auto: return ("workspace-write", "on-request", "auto_review")
        case .fullAccess: return ("danger-full-access", "never", "user")
        }
    }
}

/// How Tarmac starts one provider's CLI. Empty values leave the choice to the CLI.
public struct ProviderSettings: Codable, Sendable, Equatable {
    public var isEnabled = true
    public var binaryPath = ""
    /// `CLAUDE_CONFIG_DIR` or `CODEX_HOME`.
    public var homePath = ""
    public var launchArguments = ""
    public var defaultModel = ""
    /// Claude only: compact after this many tokens.
    public var autoCompactTokens: Int?

    public init() {}

    /// Nil outside the range the CLI accepts, where it would refuse to start.
    var validAutoCompactTokens: Int? {
        autoCompactTokens.flatMap { (100_000...1_000_000).contains($0) ? $0 : nil }
    }

    var executable: String? { Self.expanded(binaryPath) }
    var home: String? { Self.expanded(homePath) }

    private static func expanded(_ path: String) -> String? {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : (path as NSString).expandingTildeInPath
    }

    /// Splits like a shell does for quotes and backslashes, without expanding anything.
    var launchArgumentList: [String] {
        var arguments: [String] = []
        var current: String?
        var quote: Character?
        var isEscaped = false
        for character in launchArguments {
            if isEscaped {
                current = (current ?? "") + String(character)
                isEscaped = false
            } else if character == "\\", quote != "'" {
                isEscaped = true
            } else if character == quote {
                quote = nil
            } else if quote == nil, character == "\"" || character == "'" {
                quote = character
                current = current ?? ""
            } else if quote == nil, character.isWhitespace {
                if let argument = current { arguments.append(argument) }
                current = nil
            } else {
                current = (current ?? "") + String(character)
            }
        }
        return arguments + (current.map { [$0] } ?? [])
    }
}

/// The user's choices. Kept as one JSON value in the user defaults.
public struct TarmacSettings: Codable, Sendable, Equatable {
    public var claude = ProviderSettings()
    public var codex = ProviderSettings()
    public var defaultProvider = AgentProvider.claude
    public var defaultEffort = "medium"
    /// T3 Code starts with full access. Tarmac only does when the user picks it.
    public var defaultPermissionMode = PermissionMode.supervised
    public var usesWorktree = true

    public init() {}

    public subscript(provider: AgentProvider) -> ProviderSettings {
        get { provider == .claude ? claude : codex }
        set { if provider == .claude { claude = newValue } else { codex = newValue } }
    }

    public var enabledProviders: [AgentProvider] { AgentProvider.allCases.filter { self[$0].isEnabled } }

    private static let key = "settings"

    public static func load(from defaults: UserDefaults = .standard) -> TarmacSettings {
        // Laid over the defaults, so settings that a newer version adds do not reset the saved ones.
        func object(_ data: Data?) -> [String: Any] {
            data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        }
        let merged = object(try? JSONEncoder().encode(TarmacSettings())).merging(object(defaults.data(forKey: key))) { old, new in
            guard let old = old as? [String: Any], let new = new as? [String: Any] else { return new }
            return old.merging(new) { $1 }
        }
        return (try? JSONDecoder().decode(TarmacSettings.self, from: JSONSerialization.data(withJSONObject: merged))) ?? TarmacSettings()
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

public struct AgentModel: Sendable, Equatable, Identifiable {
    public static let efforts = ["low", "medium", "high", "xhigh", "max"]

    public let id: String
    public let name: String
    public var efforts = AgentModel.efforts

    /// The models T3 Code lists for Claude. Codex reports its own list, which depends on the account.
    // shortcut: fixed list, extend it when a model comes out. Other models can be typed by name meanwhile.
    public static let claude: [AgentModel] = [
        AgentModel(id: "claude-fable-5-2", name: "Claude Fable 5.2"),
        AgentModel(id: "claude-opus-5-6", name: "Claude Opus 5.6"),
        AgentModel(id: "claude-opus-5-5", name: "Claude Opus 5.5"),
        AgentModel(id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6"),
        AgentModel(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"),
        AgentModel(id: "claude-haiku-5-5", name: "Claude Haiku 5.5")
    ]

    public static func effortTitle(_ effort: String) -> String {
        effort == "xhigh" ? "Extra High" : effort.capitalized
    }
}

/// Takes over what T3 Code's `settings.json` says about the providers Tarmac can run. Only reads.
public enum T3SettingsReader {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/settings.json")
    }

    /// T3 Code only writes what differs from its defaults, so a missing value changes nothing here.
    public static func merge(_ data: Data, into settings: inout TarmacSettings) throws {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let instances = root["providerInstances"] as? [String: [String: Any]] ?? [:]
        func provider(ofInstance id: String?) -> AgentProvider? {
            guard let id else { return nil }
            switch instances[id]?["driver"] as? String ?? id {
            case "claudeAgent": return .claude
            case "codex": return .codex
            default: return nil
            }
        }
        // The default instance has the driver's own name; others are further accounts.
        for id in ["claudeAgent", "codex"] {
            guard let instance = instances[id], let provider = provider(ofInstance: id) else { continue }
            if let isEnabled = instance["enabled"] as? Bool { settings[provider].isEnabled = isEnabled }
            let config = instance["config"] as? [String: Any] ?? [:]
            if let path = config["binaryPath"] as? String { settings[provider].binaryPath = path }
            if let path = config["homePath"] as? String { settings[provider].homePath = path }
            if let arguments = config["launchArgs"] as? String { settings[provider].launchArguments = arguments }
            if let window = config["autoCompactWindow"] as? String { settings[provider].autoCompactTokens = Int(window) }
        }
        if let selection = root["defaultModelSelection"] as? [String: Any],
           let provider = provider(ofInstance: selection["instanceId"] as? String ?? selection["provider"] as? String)
        {
            settings.defaultProvider = provider
            if let model = selection["model"] as? String { settings[provider].defaultModel = model }
            let options = selection["options"] as? [[String: Any]] ?? []
            let effort = options.first { ["effort", "reasoningEffort"].contains($0["id"] as? String) }?["value"] as? String
            if let effort, AgentModel.efforts.contains(effort) { settings.defaultEffort = effort }
        }
        if let mode = (root["defaultRuntimeMode"] as? String).flatMap(PermissionMode.init) { settings.defaultPermissionMode = mode }
        if let mode = root["defaultThreadEnvMode"] as? String { settings.usesWorktree = mode == "worktree" }
    }
}
