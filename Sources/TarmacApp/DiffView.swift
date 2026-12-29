import SwiftUI
import TarmacCore

/// What a session changed: side by side, or unified in panes too narrow for two columns.
struct DiffView: View {
    let store: TarmacWorkspaceStore
    let session: SessionRecord

    @State private var lines: [DiffLine]?
    @State private var rows: [DiffRow] = []
    @State private var errorText: String?

    private struct Trigger: Equatable {
        let sessionId: String
        let updatedAt: Date
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if SplitLayoutGuardrails.diffLayoutStyle(forPaneWidth: proxy.size.width) == .sideBySide {
                        ForEach(rows.indices, id: \.self) { index in
                            let row = rows[index]
                            if let line = row.left, line.kind == .file || line.kind == .hunk {
                                cell(line, number: nil)
                            } else {
                                HStack(alignment: .top, spacing: 1) {
                                    cell(row.left, number: row.left?.oldNumber)
                                    cell(row.right, number: row.right?.newNumber)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else {
                        ForEach((lines ?? []).indices, id: \.self) { index in
                            let line = lines![index]
                            cell(line, number: line.newNumber ?? line.oldNumber)
                        }
                    }
                }
                .textSelection(.enabled)
            }
        }
        .overlay {
            if let errorText {
                Text(errorText).foregroundStyle(.secondary).padding()
            } else if lines == nil {
                ProgressView()
            } else if rows.isEmpty {
                Text("No changes").foregroundStyle(.secondary)
            }
        }
        // `updatedAt` moves when a turn ends, which is when the changes are worth reading again.
        .task(id: Trigger(sessionId: session.id, updatedAt: session.updatedAt)) { await load() }
    }

    private func load() async {
        guard let database = store.database else { return }
        let session = session
        do {
            let loaded = try await Task.detached {
                let request = try database.launchRequest(sessionId: session.id)
                let root = try database.fetchProjects().first { $0.id == session.projectId }?.rootPath
                let lines = try WorktreeDiff.load(
                    directory: request.workingDirectory, projectRoot: root ?? request.workingDirectory
                )
                return (lines, WorktreeDiff.sideBySide(lines))
            }.value
            guard !Task.isCancelled else { return }
            (lines, rows) = loaded
            errorText = nil
        } catch {
            guard !Task.isCancelled else { return }
            (lines, rows) = ([], [])
            errorText = error.localizedDescription
        }
    }

    private func cell(_ line: DiffLine?, number: Int?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if line?.kind != .file, line?.kind != .hunk {
                Text(number.map(String.init) ?? "")
                    .foregroundStyle(.tertiary)
                    .frame(width: 40, alignment: .trailing)
            }
            // The sign keeps added and removed lines apart without relying on color.
            Text(sign(line?.kind) + (line?.text ?? ""))
                .fontWeight(line?.kind == .file ? .bold : nil)
                .foregroundStyle(line?.kind == .hunk ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption.monospaced())
        .padding(.horizontal, 6)
        .padding(.vertical, line?.kind == .file ? 6 : 1)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(background(line?.kind))
    }

    private func sign(_ kind: DiffLine.Kind?) -> String {
        switch kind {
        case .added: "+ "
        case .removed: "- "
        case .context: "  "
        case .file, .hunk, nil: ""
        }
    }

    private func background(_ kind: DiffLine.Kind?) -> Color {
        switch kind {
        case .added: .green.opacity(0.14)
        case .removed: .red.opacity(0.14)
        case .file: .secondary.opacity(0.18)
        case .hunk: .secondary.opacity(0.08)
        case .context, nil: .clear
        }
    }
}
