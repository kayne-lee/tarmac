import AppKit
import SwiftUI
import TarmacCore

/// Recursive AppKit `NSSplitView` host that renders a `SplitNode` tree while preserving
/// live `PaneHostViewController` instances from `PaneViewControllerRegistry`.
struct SplitContainerView: NSViewRepresentable {
    let rootNode: SplitNode
    let zoomedPaneId: UUID?
    let focusedPaneId: UUID
    let store: TarmacWorkspaceStore
    let registry: PaneViewControllerRegistry
    let onFocusPane: (UUID) -> Void
    let onToggleTerminal: (UUID, PaneDisplayMode) -> Void
    let onClosePane: (UUID) -> Void
    let onContainerWidthChange: (Double) -> Void

    func makeNSView(context: Context) -> SplitHostNSView {
        let host = SplitHostNSView()
        host.onWidthChange = onContainerWidthChange
        return host
    }

    func updateNSView(_ nsView: SplitHostNSView, context: Context) {
        nsView.onWidthChange = onContainerWidthChange

        let effectiveNode: SplitNode
        if let zoomedPaneId, let zoomedLeaf = rootNode.leaf(withId: zoomedPaneId) {
            effectiveNode = .leaf(zoomedLeaf)
        } else {
            effectiveNode = rootNode
        }

        let activeIds = Set(rootNode.allLeaves.map(\.id))
        registry.prune(keeping: activeIds)

        let builtView = buildView(for: effectiveNode)
        nsView.setContentView(builtView)
    }

    private func buildView(for node: SplitNode) -> NSView {
        switch node {
        case let .leaf(pane):
            let controller = registry.controller(
                for: pane,
                store: store,
                isFocused: pane.id == focusedPaneId,
                onFocus: onFocusPane,
                onToggleTerminal: onToggleTerminal,
                onClose: onClosePane
            )
            return controller.view

        case let .split(_, axis, _, first, second):
            let splitView = NSSplitView()
            splitView.isVertical = (axis == .horizontal) // NSSplitView.isVertical = vertical divider (left/right)
            splitView.dividerStyle = .thin
            splitView.translatesAutoresizingMaskIntoConstraints = false

            let firstView = buildView(for: first)
            let secondView = buildView(for: second)
            firstView.removeFromSuperview()
            secondView.removeFromSuperview()

            splitView.addArrangedSubview(firstView)
            splitView.addArrangedSubview(secondView)
            splitView.adjustSubviews()
            return splitView
        }
    }
}

final class SplitHostNSView: NSView {
    var onWidthChange: ((Double) -> Void)?
    private var currentContent: NSView?

    override func layout() {
        super.layout()
        let width = Double(bounds.width)
        if width > 0 {
            onWidthChange?(width)
        }
    }

    func setContentView(_ newView: NSView) {
        if currentContent === newView {
            return
        }
        currentContent?.removeFromSuperview()
        newView.removeFromSuperview()
        newView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(newView)
        NSLayoutConstraint.activate([
            newView.leadingAnchor.constraint(equalTo: leadingAnchor),
            newView.trailingAnchor.constraint(equalTo: trailingAnchor),
            newView.topAnchor.constraint(equalTo: topAnchor),
            newView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        currentContent = newView
    }
}
