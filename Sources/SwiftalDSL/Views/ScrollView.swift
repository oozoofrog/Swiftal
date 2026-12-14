import SwiftalCore

/// One independently clipped vertical body per scene. Siblings remain fixed.
public struct ScrollView<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }
}

extension ScrollView: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let id = context.nodeID(.scroll)
        var children = [LayoutNode]()
        resolveView(content, context.scoped(id), into: &children)
        let body = StackNode(id: id, axis: .vertical, alignment: AxisAlignment(HorizontalAlignment.leading),
                             spacing: 0, children: children)
        nodes.append(ScrollNode(id: id, child: body))
    }
}

private final class ScrollNode: LayoutNode {
    let child: LayoutNode

    init(id: UInt64, child: LayoutNode) {
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { true }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let ideal = child.measure(ProposedSize(width: proposal.width, height: nil))
        return Size2D(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
    }

    override func place(in rect: Rect2D) {
        frame = rect
        let size = child.measure(ProposedSize(width: rect.width, height: nil))
        child.place(in: Rect2D(origin: rect.origin, size: size))
    }

    override func emit(_ emitter: Emitter) {
        let saved = emitter.clip
        emitter.clip = saved.intersected(with: frame)
        emitter.scrollViewport = frame
        emitter.scrollContentHeight = child.frame.height
        let p = emitter.primitives.count, t = emitter.textRuns.count
        let h = emitter.hitRegions.count, a = emitter.accessibilityNodes.count
        child.emit(emitter)
        for i in p..<emitter.primitives.count { emitter.primitives[i].scrollGroup = 1 }
        for i in t..<emitter.textRuns.count { emitter.textRuns[i].scrollGroup = 1 }
        for i in h..<emitter.hitRegions.count { emitter.hitRegions[i].scrollGroup = 1 }
        for i in a..<emitter.accessibilityNodes.count { emitter.accessibilityNodes[i].scrollGroup = 1 }
        emitter.clip = saved
    }
}
