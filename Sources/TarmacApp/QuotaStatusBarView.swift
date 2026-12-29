import SwiftUI
import TarmacCore

struct QuotaStatusBarView: View {
    let snapshot: AttentionInboxSnapshot
    let statusBanner: String?
    let onImportT3: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            quotaPill(label: "Claude 5h", utilization: snapshot.claudeQuota?.fiveHourUtilization)
            quotaPill(label: "Codex 5h", utilization: snapshot.codexQuota?.fiveHourUtilization)

            if let cacheRatio = snapshot.cacheHitRatio {
                let pct = Int((cacheRatio * 100).rounded())
                Label("Cache Hit \(pct)%", systemImage: "bolt.shield")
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
    private func quotaPill(label: String, utilization: Double?) -> some View {
        if let utilization {
            let pct = Int((utilization * 100).rounded())
            let color: Color = pct >= 80 ? .red : (pct >= 60 ? .orange : .secondary)
            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text("\(label): \(pct)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(color)
            }
        } else {
            Text("\(label): —")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
    }
}
