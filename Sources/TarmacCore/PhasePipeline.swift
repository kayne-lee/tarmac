import Foundation

/// Structured `<50`-line, `<=5K`-token `HANDOFF.md` emitted at clean phase boundaries
/// (`Plan -> HANDOFF.md -> Execute` and `Cmd+Shift+R` Cross-Model Review).
public struct HandoffDocument: Sendable, Equatable {
    public static let maxLines = 50
    public static let maxEstimatedTokens = 5_000

    public var goal: String
    public var done: [String]
    public var left: [String]
    public var check: String
    public var watchOut: [String]
    public var next: String
    public var targetFiles: [String]

    public init(
        goal: String,
        done: [String] = [],
        left: [String] = [],
        check: String = "swift build && swift test",
        watchOut: [String] = [],
        next: String,
        targetFiles: [String] = []
    ) {
        self.goal = goal
        self.done = done
        self.left = left
        self.check = check
        self.watchOut = watchOut
        self.next = next
        self.targetFiles = targetFiles
    }

    public func renderMarkdown() -> String {
        var lines: [String] = [
            "# HANDOFF",
            "## Goal",
            goal,
            "## Done"
        ]
        lines += done.isEmpty ? ["- None yet"] : done.map { "- \($0)" }
        lines.append("## Left")
        lines += left.isEmpty ? ["- Execute plan below"] : left.map { "- \($0)" }
        lines.append("## Check")
        lines.append("`\(check)`")
        if !watchOut.isEmpty {
            lines.append("## Watch out")
            lines += watchOut.map { "- \($0)" }
        }
        if !targetFiles.isEmpty {
            lines.append("## Target Files")
            lines += targetFiles.map { "- `\($0)`" }
        }
        lines.append("## Next")
        lines.append(next)

        // Enforce strict <= 50 line budget and <= 5K estimated token budget (~4 chars/token).
        let boundedLines = Array(lines.prefix(Self.maxLines))
        let rendered = boundedLines.joined(separator: "\n") + "\n"
        let maxChars = Self.maxEstimatedTokens * 4
        if rendered.count > maxChars {
            return String(rendered.prefix(maxChars)) + "\n"
        }
        return rendered
    }

    public var estimatedTokens: Int {
        max(1, renderMarkdown().count / 4)
    }

    @discardableResult
    public func write(toWorktreePath worktreePath: String) throws -> String {
        let dir = URL(fileURLWithPath: worktreePath).appendingPathComponent(".tarmac", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("HANDOFF.md")
        try renderMarkdown().write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL.path
    }
}

/// Builds clean-boundary Phase Pipeline & Cross-Model Review (`Cmd+Shift+R`) launch requests.
public enum PhasePipelineEngine {
    /// 1-click `Plan -> HANDOFF.md -> Fresh Execute` transition.
    /// Always starts a brand-new session (`nativeSessionId = nil`) to avoid mid-thread cache thrash.
    public static func buildExecuteRequest(
        fromPlanSession planSession: SessionRecord,
        newSessionId: String = UUID().uuidString,
        workingDirectory: String,
        handoffFilePath: String,
        targetProvider: AgentProvider? = nil,
        targetModel: String? = nil,
        targetEffort: String = "medium",
        usesApiCreditOverflow: Bool = false
    ) -> LaunchSessionRequest {
        let provider = targetProvider ?? planSession.provider
        let model = targetModel ?? (provider == .claude ? "claude-sonnet-4-6" : "gpt-5.4")
        return LaunchSessionRequest(
            sessionId: newSessionId,
            projectId: planSession.projectId,
            workingDirectory: workingDirectory,
            provider: provider,
            model: model,
            effortLevel: targetEffort,
            nativeSessionId: nil,
            usesApiCreditOverflow: usesApiCreditOverflow,
            extraEnvironment: [
                "TARMAC_PHASE": "execute",
                "TARMAC_HANDOFF_PATH": handoffFilePath
            ]
        )
    }

    /// 1-chord `Cmd+Shift+R` Cross-Model Review spawning a read-only reviewer on the opposite provider
    /// (`Claude <-> Codex`).
    public static func buildCrossModelReviewRequest(
        fromSession sourceSession: SessionRecord,
        newSessionId: String = UUID().uuidString,
        workingDirectory: String,
        usesApiCreditOverflow: Bool = false
    ) -> LaunchSessionRequest {
        let reviewProvider: AgentProvider = (sourceSession.provider == .claude) ? .codex : .claude
        let reviewModel = (reviewProvider == .claude) ? "claude-opus-4-6" : "gpt-5.4"
        return LaunchSessionRequest(
            sessionId: newSessionId,
            projectId: sourceSession.projectId,
            workingDirectory: workingDirectory,
            provider: reviewProvider,
            model: reviewModel,
            effortLevel: "high",
            nativeSessionId: nil,
            usesApiCreditOverflow: usesApiCreditOverflow && reviewProvider == .claude,
            extraEnvironment: [
                "TARMAC_PHASE": "cross_review",
                "TARMAC_REVIEW_MODE": "read_only",
                "TARMAC_SOURCE_SESSION_ID": sourceSession.id
            ]
        )
    }
}

/// Opt-in tracker & headless request builder for harvesting Claude Max's expiring $100/mo Console API credits.
public struct ConsoleCreditHarvester: Sendable, Equatable {
    public let monthlyCreditBudgetUsd: Double
    public private(set) var spentThisCycleUsd: Double

    public init(monthlyCreditBudgetUsd: Double = 100.0, spentThisCycleUsd: Double = 0.0) {
        self.monthlyCreditBudgetUsd = monthlyCreditBudgetUsd
        self.spentThisCycleUsd = spentThisCycleUsd
    }

    public var remainingCreditsUsd: Double {
        max(0, monthlyCreditBudgetUsd - spentThisCycleUsd)
    }

    public var utilizationFraction: Double {
        guard monthlyCreditBudgetUsd > 0 else { return 0 }
        return min(1.0, spentThisCycleUsd / monthlyCreditBudgetUsd)
    }

    public mutating func recordSpend(usd: Double) {
        guard usd > 0 else { return }
        spentThisCycleUsd += usd
    }

    /// Builds a headless `claude -p` request backed by Keychain `ANTHROPIC_API_KEY` overflow.
    public func buildHeadlessHarvestRequest(
        projectId: String,
        workingDirectory: String,
        model: String = "claude-sonnet-4-6",
        effortLevel: String = "medium"
    ) -> LaunchSessionRequest {
        LaunchSessionRequest(
            sessionId: UUID().uuidString,
            projectId: projectId,
            workingDirectory: workingDirectory,
            provider: .claude,
            model: model,
            effortLevel: effortLevel,
            nativeSessionId: nil,
            usesApiCreditOverflow: true,
            extraEnvironment: [
                "TARMAC_CONSOLE_CREDIT_HARVEST": "1"
            ]
        )
    }
}
