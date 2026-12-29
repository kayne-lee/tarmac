import Foundation

/// API list prices per million tokens. Tarmac only uses them for estimates it labels as such.
public struct ModelRateCard: Sendable, Equatable {
    public let input: Double
    public let cacheRead: Double
    public let output: Double
    // shortcut: assumes 5-minute cache entries. One-hour entries cost 2x; split them when the CLI reports them.
    public var cacheWrite: Double { input * 1.25 }

    /// List prices of November 2026. Models that are not listed get no dollar figures.
    private static let cards: [String: ModelRateCard] = [
        "claude-fable-5-2": .init(input: 8, cacheRead: 0.2, output: 40),
        "claude-fable-5-1": .init(input: 10, cacheRead: 0.25, output: 50),
        "claude-fable-5": .init(input: 10, cacheRead: 1, output: 50),
        "claude-opus-5-5": .init(input: 4, cacheRead: 0.2, output: 20),
        "claude-opus-5": .init(input: 5, cacheRead: 0.5, output: 25),
        "claude-opus-4-8": .init(input: 5, cacheRead: 0.5, output: 25),
        "claude-opus-4-7": .init(input: 5, cacheRead: 0.5, output: 25),
        "claude-opus-4-6": .init(input: 5, cacheRead: 0.5, output: 25),
        "claude-sonnet-5-5": .init(input: 2, cacheRead: 0.1, output: 10),
        "claude-sonnet-5": .init(input: 2, cacheRead: 0.2, output: 10),
        "claude-sonnet-4-6": .init(input: 3, cacheRead: 0.3, output: 15),
        "claude-haiku-5-5": .init(input: 0.1, cacheRead: 0.01, output: 0.5),
        "claude-haiku-4-5": .init(input: 1, cacheRead: 0.1, output: 5)
    ]

    public static func rates(forModel model: String, promptTokens: Int = 0) -> ModelRateCard? {
        // The CLI reports ids such as `claude-opus-5-5[1m]` or `claude-haiku-4-5-20251001`.
        let id = model.replacing(/\[.*\]$/, with: "").replacing(/-\d{8}$/, with: "")
        // Longer prompts cost more here. A turn adds up several prompts, so this errs on the expensive side.
        if id == "claude-haiku-5-5", promptTokens > 100_000 { return .init(input: 0.5, cacheRead: 0.05, output: 2.5) }
        return cards[id]
    }

    func cost(input: Int, cacheRead: Int, cacheWrite: Int, output: Int) -> Double {
        (Double(input) * self.input + Double(cacheRead) * self.cacheRead
            + Double(cacheWrite) * self.cacheWrite + Double(output) * self.output) / 1_000_000
    }
}

/// What a turn is worth at API prices, against the same turn on the flagship model without any
/// model switch. On a subscription this is quota value, not cash.
public struct SavingsReceipt: Sendable, Equatable {
    public static let flagshipModel = "claude-opus-5-5"

    public let actualUsd: Double
    public let flagshipUsd: Double
    /// The part of `actualUsd` that only a model or effort switch caused.
    public let coldWritePenaltyUsd: Double
    public var savedUsd: Double { flagshipUsd - actualUsd }

    /// Nil for models without a known price.
    public init?(for message: MessageRecord) {
        let prompt = message.inputTokens + message.cacheReadTokens + message.cacheWriteTokens
        guard prompt + message.outputTokens > 0,
              let actual = ModelRateCard.rates(forModel: message.model, promptTokens: prompt),
              let flagship = ModelRateCard.rates(forModel: Self.flagshipModel)
        else { return nil }
        let cold = min(message.coldWriteTokens, message.cacheWriteTokens)
        actualUsd = actual.cost(
            input: message.inputTokens, cacheRead: message.cacheReadTokens,
            cacheWrite: message.cacheWriteTokens, output: message.outputTokens
        )
        // Without the switch these tokens would have been read from the cache.
        flagshipUsd = flagship.cost(
            input: message.inputTokens, cacheRead: message.cacheReadTokens + cold,
            cacheWrite: message.cacheWriteTokens - cold, output: message.outputTokens
        )
        coldWritePenaltyUsd = Double(cold) * (actual.cacheWrite - actual.cacheRead) / 1_000_000
    }
}

public struct CacheBustWarning: Sendable, Equatable {
    public let contextTokens: Int
    /// At least this much API value to write the context again. Nil without a known price.
    public let coldWriteUsd: Double?
}

public struct QuotaOverflowAlert: Sendable, Equatable {
    public let provider: AgentProvider
    public let windowLabel: String
    public let window: QuotaWindow
    /// Nil when the other provider is just as short of quota.
    public let alternative: AgentProvider?
}

public enum QuotaPolicyEngine {
    public static let warmContextThresholdTokens = 30_000
    /// Claude Code asks for one-hour cache entries on subscriptions, so only trust a cache to be gone after that.
    public static let promptCacheLifetime: TimeInterval = 3600
    public static let overflowThreshold = 0.8

    /// Warns before a model or effort switch that makes the provider read a large context again.
    public static func switchWarning(
        for session: SessionRecord, model: String, effort: String, now: Date = Date()
    ) -> CacheBustWarning? {
        guard session.model != model || session.effortLevel != effort,
              session.contextTokens > warmContextThresholdTokens,
              now.timeIntervalSince(session.updatedAt) < promptCacheLifetime
        else { return nil }
        return CacheBustWarning(
            contextTokens: session.contextTokens,
            coldWriteUsd: ModelRateCard.rates(forModel: model, promptTokens: session.contextTokens)
                .map { Double(session.contextTokens) * $0.cacheWrite / 1_000_000 }
        )
    }

    /// The fullest window that crossed 80% and has not reset yet.
    public static func overflowAlert(
        claude: QuotaSnapshotRecord?, codex: QuotaSnapshotRecord?, now: Date = Date()
    ) -> QuotaOverflowAlert? {
        func fullest(_ snapshot: QuotaSnapshotRecord?) -> (label: String, window: QuotaWindow)? {
            [("5h", snapshot?.fiveHourWindow(at: now)), ("weekly", snapshot?.sevenDayWindow(at: now))]
                .compactMap { label, window in window.map { (label, $0) } }
                .filter { $0.1.utilization >= overflowThreshold }
                .max { $0.1.utilization < $1.1.utilization }
        }
        let full = [(AgentProvider.claude, fullest(claude)), (.codex, fullest(codex))]
            .compactMap { provider, window in window.map { (provider, $0) } }
        guard let worst = full.max(by: { $0.1.window.utilization < $1.1.window.utilization }) else { return nil }
        return QuotaOverflowAlert(
            provider: worst.0,
            windowLabel: worst.1.label,
            window: worst.1.window,
            alternative: full.count == 1 ? worst.0.opposite : nil
        )
    }
}
