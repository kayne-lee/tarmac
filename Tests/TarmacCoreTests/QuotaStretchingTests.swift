import Foundation
import Testing
@testable import TarmacCore

@Suite("QuotaStretching")
struct QuotaStretchingTests {
    @Test("Emits cache-bust warning HUD on warm >30K context switch and stays safe after 5m TTL expiry")
    func warnsOnWarmContextCacheBust() {
        let warmWarning = QuotaPolicyEngine.assessMidThreadSwitch(
            currentModel: "claude-opus-4-6",
            targetModel: "claude-sonnet-4-6",
            currentEffort: "high",
            targetEffort: "medium",
            contextTokens: 100_000,
            idleSeconds: 45
        )
        if case let .cacheBustWarning(coldWriteUsd, ctx, _, _) = warmWarning {
            #expect(ctx == 100_000)
            #expect(abs(coldWriteUsd - 0.25) < 0.001)
        } else {
            Issue.record("Expected cacheBustWarning for warm 100K context switch")
        }

        // After 5m TTL expiry, switching is safe (passive hint only)
        let expired = QuotaPolicyEngine.assessMidThreadSwitch(
            currentModel: "claude-opus-4-6",
            targetModel: "claude-sonnet-4-6",
            currentEffort: "high",
            targetEffort: "medium",
            contextTokens: 100_000,
            idleSeconds: 360
        )
        if case .safe = expired {
            // Expected
        } else {
            Issue.record("Expected safe switch after 5m cache TTL expiry")
        }
    }

    @Test("Renders <=50-line <=5K-token HANDOFF.md and spawns clean Execute and Cmd+Shift+R Cross-Review sessions")
    func buildsHandoffExecuteAndCrossModelReview() throws {
        let worktreeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktreeDir) }

        let handoff = HandoffDocument(
            goal: "Implement cache-safe quota stretching pipeline",
            done: ["Built Claude stream-json driver", "Built Codex JSON-RPC driver"],
            left: ["Wire 80% overflow banner", "Add counterfactual receipt tests"],
            check: "swift build && swift test",
            watchOut: ["Never silently swap models mid-thread"],
            next: "Run swift test and verify all suites pass",
            targetFiles: ["Sources/TarmacCore/QuotaPolicyEngine.swift"]
        )
        let path = try handoff.write(toWorktreePath: worktreeDir.path)
        let content = try String(contentsOfFile: path, encoding: .utf8)
        let lineCount = content.split(separator: "\n", omittingEmptySubsequences: false).count
        #expect(lineCount <= HandoffDocument.maxLines + 1)
        #expect(handoff.estimatedTokens <= HandoffDocument.maxEstimatedTokens)

        let planSession = SessionRecord(
            id: "plan-1",
            projectId: "p1",
            title: "Architect Quota Engine",
            provider: .claude,
            model: "claude-opus-4-6",
            effortLevel: "high",
            nativeSessionId: "old-opus-sess"
        )

        // Fresh Execute starts with nativeSessionId == nil (zero transcript replay)
        let execReq = PhasePipelineEngine.buildExecuteRequest(
            fromPlanSession: planSession,
            workingDirectory: worktreeDir.path,
            handoffFilePath: path,
            usesApiCreditOverflow: true
        )
        #expect(execReq.nativeSessionId == nil)
        #expect(execReq.model == "claude-sonnet-4-6")
        #expect(execReq.usesApiCreditOverflow == true)
        #expect(execReq.extraEnvironment["TARMAC_HANDOFF_PATH"] == path)

        // Cmd+Shift+R Cross-Model Review flips Claude -> Codex in read-only mode
        let reviewReq = PhasePipelineEngine.buildCrossModelReviewRequest(
            fromSession: planSession,
            workingDirectory: worktreeDir.path
        )
        #expect(reviewReq.provider == .codex)
        #expect(reviewReq.extraEnvironment["TARMAC_REVIEW_MODE"] == "read_only")
    }

    @Test("Triggers 80% quota overflow alert, tracks $100 Console credit harvester, and computes honest net savings receipt")
    func evaluatesOverflowHarvesterAndHonestReceipt() throws {
        let claudeQuota = QuotaSnapshotRecord(
            provider: .claude,
            fiveHourUtilization: 0.84,
            sevenDayUtilization: 0.40
        )
        let alert = try #require(
            QuotaPolicyEngine.evaluateOverflowAlert(for: claudeQuota, consoleCreditsConfigured: true)
        )
        #expect(alert.windowLabel == "5h")
        #expect(alert.recommendedTargetProvider == .codex)
        #expect(alert.canUseConsoleCredits == true)

        var harvester = ConsoleCreditHarvester(monthlyCreditBudgetUsd: 100.0)
        harvester.recordSpend(usd: 18.50)
        #expect(harvester.remainingCreditsUsd == 81.50)
        let harvestReq = harvester.buildHeadlessHarvestRequest(projectId: "p1", workingDirectory: "/tmp")
        #expect(harvestReq.usesApiCreditOverflow == true)

        // Honest receipt: a 100K cold cache write on Sonnet ($0.25) vs staying warm on Opus ($0.02 + $0.02 = $0.04)
        // MUST show negative net savings (-$0.22), proving cold-write penalties are explicitly subtracted!
        let badSwitchReceipt = QuotaPolicyEngine.computeSavingsReceipt(
            actualModel: "claude-sonnet-4-6",
            flagshipModel: "claude-opus-4-6",
            inputTokens: 0,
            cacheReadTokens: 0,
            cacheWriteTokens: 100_000,
            outputTokens: 1_000
        )
        #expect(badSwitchReceipt.coldWritePenaltyUsd == 0.25)
        #expect(badSwitchReceipt.isNetPositive == false)

        // Warm Sonnet execution turn after clean <=5K handoff shows positive net savings vs Opus
        let warmSonnetReceipt = QuotaPolicyEngine.computeSavingsReceipt(
            actualModel: "claude-sonnet-4-6",
            flagshipModel: "claude-opus-4-6",
            inputTokens: 1_000,
            cacheReadTokens: 40_000,
            cacheWriteTokens: 0,
            outputTokens: 2_000
        )
        #expect(warmSonnetReceipt.isNetPositive == true)
        #expect(warmSonnetReceipt.cacheHitRatio > 0.95)
    }
}
