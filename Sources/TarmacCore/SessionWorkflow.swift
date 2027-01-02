import Foundation
import GRDB

public enum SessionWorkflowError: Error, LocalizedError, Equatable, Sendable {
    case notFound
    case worktreeRemoved
    case settled
    case turnInProgress
    case noPlan
    case noHandoff
    case nothingToReview
    case consoleCreditUsedUp
    case shuttingDown
    case providerDisabled(AgentProvider)

    public var errorDescription: String? {
        switch self {
        case .notFound: return "This session no longer exists"
        case .worktreeRemoved: return "This session's worktree was removed. Start a new session to continue."
        case .turnInProgress: return "Wait for the current turn to finish, or stop it, first"
        case .noPlan: return "Plan something in this session first"
        case .noHandoff: return "The agent did not write a handoff. Answer it in the chat, then try again."
        case .nothingToReview: return "This session has no changes to review"
        case .consoleCreditUsedUp: return "This month's Console credit is used up. More prompts would cost real money."
        case let .providerDisabled(provider): return "\(provider == .claude ? "Claude Code" : "Codex") is turned off in Settings"
        case .shuttingDown: return "Tarmac is quitting"
        case .settled: return "This session is settled. Start a new session to continue."
        }
    }
}

/// Creates and settles sessions together with their worktrees.
public struct SessionWorkflow: Sendable {
    let database: TarmacDatabase
    let supervisor: any SessionSupervisor
    let sandbox: WorktreeSandbox

    public init(database: TarmacDatabase, supervisor: any SessionSupervisor, sandbox: WorktreeSandbox? = nil) {
        self.database = database
        self.supervisor = supervisor
        self.sandbox = sandbox ?? WorktreeSandbox(database: database)
    }

    /// Nothing survives a restart of Tarmac, so clear what the previous run left as running.
    public func recoverAfterRestart() throws {
        try sandbox.reapProcessGroups()
        try database.pool.write { db in
            try PendingApprovalRecord
                .filter(Column("status") == ApprovalStatus.pending.rawValue)
                .updateAll(db, Column("status").set(to: ApprovalStatus.cancelled.rawValue), Column("resolvedAt").set(to: Date()))
            try SessionRecord
                .filter([SessionStatus.running.rawValue, SessionStatus.waitingApproval.rawValue].contains(Column("status")))
                .updateAll(
                    db,
                    Column("status").set(to: SessionStatus.idle.rawValue),
                    Column("attentionBucket").set(to: AttentionBucket.readyToReview.rawValue)
                )
            // Quitting while a settle was removing the worktree left it behind; let the user settle again.
            for worktree in try WorktreeRecord.filter(Column("settledAt") == nil).fetchAll(db) where sandbox.isOwned(worktree) {
                let sessions = try SessionRecord
                    .filter(Column("worktreeId") == worktree.id).order(Column("updatedAt").desc).fetchAll(db)
                guard var last = sessions.first, sessions.allSatisfy({ $0.status == .settled }) else { continue }
                try last.updateChanges(db) {
                    $0.status = .idle
                    $0.attentionBucket = .readyToReview
                }
            }
        }
    }

    /// Stops every agent and the dev servers of every worktree. The supervisor is done after this.
    public func stopAllProcesses() async throws {
        await supervisor.drainForRelaunch()
        try await Self.runBlocking { [sandbox] in try sandbox.reapProcessGroups() }
    }

    /// Returns the project for a folder, adding it on first use.
    public func openProject(at rootPath: String) throws -> ProjectRecord {
        try database.pool.write { db in
            if let existing = try ProjectRecord.filter(Column("rootPath") == rootPath).fetchOne(db) { return existing }
            let project = ProjectRecord(name: URL(fileURLWithPath: rootPath).lastPathComponent, rootPath: rootPath)
            try project.insert(db)
            return project
        }
    }

    public func createSession(
        in project: ProjectRecord,
        title: String,
        provider: AgentProvider,
        model: String,
        effortLevel: String,
        permissionMode: PermissionMode = .supervised,
        usesWorktree: Bool,
        usesConsoleCredits: Bool = false
    ) async throws -> SessionRecord {
        var session = SessionRecord(
            projectId: project.id,
            title: title,
            provider: provider,
            model: model,
            effortLevel: effortLevel,
            usesApiCreditOverflow: usesConsoleCredits && provider == .claude,
            permissionMode: permissionMode
        )
        if usesWorktree {
            // The suffix keeps a repeated title from continuing an old branch.
            let slug = "\(WorktreeSandbox.sanitizeSlug(title).prefix(40))-\(session.id.prefix(6))"
            session.worktreeId = try await Self.runBlocking { [sandbox] in
                try sandbox.createWorktree(for: project, slug: slug).worktree.id
            }
        }
        try database.upsertSession(session)
        return session
    }

