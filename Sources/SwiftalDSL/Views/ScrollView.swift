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

extension ScrollView {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        let nodeID = context.nodeID(.scroll)
        var children = [LayoutNode]()
        await resolveView(content, context.scoped(nodeID), into: &children)
        let horizontalOnly = axes == .horizontal
        let body = StackNode(id: nodeID, axis: horizontalOnly ? .horizontal : .vertical,
                             alignment: horizontalOnly ? AxisAlignment(VerticalAlignment.top)
                                                       : AxisAlignment(HorizontalAlignment.leading),
                             spacing: 0, children: children)
        let regionID = id ?? "scroll-" + String(nodeID, radix: 16)
        nodes.append(ScrollNode(id: nodeID, regionID: regionID, axes: axes, child: body))
    }
}

final class ScrollNode: WrapperNode {
    let regionID: String
    let axes: ScrollAxis

    init(id: UInt64, regionID: String, axes: ScrollAxis, child: LayoutNode) {
        self.regionID = regionID
        self.axes = axes
        // Vertical and two-axis regions fill both axes (v0.6); horizontal strips hug their content height.
        super.init(id: id, flexible: axes == .horizontal ? .horizontal : .both, child: child)
    }

    private func contentProposal(_ proposal: ProposedSize) -> ProposedSize {
        ProposedSize(width: axes.contains(.horizontal) ? nil : proposal.width,
                     height: axes.contains(.vertical) ? nil : proposal.height)
    }

    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D {
        let ideal = await child.measure(contentProposal(proposal))
        if axes == .horizontal {
            return Size2D(width: proposal.width ?? ideal.width, height: ideal.height)
        }
        return Size2D(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
    }

    override func placeChildren(in rect: Rect2D) async {
        let size = await child.measure(contentProposal(ProposedSize(rect.size)))
        await child.place(in: Rect2D(origin: rect.origin, size: size))
    }

    override func emitChildren(_ emitter: Emitter) async {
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
        let outer = emitter.enter(space: groupId)
        await child.emit(emitter)
        emitter.leave(to: outer)
    }
}
