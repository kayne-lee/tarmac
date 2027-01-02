import Foundation

public enum SplitAxis: String, Codable, Sendable, Equatable {
    case horizontal // Side-by-side columns (Cmd+D)
    case vertical   // Top-and-bottom rows (Cmd+Shift+D)
}

public enum PaneDisplayMode: String, Codable, Sendable, Equatable {
    case chat
    case diff
    case terminalShell   // Cmd+T: live Ghostty worktree companion shell
    case terminalResume  // Cmd+Shift+T: turn-boundary --resume handoff in Ghostty
}

public enum DiffLayoutStyle: String, Sendable, Equatable {
    case sideBySide
    case unified
}

public struct PaneLeaf: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sessionId: String?
    public var mode: PaneDisplayMode

    public init(
        id: UUID = UUID(),
        sessionId: String? = nil,
        mode: PaneDisplayMode = .chat
    ) {
        self.id = id
        self.sessionId = sessionId
        self.mode = mode
    }
}

public indirect enum SplitNode: Codable, Sendable, Equatable {
    case leaf(PaneLeaf)
    case split(id: UUID, axis: SplitAxis, ratio: Double, first: SplitNode, second: SplitNode)

    public var allLeaves: [PaneLeaf] {
        switch self {
        case let .leaf(pane):
            return [pane]
        case let .split(_, _, _, first, second):
            return first.allLeaves + second.allLeaves
        }
    }

    /// Changes only when panes are added, removed or moved, not with what they show.
    public var layoutKey: String {
        switch self {
        case let .leaf(pane): return pane.id.uuidString
        case let .split(id, _, _, first, second): return "(\(id) \(first.layoutKey) \(second.layoutKey))"
        }
    }

    public func leaf(withId id: UUID) -> PaneLeaf? {
        allLeaves.first { $0.id == id }
    }
}

public enum PaneDirection: Sendable {
    case left, right, up, down
}

/// Geometry guardrails keeping rendered chat, Markdown tables, and diffs readable.
public enum SplitLayoutGuardrails {
    public static let minimumPaneWidth: Double = 450.0
    public static let sideBySideDiffMinWidth: Double = 600.0

    /// Automatically falls back to unified diff rendering below 600pt pane width.
    public static func diffLayoutStyle(forPaneWidth width: Double) -> DiffLayoutStyle {
        width < sideBySideDiffMinWidth ? .unified : .sideBySide
    }

    /// Computes the minimum total horizontal width required so every leaf meets `>= 450pt`.
    public static func minimumRequiredWidth(for node: SplitNode) -> Double {
        switch node {
        case .leaf:
            return minimumPaneWidth
        case let .split(_, axis, _, first, second):
            switch axis {
            case .horizontal:
                return minimumRequiredWidth(for: first) + 1 + minimumRequiredWidth(for: second) // 1 for the divider
            case .vertical:
                return max(minimumRequiredWidth(for: first), minimumRequiredWidth(for: second))
            }
        }
    }
}

public enum SplitLayoutError: Error, LocalizedError, Sendable, Equatable {
    case paneNotFound(UUID)
    case belowMinimumWidth(required: Double, available: Double)

    public var errorDescription: String? {
        switch self {
        case .paneNotFound:
            return "Target pane could not be found in split tree"
        case let .belowMinimumWidth(required, available):
            return "Cannot split horizontally: needs \(Int(required))pt (≥450pt/pane), only \(Int(available))pt available. Use Cmd+N for a new window."
        }
    }
}

/// Pure functional binary split tree engine for bounded splits, zoom, and terminal handoff.
public enum SplitLayoutEngine {
    public static func split(
        root: SplitNode,
        targetPaneId: UUID,
        axis: SplitAxis,
        newSessionId: String? = nil,
        containerWidth: Double
    ) throws -> (root: SplitNode, newPaneId: UUID) {
        let newPane = PaneLeaf(sessionId: newSessionId, mode: .chat)
        guard let proposed = inserting(newPane, nextTo: targetPaneId, axis: axis, in: root) else {
            throw SplitLayoutError.paneNotFound(targetPaneId)
        }

        if axis == .horizontal {
            let required = SplitLayoutGuardrails.minimumRequiredWidth(for: proposed)
            if required > containerWidth {
                throw SplitLayoutError.belowMinimumWidth(required: required, available: containerWidth)
            }
        }

        return (proposed, newPane.id)
    }

    public static func close(root: SplitNode, paneId: UUID) -> SplitNode? {
        switch root {
        case let .leaf(pane):
            return pane.id == paneId ? nil : root
        case let .split(id, axis, ratio, first, second):
            let newFirst = close(root: first, paneId: paneId)
            let newSecond = close(root: second, paneId: paneId)
            switch (newFirst, newSecond) {
            case (nil, nil):
                return nil
            case let (remaining?, nil):
                return remaining
            case let (nil, remaining?):
                return remaining
            case let (f?, s?):
                return .split(id: id, axis: axis, ratio: ratio, first: f, second: s)
            }
        }
    }