    /// Stops the agent, removes the worktree once no other open session uses it, and files the
    /// session under Done. Work that would be lost and failing settle scripts throw unless `force` is set.
    public func settle(sessionId: String, force: Bool = false) async throws {
        guard let session = try database.fetchSession(id: sessionId) else { throw SessionWorkflowError.notFound }
        guard session.status != .settled else { return }

        // Fail fast before marking settled when the tree is dirty and this looks like the last open session.
        if !force {
            let candidate = try await database.pool.read { db -> WorktreeRecord? in
                guard let worktreeId = session.worktreeId,
                      let worktree = try WorktreeRecord.fetchOne(db, key: worktreeId), worktree.settledAt == nil,
                      sandbox.isOwned(worktree),
                      try SessionRecord
                          .filter(Column("worktreeId") == worktreeId && Column("id") != sessionId)
                          .filter(Column("status") != SessionStatus.settled.rawValue)
                          .isEmpty(db)
                else { return nil }
                return worktree
            }
            if let candidate, FileManager.default.fileExists(atPath: candidate.path) {
                try await Self.runBlocking { [sandbox] in try sandbox.requireClean(candidate) }
            }
        }

        // Atomically mark settled and decide whether this transaction closed the last open session on the worktree.
        let outcome = try await database.pool.write { db -> (didSettle: Bool, worktreeToRemove: (WorktreeRecord, ProjectRecord)?) in
            guard var current = try SessionRecord.fetchOne(db, key: sessionId), current.status != .settled else {
                return (false, nil)
            }
            try current.updateChanges(db) {
                $0.status = .settled
                $0.attentionBucket = .done
                $0.updatedAt = Date()
            }
            guard let worktreeId = current.worktreeId,
                  let worktree = try WorktreeRecord.fetchOne(db, key: worktreeId), worktree.settledAt == nil,
                  sandbox.isOwned(worktree),
                  let project = try ProjectRecord.fetchOne(db, key: current.projectId),
                  try SessionRecord
                      .filter(Column("worktreeId") == worktreeId)
                      .filter(Column("status") != SessionStatus.settled.rawValue)
                      .isEmpty(db)
            else { return (true, nil) }
            return (true, (worktree, project))
        }
        guard outcome.didSettle else { return }

        await supervisor.terminate(sessionId: sessionId)
        guard let (worktree, project) = outcome.worktreeToRemove else { return }
        do {
            try await Self.runBlocking { [sandbox] in
                try sandbox.settleAndRemoveWorktree(worktree, project: project, force: force)
            }
        } catch {
            try database.updateSession(id: sessionId) {
                $0.status = .idle
                $0.attentionBucket = .readyToReview
            }
            throw error
        }
    }

    /// git and setup scripts can take minutes; keep them off the cooperative thread pool.
    static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }
}

extension TarmacDatabase {
    /// Everything needed to start or resume a session where it belongs.
    public func launchRequest(sessionId: String) throws -> LaunchSessionRequest {
        try pool.read { db in
            guard let session = try SessionRecord.fetchOne(db, key: sessionId),
                  let project = try ProjectRecord.fetchOne(db, key: session.projectId)
            else { throw SessionWorkflowError.notFound }
            guard session.status != .settled else { throw SessionWorkflowError.settled }

            var workingDirectory = project.rootPath
            var environment: [String: String] = [:]
            if let worktreeId = session.worktreeId {
                // Never fall back to the main checkout: the agent would edit the wrong files.
                guard let worktree = try WorktreeRecord.fetchOne(db, key: worktreeId), worktree.settledAt == nil else {
                    throw SessionWorkflowError.worktreeRemoved
                }
                workingDirectory = worktree.path
                environment = WorktreeSandbox.environmentForWorktree(portBase: worktree.portBase, slug: worktree.slug)
            }
            return LaunchSessionRequest(
                sessionId: session.id,
                projectId: project.id,
                workingDirectory: workingDirectory,
                provider: session.provider,
                model: session.model,
                effortLevel: session.effortLevel,
                nativeSessionId: session.nativeSessionId,
                usesApiCreditOverflow: session.usesApiCreditOverflow,
                isReadOnly: session.isReadOnly,
                permissionMode: session.permissionMode,
                extraEnvironment: environment
            )
        }
    }

    /// Moves a session to the bucket its agent's latest event calls for.
    func apply(_ event: AgentSessionEvent) throws {
        switch event {
        case let .approvalRequested(approval):
            try syncApprovalState(sessionId: approval.sessionId)
        case let .approvalCancelled(sessionId, _):
            try syncApprovalState(sessionId: sessionId)
        case let .turnCompleted(sessionId, _, failed):
            try setState(sessionId, failed ? .failed : .completed, failed ? .needsYou : .readyToReview)
        case let .sessionExited(sessionId, exitCode):
            // An exit between turns changes nothing: the next prompt resumes the session.
            guard let status = try fetchSession(id: sessionId)?.status,
                  status == .running || status == .waitingApproval || exitCode != 0
            else { return }
            try setState(sessionId, .failed, .needsYou)
        case .textDelta, .quotaUpdated:
            break
        }
    }

    /// Returns false for a settled session, which no late event may reopen.
    @discardableResult
    func setState(_ sessionId: String, _ status: SessionStatus, _ bucket: AttentionBucket) throws -> Bool {
        try pool.write { db in
            guard var session = try SessionRecord.fetchOne(db, key: sessionId), session.status != .settled else { return false }
            try session.updateChanges(db) {
                $0.status = status
                $0.attentionBucket = bucket
                $0.updatedAt = Date()
            }
            return true
        }
    }

    /// Waits on the user while any approval is pending, and goes back to work after the last one.
    func syncApprovalState(sessionId: String) throws {
        try pool.write { db in
            guard var session = try SessionRecord.fetchOne(db, key: sessionId) else { return }
            let isWaiting = try !PendingApprovalRecord
                .filter(Column("sessionId") == sessionId && Column("status") == ApprovalStatus.pending.rawValue)
                .isEmpty(db)
            guard session.status != .settled, isWaiting != (session.status == .waitingApproval) else { return }
            try session.updateChanges(db) {
                $0.status = isWaiting ? .waitingApproval : .running
                $0.attentionBucket = isWaiting ? .needsYou : .working
                $0.updatedAt = Date()
            }
        }
    }

    public func messageUpdates(sessionId: String) -> AsyncValueObservation<[MessageRecord]> {
        ValueObservation.tracking { db in
            try MessageRecord
                .filter(Column("sessionId") == sessionId)
                .order(Column("createdAt").asc)
                .fetchAll(db)
        }.values(in: pool)
    }
}
