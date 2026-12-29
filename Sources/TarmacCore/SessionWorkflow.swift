import Foundation
import GRDB

public enum SessionWorkflowError: Error, LocalizedError, Sendable {
    case notFound
    case worktreeRemoved

    public var errorDescription: String? {
        switch self {
        case .notFound: return "This session no longer exists"
        case .worktreeRemoved: return "This session's worktree was removed. Start a new session to continue."
        }
    }
}

/// Creates and settles sessions together with their worktrees.
public struct SessionWorkflow: Sendable {
    private let database: TarmacDatabase
    private let supervisor: any SessionSupervisor
    private let sandbox: WorktreeSandbox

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
        }
    }

    /// Stops the dev servers of every worktree. Agents end with their pipes when Tarmac exits.
    public func stopAllProcesses() throws {
        try sandbox.reapProcessGroups()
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
        usesWorktree: Bool
    ) async throws -> SessionRecord {
        var session = SessionRecord(
            projectId: project.id,
            title: title,
            provider: provider,
            model: model,
            effortLevel: effortLevel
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
    /// session under Done. Throws `WorktreeSandboxError.uncommittedChanges` unless `force` is set.
    public func settle(sessionId: String, force: Bool = false) async throws {
        guard let session = try database.fetchSession(id: sessionId) else { throw SessionWorkflowError.notFound }
        let worktreeToRemove = try await database.pool.read { db -> (WorktreeRecord, ProjectRecord)? in
            guard let worktreeId = session.worktreeId,
                  let worktree = try WorktreeRecord.fetchOne(db, key: worktreeId), worktree.settledAt == nil,
                  let project = try ProjectRecord.fetchOne(db, key: session.projectId),
                  try SessionRecord
                      .filter(Column("worktreeId") == worktreeId && Column("id") != sessionId)
                      .filter(Column("status") != SessionStatus.settled.rawValue)
                      .isEmpty(db)
            else { return nil }
            return (worktree, project)
        }
        if let (worktree, _) = worktreeToRemove, !force {
            try await Self.runBlocking { [sandbox] in try sandbox.requireClean(worktree) }
        }
        await supervisor.terminate(sessionId: sessionId)
        if let (worktree, project) = worktreeToRemove {
            try await Self.runBlocking { [sandbox] in
                try sandbox.settleAndRemoveWorktree(worktree, project: project, force: force)
            }
        }
        try database.updateSession(id: sessionId) {
            $0.status = .settled
            $0.attentionBucket = .done
            $0.updatedAt = Date()
        }
    }

    /// git and setup scripts can take minutes; keep them off the cooperative thread pool.
    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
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

    func setState(_ sessionId: String, _ status: SessionStatus, _ bucket: AttentionBucket) throws {
        try updateSession(id: sessionId) {
            $0.status = status
            $0.attentionBucket = bucket
            $0.updatedAt = Date()
        }
    }

    /// Waits on the user while any approval is pending, and goes back to work after the last one.
    func syncApprovalState(sessionId: String) throws {
        try pool.write { db in
            guard var session = try SessionRecord.fetchOne(db, key: sessionId) else { return }
            let isWaiting = try !PendingApprovalRecord
                .filter(Column("sessionId") == sessionId && Column("status") == ApprovalStatus.pending.rawValue)
                .isEmpty(db)
            guard isWaiting != (session.status == .waitingApproval) else { return }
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
