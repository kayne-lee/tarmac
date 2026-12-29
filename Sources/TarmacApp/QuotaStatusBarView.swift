import SwiftUI
import TarmacCore

struct QuotaStatusBarView: View {
    let snapshot: AttentionInboxSnapshot
    let statusBanner: String?
    let onImportT3: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            // Windows expire without a database change, so look again every minute.
            TimelineView(.everyMinute) { context in
                HStack(spacing: 14) {
                    quotaPill("Claude 5h", snapshot.claudeQuota?.fiveHourWindow(at: context.date), at: context.date)
                    quotaPill("7d", snapshot.claudeQuota?.sevenDayWindow(at: context.date), at: context.date)
                    quotaPill("Codex 5h", snapshot.codexQuota?.fiveHourWindow(at: context.date), at: context.date)
                    quotaPill("7d", snapshot.codexQuota?.sevenDayWindow(at: context.date), at: context.date)
                }
            }

            if let cacheRatio = snapshot.cacheHitRatio {
                let pct = Int((cacheRatio * 100).rounded())
                Label("Cache Hit \(pct)%", systemImage: "bolt.shield")
                    .help("Prompt tokens served from cache in the last five hours")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(pct >= 75 ? .green : .orange)
            } else {
                Label("Cache Hit —", systemImage: "bolt.shield")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let statusBanner {
                Text(statusBanner)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(statusBanner)
            }

            Button("Import T3 (Read-Only)") {
                onImportT3()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    @ViewBuilder
    private func quotaPill(_ label: String, _ window: QuotaWindow?, at now: Date) -> some View {
        if let window {
            let projected = window.projectedUtilization(at: now)
            let color: Color = window.utilization >= 0.8 ? .red : ((projected ?? 0) >= 1 ? .orange : .secondary)
            Text("\(label): \(percent(window.utilization))" + (projected.map { " → \(percent($0))" } ?? ""))
                .font(.caption.monospacedDigit())
                .foregroundStyle(color)
                .help([
                    projected.map { "At this pace \(percent($0)) is used by the reset." },
                    window.resetsAt.map { "Resets \($0.formatted(.relative(presentation: .named)))." }
                ].compactMap(\.self).joined(separator: " "))
        } else {
            Text("\(label): —")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }
}