    public static func updatingLeaf(
        in root: SplitNode,
        paneId: UUID,
        transform: (PaneLeaf) -> PaneLeaf
    ) -> SplitNode {
        switch root {
        case let .leaf(pane):
            return pane.id == paneId ? .leaf(transform(pane)) : root
        case let .split(id, axis, ratio, first, second):
            return .split(
                id: id,
                axis: axis,
                ratio: ratio,
                first: updatingLeaf(in: first, paneId: paneId, transform: transform),
                second: updatingLeaf(in: second, paneId: paneId, transform: transform)
            )
        }
    }

    public static func toggleZoom(currentZoomedPaneId: UUID?, targetPaneId: UUID) -> UUID? {
        currentZoomedPaneId == targetPaneId ? nil : targetPaneId
    }

    /// The CLI command that continues a session. Nil when there is nothing to resume, because a
    /// bare `claude` would silently start a new session.
    public static func resumeCommand(
        for request: LaunchSessionRequest,
        settings: ProviderSettings = ProviderSettings(),
        shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    ) -> String? {
        guard let nativeId = request.nativeSessionId, !nativeId.isEmpty else { return nil }
        // Keep model and effort: changing either would throw away the warm prompt cache.
        var command: [String]
        switch request.provider {
        case .claude:
            command = ["env", "-u", "ANTHROPIC_API_KEY"] + (settings.home.map { ["CLAUDE_CONFIG_DIR=\($0)"] } ?? [])
            command += [settings.executable ?? "claude"] + settings.launchArgumentList
            command += ["--resume", nativeId, "--permission-mode", request.permissionMode.claudeMode]
            if let tokens = settings.validAutoCompactTokens { command += ["--autocompact", String(tokens)] }
            if !request.effortLevel.isEmpty { command += ["--effort", request.effortLevel] }
        case .codex:
            command = settings.home.map { ["env", "CODEX_HOME=\($0)"] } ?? []
            command += [settings.executable ?? "codex"] + ["resume"] + settings.launchArgumentList + [nativeId]
            let policy = request.permissionMode.codexPolicy
            command += ["-c", "sandbox_mode=\(policy.sandbox)", "-c", "approval_policy=\(policy.approvals)"]
            command += ["-c", "approvals_reviewer=\(policy.reviewer)"]
            if !request.effortLevel.isEmpty { command += ["-c", "model_reasoning_effort=\(request.effortLevel)"] }
        }
        if !request.model.isEmpty { command += ["--model", request.model] }
        // Apps started from Finder have a bare PATH; the login shell knows where the CLIs are.
        return "\(shellQuoted(shell)) -lic \(shellQuoted("exec " + command.map(shellQuoted).joined(separator: " ")))"
    }

    /// The pane next to `paneId`, preferring the one that shares the longest edge with it.
    // shortcut: uses the ratios the panes were split with, not dragged dividers. Store drags in the tree if that picks wrong panes.
    public static func neighbor(of paneId: UUID, towards direction: PaneDirection, in root: SplitNode) -> UUID? {
        var frames: [(id: UUID, frame: CGRect)] = []
        func collect(_ node: SplitNode, _ rect: CGRect) {
            switch node {
            case let .leaf(pane):
                frames.append((pane.id, rect))
            case let .split(_, axis, ratio, first, second):
                let parts = axis == .horizontal
                    ? rect.divided(atDistance: rect.width * ratio, from: .minXEdge)
                    : rect.divided(atDistance: rect.height * ratio, from: .minYEdge)
                collect(first, parts.slice)
                collect(second, parts.remainder)
            }
        }
        collect(root, CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let from = frames.first(where: { $0.id == paneId })?.frame else { return nil }
        func sharedEdge(_ to: CGRect) -> Double {
            let (gap, overlap) = switch direction {
            case .left: (from.minX - to.maxX, min(from.maxY, to.maxY) - max(from.minY, to.minY))
            case .right: (to.minX - from.maxX, min(from.maxY, to.maxY) - max(from.minY, to.minY))
            case .up: (from.minY - to.maxY, min(from.maxX, to.maxX) - max(from.minX, to.minX))
            case .down: (to.minY - from.maxY, min(from.maxX, to.maxX) - max(from.minX, to.minX))
            }
            return abs(gap) < 1e-6 ? overlap : 0
        }
        let best = frames.max { sharedEdge($0.frame) < sharedEdge($1.frame) }
        return best.flatMap { sharedEdge($0.frame) > 1e-6 ? $0.id : nil }
    }

    private static func inserting(
        _ newPane: PaneLeaf,
        nextTo targetId: UUID,
        axis: SplitAxis,
        in node: SplitNode
    ) -> SplitNode? {
        switch node {
        case let .leaf(existing):
            guard existing.id == targetId else { return nil }
            return .split(
                id: UUID(),
                axis: axis,
                ratio: 0.5,
                first: .leaf(existing),
                second: .leaf(newPane)
            )
        case let .split(id, existingAxis, ratio, first, second):
            if let updatedFirst = inserting(newPane, nextTo: targetId, axis: axis, in: first) {
                return .split(id: id, axis: existingAxis, ratio: ratio, first: updatedFirst, second: second)
            }
            if let updatedSecond = inserting(newPane, nextTo: targetId, axis: axis, in: second) {
                return .split(id: id, axis: existingAxis, ratio: ratio, first: first, second: updatedSecond)
            }
            return nil
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
