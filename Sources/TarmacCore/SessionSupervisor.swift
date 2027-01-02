import Foundation

/// High-level events emitted by an active agent session (Claude Code or Codex).
public enum AgentSessionEvent: Sendable {
    case textDelta(sessionId: String, delta: String)
    case approvalRequested(PendingApprovalRecord)
    /// The agent withdrew a request before the user answered it.
    case approvalCancelled(sessionId: String, requestId: String)
    case quotaUpdated(QuotaSnapshotRecord)
    case turnCompleted(sessionId: String, costUsd: Double, failed: Bool)
    case sessionExited(sessionId: String, exitCode: Int32)
}

/// Request to start or resume a session inside an isolated worktree.
public struct LaunchSessionRequest: Sendable {
    public var sessionId: String
    public var projectId: String
    public var workingDirectory: String
    public var provider: AgentProvider
    public var model: String
    public var effortLevel: String
    public var nativeSessionId: String?
    public var usesApiCreditOverflow: Bool
    public var isReadOnly: Bool
    public var permissionMode: PermissionMode
    public var extraEnvironment: [String: String]

    public init(
        sessionId: String,
        projectId: String,
        workingDirectory: String,
        provider: AgentProvider,
        model: String,
        effortLevel: String = "medium",
        nativeSessionId: String? = nil,
        usesApiCreditOverflow: Bool = false,
        isReadOnly: Bool = false,
        permissionMode: PermissionMode = .supervised,
        extraEnvironment: [String: String] = [:]
    ) {
        self.sessionId = sessionId
        self.projectId = projectId
        self.workingDirectory = workingDirectory
        self.provider = provider
        self.model = model
        self.effortLevel = effortLevel
        self.nativeSessionId = nativeSessionId
        self.usesApiCreditOverflow = usesApiCreditOverflow
        self.isReadOnly = isReadOnly
        self.permissionMode = permissionMode
        self.extraEnvironment = extraEnvironment
    }
}

/// Clean Swift Actor protocol boundary for session lifecycle management.
/// Runs in-process in v1.0 for zero IPC/daemon overhead, while preserving a clean
/// extraction seam for an out-of-process helper in v1.1 if ever required.
public protocol SessionSupervisor: Actor {
    func launch(_ request: LaunchSessionRequest) async throws
    /// Starts or resumes the session first when it is not running.
    func sendPrompt(sessionId: String, prompt: String) async throws
    func resolveApproval(sessionId: String, requestId: String, allow: Bool) async throws
    /// Stops the current turn but keeps the session.
    func interrupt(sessionId: String) async throws
    /// Ends the agent process or thread so something else can resume the session.
    func terminate(sessionId: String) async
    func isActive(sessionId: String) async -> Bool
    func drainForRelaunch() async
    func events() -> AsyncStream<AgentSessionEvent>
}
