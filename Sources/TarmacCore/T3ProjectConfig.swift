import Foundation

/// Compatible subset of T3 Code's `<repo>/t3.json` so existing T3 projects work
/// out of the box in Tarmac without duplicating configuration.
public struct T3ProjectConfig: Codable, Sendable, Equatable {
    public struct Script: Codable, Sendable, Equatable {
        public var id: String?
        public var name: String
        public var command: String
        public var icon: String?
        public var runOnWorktreeCreate: Bool?
        public var runOnSettle: Bool?
        public var stopOnSettle: Bool?
        public var async: Bool?
        public var previewUrl: String?

        public init(
            id: String? = nil,
            name: String,
            command: String,
            icon: String? = nil,
            runOnWorktreeCreate: Bool? = nil,
            runOnSettle: Bool? = nil,
            stopOnSettle: Bool? = nil,
            async: Bool? = nil,
            previewUrl: String? = nil
        ) {
            self.id = id
            self.name = name
            self.command = command
            self.icon = icon
            self.runOnWorktreeCreate = runOnWorktreeCreate
            self.runOnSettle = runOnSettle
            self.stopOnSettle = stopOnSettle
            self.async = async
            self.previewUrl = previewUrl
        }
    }

    public var scripts: [Script]

    public init(scripts: [Script] = []) {
        self.scripts = scripts
    }

    public var worktreeCreateScripts: [Script] {
        scripts.filter { $0.runOnWorktreeCreate == true }
    }

    public var settleScripts: [Script] {
        scripts.filter { $0.runOnSettle == true }
    }

    public static func load(fromRepoRoot rootPath: String) throws -> T3ProjectConfig? {
        let configURL = URL(fileURLWithPath: rootPath).appendingPathComponent("t3.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: configURL)
        return try JSONDecoder().decode(T3ProjectConfig.self, from: data)
    }
}
