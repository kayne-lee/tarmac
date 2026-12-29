import Foundation

public struct ModelRateCard: Sendable, Equatable {
    public let baseInputPerMTok: Double
    public let cacheReadPerMTok: Double
    public let cacheWrite5mPerMTok: Double
    public let outputPerMTok: Double

    public init(
        baseInputPerMTok: Double,
        cacheReadPerMTok: Double,
        cacheWrite5mPerMTok: Double,
        outputPerMTok: Double
    ) {
        self.baseInputPerMTok = baseInputPerMTok
        self.cacheReadPerMTok = cacheReadPerMTok
        self.cacheWrite5mPerMTok = cacheWrite5mPerMTok
        self.outputPerMTok = outputPerMTok
    }

    public static let claudeOpus = ModelRateCard(
        baseInputPerMTok: 4.00,
        cacheReadPerMTok: 0.20,
        cacheWrite5mPerMTok: 5.00,
        outputPerMTok: 20.00
    )

    public static let claudeSonnet = ModelRateCard(
        baseInputPerMTok: 2.00,
        cacheReadPerMTok: 0.10,
        cacheWrite5mPerMTok: 2.50,
        outputPerMTok: 10.00
    )

    public static let claudeHaikuUnder100K = ModelRateCard(
        baseInputPerMTok: 0.10,
        cacheReadPerMTok: 0.01,
        cacheWrite5mPerMTok: 0.125,
        outputPerMTok: 0.50
    )

    public static let claudeHaikuOver100K = ModelRateCard(
        baseInputPerMTok: 0.50,
        cacheReadPerMTok: 0.05,
        cacheWrite5mPerMTok: 0.625,
        outputPerMTok: 2.50
    )

    public static func rateCard(forModel model: String, totalPromptTokens: Int = 0) -> ModelRateCard {
        let lower = model.lowercased()
        if lower.contains("opus") { return .claudeOpus }
        if lower.contains("haiku") {
            return totalPromptTokens > 100_000 ? .claudeHaikuOver100K : .claudeHaikuUnder100K
        }
        return .claudeSonnet
    }

    public func turnCostUsd(
        inputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int,
        outputTokens: Int
    ) -> Double {
        let m = 1_000_000.0
        return (Double(inputTokens) / m) * baseInputPerMTok
            + (Double(cacheReadTokens) / m) * cacheReadPerMTok
            + (Double(cacheWriteTokens) / m) * cacheWrite5mPerMTok
            + (Double(outputTokens) / m) * outputPerMTok
    }
}

public enum CacheSwitchAssessment: Sendable, Equatable {
    case safe(reason: String)
    case cacheBustWarning(
        estimatedColdWriteUsd: Double,
        contextTokens: Int,
        idleSeconds: TimeInterval,
        recommendedAction: String
    )
}

public struct QuotaOverflowAlert: Sendable, Equatable {
    public let provider: AgentProvider
    public let windowLabel: String
    public let utilization: Double
    public let resetsAt: Date?
    public let recommendedTargetProvider: AgentProvider
    public let canUseConsoleCredits: Bool
    public let message: String
}

/// Honest counterfactual savings receipt per turn/session — explicitly subtracts cold-write penalties
/// and never claims "cash saved" on flat-rate subscriptions.
public struct CounterfactualSavingsReceipt: Sendable, Equatable {
    public let actualApiEquivalentUsd: Double
    public let flagshipCounterfactualUsd: Double
    public let coldWritePenaltyUsd: Double
    public let netApiEquivalentSavedUsd: Double
    public let cacheHitRatio: Double

    public var isNetPositive: Bool {
        netApiEquivalentSavedUsd > 0
    }
}

public enum QuotaPolicyEngine {
    public static let warmContextThresholdTokens = 30_000
    public static let promptCacheTTLSeconds: TimeInterval = 300.0
    public static let overflowThreshold: Double = 0.80

