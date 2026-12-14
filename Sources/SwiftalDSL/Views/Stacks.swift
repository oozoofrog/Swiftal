import SwiftalCore

/// Vertical stack: rigid children take their ideal height, flexible children (`Spacer`, shapes,
/// `frame(maxHeight:)`) share what remains.
public struct VStack<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let alignment: HorizontalAlignment
    public let spacing: Float
    public let content: Content

    public init(alignment: HorizontalAlignment = .center, spacing: Float = 8, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.spacing = spacing
        self.content = content()
    }
}

/// Horizontal stack: rigid children take their ideal width, flexible children share what remains.
public struct HStack<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let alignment: VerticalAlignment
    public let spacing: Float
    public let content: Content

    public init(alignment: VerticalAlignment = .center, spacing: Float = 8, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.spacing = spacing
        self.content = content()
    }
}

/// Overlapping stack; children are painted (and hit-tested) back to front.
public struct ZStack<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let alignment: Alignment
    public let content: Content

    public init(alignment: Alignment = .center, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.content = content()
    }
}

/// Flexible space along the enclosing stack's axis (both axes outside a stack).
public struct Spacer: SwiftalView {
    public typealias Body = Never
    public let minLength: Float

    public init(minLength: Float = 0) {
        self.minLength = minLength
    }
}

extension VStack: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let id = context.nodeID(.vstack)
        var children: [LayoutNode] = []
        var inner = context
        inner.identity = id
        resolveView(content, inner, into: &children)
        nodes.append(StackNode(id: id, axis: .vertical, alignment: AxisAlignment(alignment), spacing: spacing, children: children))
    }
}

extension HStack: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let id = context.nodeID(.hstack)
        var children: [LayoutNode] = []
        var inner = context
        inner.identity = id
        resolveView(content, inner, into: &children)
        nodes.append(StackNode(id: id, axis: .horizontal, alignment: AxisAlignment(alignment), spacing: spacing, children: children))
    }
}

extension ZStack: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let id = context.nodeID(.zstack)
        var children: [LayoutNode] = []
        var inner = context
        inner.identity = id
        resolveView(content, inner, into: &children)
        nodes.append(ZStackNode(id: id, alignment: alignment, children: children))
    }
}

extension Spacer: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(SpacerNode(id: context.nodeID(.spacer), minLength: minLength))
    }
}
