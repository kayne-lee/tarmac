import AppKit
import SwiftUI
import TarmacCore

/// Recursive AppKit `NSSplitView` host that renders a `SplitNode` tree from the live views in
/// `PaneViewControllerRegistry`.
struct SplitContainerView: NSViewRepresentable {
    let splitState: WindowSplitState
    let rootNode: SplitNode
    let zoomedPaneId: UUID?

    func makeNSView(context: Context) -> SplitHostNSView {
        SplitHostNSView(splitState: splitState)
    }

    func updateNSView(_ nsView: SplitHostNSView, context: Context) {
        nsView.show(rootNode, zoomedPaneId: zoomedPaneId)
    }
}

final class SplitHostNSView: NSView {
    private let splitState: WindowSplitState
    private var shownKey: String?
    private var splitViews: [UUID: PaneSplitView] = [:]

    init(splitState: WindowSplitState) {
        self.splitState = splitState
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        if bounds.width > 0 { splitState.containerWidth = Double(bounds.width) }
    }

    /// Moves views only when the arrangement changed, so updates keep focus and divider positions.
    func show(_ root: SplitNode, zoomedPaneId: UUID?) {
        let zoomed = zoomedPaneId.flatMap { root.leaf(withId: $0) }.map(SplitNode.leaf)
        let node = zoomed ?? root
        guard node.layoutKey != shownKey else { return }
        shownKey = node.layoutKey

        // Moving a view takes the keyboard focus away from it.
        var responder = window?.firstResponder as? NSView
        if let editor = responder as? NSTextView, editor.isFieldEditor { responder = editor.delegate as? NSView }

        subviews.forEach { $0.removeFromSuperview() }
        let content = view(for: node)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)

        splitState.registry.prune(keeping: Set(root.allLeaves.map(\.id)))
        splitViews = splitViews.filter { root.layoutKey.contains($0.key.uuidString) }
        // A split moved the focus to the new pane, whose prompt field takes the keyboard itself.
        if let responder, splitState.registry.paneId(containing: responder) == splitState.focusedPaneId {
            window?.makeFirstResponder(responder)
        }
    }

    private func view(for node: SplitNode) -> NSView {
        switch node {
        case let .leaf(pane):
            return splitState.registry.view(for: pane.id, splitState: splitState)
        case let .split(id, axis, ratio, first, second):
            let splitView = splitViews[id] ?? PaneSplitView(axis: axis, ratio: ratio)
            splitViews[id] = splitView
            splitView.subviews.forEach { $0.removeFromSuperview() }
            splitView.minimums = axis == .horizontal
                ? (SplitLayoutGuardrails.minimumRequiredWidth(for: first), SplitLayoutGuardrails.minimumRequiredWidth(for: second))
                : (120, 120)
            for child in [view(for: first), view(for: second)] {
                child.autoresizingMask = []
                splitView.addArrangedSubview(child)
            }
            // Unlike `adjustSubviews()`, this asks the delegate, which knows the ratio and the minimums.
            splitView.resizeSubviews(withOldSize: splitView.bounds.size)
            return splitView
        }
    }
}

/// Two panes with a divider that keeps its relative position and stops at the minimum sizes.
private final class PaneSplitView: NSSplitView, NSSplitViewDelegate {
    var minimums: (first: Double, second: Double) = (0, 0)
    private var ratio: Double

    init(axis: SplitAxis, ratio: Double) {
        self.ratio = ratio
        super.init(frame: .zero)
        isVertical = axis == .horizontal // A vertical divider puts the panes side by side.
        dividerStyle = .thin
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private var available: Double {
        Double((isVertical ? bounds.width : bounds.height) - dividerThickness)
    }

    private func clamped(_ position: Double) -> Double {
        max(min(position, available - minimums.second), minimums.first)
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        guard subviews.count == 2, available > 0 else { return }
        let first = min(clamped((available * ratio).rounded()), available)
        let second = first + Double(dividerThickness)
        if isVertical {
            arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: first, height: bounds.height)
            arrangedSubviews[1].frame = NSRect(x: second, y: 0, width: available - first, height: bounds.height)
        } else {
            arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: first)
            arrangedSubviews[1].frame = NSRect(x: 0, y: second, width: bounds.width, height: available - first)
        }
    }

    func splitView(_ splitView: NSSplitView, constrainSplitPosition position: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let position = clamped(position)
        // Only a drag gets here; remember it for the next resize.
        if available > 0 { ratio = position / available }
        return position
    }
}