    /// Evaluates whether a user-initiated mid-thread model or effort switch will bust a warm KV cache.
    /// Tarmac NEVER auto-switches silently; this produces a transparent HUD warning.
    public static func assessMidThreadSwitch(
        currentModel: String,
        targetModel: String,
        currentEffort: String,
        targetEffort: String,
        contextTokens: Int,
        idleSeconds: TimeInterval
    ) -> CacheSwitchAssessment {
        guard currentModel != targetModel || currentEffort != targetEffort else {
            return .safe(reason: "Model and effort unchanged.")
        }

        if idleSeconds >= promptCacheTTLSeconds {
            return .safe(
                reason: "Prompt cache expired after \(Int(idleSeconds))s idle; switching now incurs no extra cache penalty."
            )
        }

        if contextTokens <= warmContextThresholdTokens {
            return .safe(reason: "Context (\(contextTokens) tokens) is below the 30K warm-cache threshold.")
        }

        let targetRate = ModelRateCard.rateCard(forModel: targetModel, totalPromptTokens: contextTokens)
        let coldWriteUsd = (Double(contextTokens) / 1_000_000.0) * targetRate.cacheWrite5mPerMTok
        return .cacheBustWarning(
            estimatedColdWriteUsd: coldWriteUsd,
            contextTokens: contextTokens,
            idleSeconds: idleSeconds,
            recommendedAction: "Generate <=5K-token HANDOFF.md and start a fresh Execute session instead."
        )
    }

    /// Checks whether 5-hour or 7-day quota crossed the 80% clean-boundary overflow threshold.
    public static func evaluateOverflowAlert(
        for snapshot: QuotaSnapshotRecord?,
        consoleCreditsConfigured: Bool
    ) -> QuotaOverflowAlert? {
        guard let snapshot else { return nil }
        let opposite: AgentProvider = (snapshot.provider == .claude) ? .codex : .claude
        let canHarvest = (snapshot.provider == .claude) && consoleCreditsConfigured

        if let fiveHour = snapshot.fiveHourUtilization, fiveHour >= overflowThreshold {
            let pct = Int((fiveHour * 100).rounded())
            return QuotaOverflowAlert(
                provider: snapshot.provider,
                windowLabel: "5h",
                utilization: fiveHour,
                resetsAt: snapshot.resetsAt,
                recommendedTargetProvider: opposite,
                canUseConsoleCredits: canHarvest,
                message: "\(snapshot.provider.rawValue.capitalized) 5h quota at \(pct)%. Emit HANDOFF.md and continue on \(opposite.rawValue.capitalized)\(canHarvest ? " or expiring $100 Console API credits" : "")."
            )
        }

        if let sevenDay = snapshot.sevenDayUtilization, sevenDay >= overflowThreshold {
            let pct = Int((sevenDay * 100).rounded())
            return QuotaOverflowAlert(
                provider: snapshot.provider,
                windowLabel: "7d",
                utilization: sevenDay,
                resetsAt: snapshot.resetsAt,
                recommendedTargetProvider: opposite,
                canUseConsoleCredits: canHarvest,
                message: "\(snapshot.provider.rawValue.capitalized) weekly quota at \(pct)%. Emit HANDOFF.md and continue on \(opposite.rawValue.capitalized)\(canHarvest ? " or expiring $100 Console API credits" : "")."
            )
        }

        return nil
    }

    /// Computes an auditable counterfactual receipt comparing actual turns against an all-flagship
    /// baseline, explicitly including cold-cache write penalties in actual cost.
    public static func computeSavingsReceipt(
        actualModel: String,
        flagshipModel: String = "claude-opus-4-6",
        inputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int,
        outputTokens: Int
    ) -> CounterfactualSavingsReceipt {
        let totalPrompt = inputTokens + cacheReadTokens + cacheWriteTokens
        let actualRate = ModelRateCard.rateCard(forModel: actualModel, totalPromptTokens: totalPrompt)
        let flagshipRate = ModelRateCard.rateCard(forModel: flagshipModel, totalPromptTokens: totalPrompt)

        let actualUsd = actualRate.turnCostUsd(
            inputTokens: inputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            outputTokens: outputTokens
        )
        // Counterfactual assumes staying warm on flagship (cache reads instead of cold writes where applicable)
        let flagshipWarmUsd = flagshipRate.turnCostUsd(
            inputTokens: inputTokens,
            cacheReadTokens: cacheReadTokens + cacheWriteTokens,
            cacheWriteTokens: 0,
            outputTokens: outputTokens
        )
        let coldWritePenaltyUsd = (Double(cacheWriteTokens) / 1_000_000.0) * actualRate.cacheWrite5mPerMTok
        let netSaved = flagshipWarmUsd - actualUsd
        let hitRatio = totalPrompt > 0 ? Double(cacheReadTokens) / Double(totalPrompt) : 0

        return CounterfactualSavingsReceipt(
            actualApiEquivalentUsd: actualUsd,
            flagshipCounterfactualUsd: flagshipWarmUsd,
            coldWritePenaltyUsd: coldWritePenaltyUsd,
            netApiEquivalentSavedUsd: netSaved,
            cacheHitRatio: hitRatio
        )
    }
}
