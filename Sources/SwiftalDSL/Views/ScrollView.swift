import SwiftalCore

/// Independently clipped scrolling region. Every `ScrollView` gets its own GPU coordinate space
/// (`scrollGroup`) whose `(x, y)` offset lives in `SwiftalEngine` / the renderer and changes with zero
/// layout passes. Offsets persist across relayouts by `id` (defaults to the view's structural identity).
/// Wheel / trackpad scrolling is routed to the topmost region under the pointer that can scroll.
public struct ScrollView<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let content: Content
    public let axes: ScrollAxis
    public let id: String?

    /// Vertical scroll view (v0.6 source compatible).
    public init(@ViewBuilder content: () -> Content) {
        self.init(.vertical, id: nil, content: content)
    }

    public init(_ axes: ScrollAxis, id: String? = nil, @ViewBuilder content: () -> Content) {
        self.axes = axes.isEmpty ? .vertical : axes
        self.id = id
        self.content = content()
    }

    public init(axes: ScrollAxis, id: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(axes, id: id, content: content)
    }
}

extension ScrollView: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let nodeID = context.nodeID(.scroll)
        var children = [LayoutNode]()
        resolveView(content, context.scoped(nodeID), into: &children)
        let horizontalOnly = axes == .horizontal
        let body = StackNode(id: nodeID, axis: horizontalOnly ? .horizontal : .vertical,
                             alignment: horizontalOnly ? AxisAlignment(VerticalAlignment.top)
                                                       : AxisAlignment(HorizontalAlignment.leading),
                             spacing: 0, children: children)
        let regionID = id ?? "scroll-" + String(nodeID, radix: 16)
        nodes.append(ScrollNode(id: nodeID, regionID: regionID, axes: axes, child: body))
    }
}

final class ScrollNode: LayoutNode {
    let child: LayoutNode
    let regionID: String
    let axes: ScrollAxis

    init(id: UInt64, regionID: String, axes: ScrollAxis, child: LayoutNode) {
        self.child = child
        self.regionID = regionID
        self.axes = axes
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool {
        // Vertical and two-axis regions fill both axes (v0.6); horizontal strips hug their content height.
        axes == .horizontal ? axis == .horizontal : true
    }

    private func contentProposal(_ proposal: ProposedSize) -> ProposedSize {
        ProposedSize(width: axes.contains(.horizontal) ? nil : proposal.width,
                     height: axes.contains(.vertical) ? nil : proposal.height)
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let ideal = child.measure(contentProposal(proposal))
        if axes == .horizontal {
            return Size2D(width: proposal.width ?? ideal.width, height: ideal.height)
        }
        return Size2D(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
    }

    override func place(in rect: Rect2D) {
        frame = rect
        let size = child.measure(contentProposal(ProposedSize(rect.size)))
        child.place(in: Rect2D(origin: rect.origin, size: size))
    }

    override func emit(_ emitter: Emitter) {
        let groupId = emitter.allocateSpace()
        let content = child.frame.size
        emitter.scrollRegions.append(ScrollRegionInfo(
            id: regionID, groupId: groupId, viewport: frame, contentSize: content, axes: emitter.inert ? [] : axes,
            parentGroup: UInt16(truncatingIfNeeded: emitter.space), clipRect: emitter.clip,
            zIndex: emitter.zIndex, order: emitter.scrollRegions.count))
        if emitter.scrollRegions.count == 1 {
            // Legacy single-region geometry (`RenderScene.scrollViewport` / `scrollContentHeight`).
            emitter.scrollViewport = frame
            emitter.scrollContentHeight = content.height
        }
        emitter.within(space: groupId) { child.emit(emitter) }
    }
}
