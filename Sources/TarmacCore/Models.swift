import Foundation
import GRDB

public enum AgentProvider: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case claude
    case codex

    public var opposite: AgentProvider { self == .claude ? .codex : .claude }
}

public enum AttentionBucket: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case needsYou = "needs_you"
    case readyToReview = "ready_to_review"
    case working = "working"
    case done = "done"

    public var sortRank: Int {
        switch self {
        case .needsYou: return 0
        case .readyToReview: return 1
        case .working: return 2
        case .done: return 3
        }
    }
}

public enum SessionStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case idle
    case running
    case waitingApproval = "waiting_approval"
    case completed
    case failed
    case settled
}

public enum ApprovalStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case pending
    case allowed
    case denied
    case cancelled
}

public struct ProjectRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "projects"

    public var id: String
    public var name: String
    public var rootPath: String
    public var defaultBranch: String
    /// Scripts imported from T3 Code. The repo's own `t3.json` takes precedence.
    public var scripts: [T3ProjectConfig.Script]?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        rootPath: String,
        defaultBranch: String = "main",
        scripts: [T3ProjectConfig.Script]? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.defaultBranch = defaultBranch
        self.scripts = scripts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct WorktreeRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "worktrees"

    public var id: String
    public var projectId: String
    public var slug: String
    public var branchName: String
    public var path: String
    public var portBase: Int
    public var createdAt: Date
    public var settledAt: Date?

    public init(
        id: String = UUID().uuidString,
        projectId: String,
        slug: String,
        branchName: String,
        path: String,
        portBase: Int,
        createdAt: Date = Date(),
        settledAt: Date? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.slug = slug
        self.branchName = branchName
        self.path = path
        self.portBase = portBase
        self.createdAt = createdAt
        self.settledAt = settledAt
    }
}

/// A process group Tarmac started inside a worktree. `leaderStartedAt` guards against pid reuse.
public struct ProcessGroupRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "process_groups"

    public var pgid: Int32
    public var worktreeId: String
    public var leaderStartedAt: Double
    public var command: String
}

public struct SessionRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "sessions"

    public var id: String
    public var projectId: String
    public var worktreeId: String?
    public var title: String
    public var provider: AgentProvider
    public var model: String
    public var effortLevel: String
    public var nativeSessionId: String?
    public var status: SessionStatus
    public var attentionBucket: AttentionBucket
    public var usesApiCreditOverflow: Bool
    /// Prompt size of the latest model request. 0 when unknown.
    public var contextTokens: Int
    /// The CLI's own running cost total, which it restores on resume. Nil when unknown.
    public var nativeCostUsd: Double?
    /// The agent may read files but not change them.
    public var isReadOnly: Bool
    public var permissionMode: PermissionMode
    /// Context that a model or effort switch made the next turn write to the cache again.
    public var coldTokens: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        projectId: String,
        worktreeId: String? = nil,
        title: String,
        provider: AgentProvider,
        model: String,
        effortLevel: String = "medium",
        nativeSessionId: String? = nil,
        status: SessionStatus = .idle,
        attentionBucket: AttentionBucket = .done,
        usesApiCreditOverflow: Bool = false,
        contextTokens: Int = 0,
        nativeCostUsd: Double? = nil,
        isReadOnly: Bool = false,
        permissionMode: PermissionMode = .supervised,
        coldTokens: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectId = projectId
        self.worktreeId = worktreeId
        self.title = title
        self.provider = provider
        self.model = model
        self.effortLevel = effortLevel
        self.nativeSessionId = nativeSessionId
        self.status = status
        self.attentionBucket = attentionBucket
        self.usesApiCreditOverflow = usesApiCreditOverflow
        self.contextTokens = contextTokens
        self.nativeCostUsd = nativeCostUsd
        self.isReadOnly = isReadOnly
        self.permissionMode = permissionMode
        self.coldTokens = coldTokens
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct MessageRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "messages"

    public var id: String
    public var sessionId: String
    public var role: String
    public var content: String
    public var inputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    public var outputTokens: Int
    public var costUsd: Double
    public var model: String
    /// The part of `cacheWriteTokens` caused by a model or effort switch.
    public var coldWriteTokens: Int
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        sessionId: String,
        role: String,
        content: String,
        inputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        outputTokens: Int = 0,
        costUsd: Double = 0,
        model: String = "",
        coldWriteTokens: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sessionId = sessionId
        self.role = role
        self.content = content
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.outputTokens = outputTokens
        self.costUsd = costUsd
        self.model = model
        self.coldWriteTokens = coldWriteTokens
        self.createdAt = createdAt
    }
}

public struct PendingApprovalRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "pending_approvals"

    public var id: String
    public var sessionId: String
    public var requestId: String
    public var toolName: String
    public var summary: String
    public var rawPayloadJson: String
    public var status: ApprovalStatus
    public var createdAt: Date
    public var resolvedAt: Date?

    public init(
        id: String = UUID().uuidString,
        sessionId: String,
        requestId: String,
        toolName: String,
        summary: String,
        rawPayloadJson: String,
        status: ApprovalStatus = .pending,
        createdAt: Date = Date(),
        resolvedAt: Date? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.requestId = requestId
        self.toolName = toolName
        self.summary = summary
        self.rawPayloadJson = rawPayloadJson
        self.status = status
        self.createdAt = createdAt
        self.resolvedAt = resolvedAt
    }
}

public struct QuotaSnapshotRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "quota_snapshots"

    public var id: String
    public var provider: AgentProvider
    public var fiveHourUtilization: Double?
    public var sevenDayUtilization: Double?
    /// Reset time of the five-hour window.
    public var resetsAt: Date?
    public var sevenDayResetsAt: Date?
    public var capturedAt: Date

    public init(
        id: String = UUID().uuidString,
        provider: AgentProvider,
        fiveHourUtilization: Double? = nil,
        sevenDayUtilization: Double? = nil,
        resetsAt: Date? = nil,
        sevenDayResetsAt: Date? = nil,
        capturedAt: Date = Date()
    ) {
        self.id = id
        self.provider = provider
        self.fiveHourUtilization = fiveHourUtilization
        self.sevenDayUtilization = sevenDayUtilization
        self.resetsAt = resetsAt
        self.sevenDayResetsAt = sevenDayResetsAt
        self.capturedAt = capturedAt
    }
}
