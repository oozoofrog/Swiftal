import SwiftalCore

/// GPU pan / uniform-zoom group. Content is laid out once inside the group's frame and mapped on the GPU
/// as `origin + (p - origin) * scale + offset` (origin = frame origin), clipped to the frame.
///
/// `offset` / `scale` are the declared defaults. Change them at runtime with
/// `SwiftalHostView.setTransform(id:offset:scale:)` / `SwiftalEngine.setTransform(_:forGroup:)` for zero
/// layout passes; a runtime value persists across relayouts until the declared value itself changes.
/// With `interactive: true` the engine pans on drag / two-finger scroll and zooms on pinch / ⌘-scroll
/// (around the pointer) by itself, also without layout. Hit-testing inverts the transform.
public struct TransformGroup<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let id: String
    public let offset: Point2D
    public let scale: Float
    public let interactive: Bool
    public let scaleRange: ClosedRange<Float>
    public let content: Content

    public init(id: String, offset: Point2D = .zero, scale: Float = 1, interactive: Bool = false,
                scaleRange: ClosedRange<Float> = 0.1...16, @ViewBuilder content: () -> Content) {
        self.id = id
        self.offset = offset
        self.scale = scale
        self.interactive = interactive
        self.scaleRange = scaleRange
        self.content = content()
    }
}

extension TransformGroup: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let nodeID = context.nodeID(.transform)
        var children = [LayoutNode]()
        resolveView(content, context.scoped(nodeID), into: &children)
        let body = ZStackNode(id: Identity.mix(nodeID, NodeTag.implicitGroup.rawValue), alignment: .topLeading,
                              children: children)
        let panZoom = interactive ? PanZoomSpec(id: id, minScale: scaleRange.lowerBound, maxScale: scaleRange.upperBound) : nil
        nodes.append(TransformNode(id: nodeID, groupID: id, declared: GroupTransform(offset: offset, scale: scale),
                                   panZoom: panZoom, child: body))
    }
}

final class TransformNode: LayoutNode {
    let child: LayoutNode
    let groupID: String
    let declared: GroupTransform
    let panZoom: PanZoomSpec?

    init(id: UInt64, groupID: String, declared: GroupTransform, panZoom: PanZoomSpec?, child: LayoutNode) {
        self.child = child
        self.groupID = groupID
        self.declared = declared
        self.panZoom = panZoom
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { true }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let ideal = child.measure(proposal)
        return Size2D(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
    }

    override func place(in rect: Rect2D) {
        frame = rect
        child.place(in: rect)
    }

    override func emit(_ emitter: Emitter) {
        if let panZoom {
            // Background region in the parent space: children (topmost) win, empty canvas pans / zooms.
            var handlers = InteractionHandlers()
            handlers.panZoom = panZoom
            emitter.addHitRegion(nodeID: Identity.mix(id, NodeTag.interaction.rawValue), frame: frame, handlers: handlers)
        }
        let groupId = emitter.allocateSpace()
        emitter.transformRegions.append(TransformRegionInfo(
            id: groupID, groupId: groupId, frame: frame, declared: declared,
            parentGroup: UInt16(truncatingIfNeeded: emitter.space), clipRect: emitter.clip, clips: true,
            zIndex: emitter.zIndex))
        emitter.within(space: groupId) { child.emit(emitter) }
    }
}

/// Texture-backed image (`.image` primitive) drawn from `SwiftalTextureRegistry` by `textureKey.name`.
/// Registry updates re-render with zero layout passes. Fills its proposal like a shape.
public struct ImageView: SwiftalView {
    public typealias Body = Never
    public let textureKey: TextureKey
    public let contentMode: ImageContentMode
    public let cornerRadius: Float
    public let tint: ColorRGBA
    public let uvRect: Rect2D

    public init(textureKey: TextureKey, contentMode: ImageContentMode = .fit, cornerRadius: Float = 0,
                tint: ColorRGBA = .white, uvRect: Rect2D = Rect2D(x: 0, y: 0, width: 1, height: 1)) {
        self.textureKey = textureKey
        self.contentMode = contentMode
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.uvRect = uvRect
    }
}

/// Alias matching the `SwiftalImage` naming used by host integrations.
public typealias SwiftalImage = ImageView

extension ImageView: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        var template = RenderPrimitive(frame: .zero, kind: .image, fill: tint, cornerRadius: cornerRadius,
                                       param0: uvRect.x, param1: uvRect.y, param2: uvRect.width,
                                       param3: uvRect.height).with(texture: textureKey)
        template.contentMode = contentMode
        nodes.append(ShapeNode(
            id: context.nodeID(.image),
            template: template,
            sizing: .fill(ideal: Size2D(width: 100, height: 100))
        ))
    }
}

// MARK: - Shadow / gradient modifier nodes

/// `.shadow(...)`: casts a soft shadow from the view's own full-frame background shape (or its frame).
final class ShadowNode: LayoutNode {
    let color: ColorRGBA
    let radius: Float
    let offset: Point2D
    let child: LayoutNode

    init(id: UInt64, color: ColorRGBA, radius: Float, offset: Point2D, child: LayoutNode) {
        self.color = color
        self.radius = radius
        self.offset = offset
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { child.isFlexible(axis) }
    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D { child.measure(proposal) }
    override func place(in rect: Rect2D) {
        frame = rect
        child.place(in: rect)
    }

    override func emit(_ emitter: Emitter) {
        let start = emitter.primitives.count
        child.emit(emitter)
        let caster = emitter.primitives[start...].first {
            $0.frame == frame && ($0.kind == .roundedRect || $0.kind == .chamferRect || $0.kind == .circle
                                  || $0.kind == .glassPanel || $0.kind == .image)
        }
        var shadow = RenderPrimitive.shadow(for: caster?.frame ?? frame, kind: caster?.kind ?? .roundedRect,
                                            cornerRadius: caster?.cornerRadius ?? 0, color: color, radius: radius,
                                            offsetX: offset.x, offsetY: offset.y)
        if caster?.kind == .circle {
            let side = min(frame.width, frame.height)
            shadow.frame = Rect2D(x: frame.midX - side / 2 + offset.x, y: frame.midY - side / 2 + offset.y,
                                  width: side, height: side)
        }
        shadow.clipRect = emitter.clip
        shadow.opacity = emitter.opacity
        shadow.zIndex = emitter.zIndex
        shadow.nodeID = id
        shadow.scrollGroup = emitter.space
        emitter.primitives.insert(shadow, at: start)
    }
}

/// `.linearGradient(...)`: applies a gradient to the view's own full-frame fills, or paints one behind it.
final class GradientNode: LayoutNode {
    let gradient: LinearGradient
    let child: LayoutNode

    init(id: UInt64, gradient: LinearGradient, child: LayoutNode) {
        self.gradient = gradient
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { child.isFlexible(axis) }
    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D { child.measure(proposal) }
    override func place(in rect: Rect2D) {
        frame = rect
        child.place(in: rect)
    }

    override func emit(_ emitter: Emitter) {
        let start = emitter.primitives.count
        child.emit(emitter)
        var applied = false
        for index in start..<emitter.primitives.count {
            let kind = emitter.primitives[index].kind
            guard kind == .roundedRect || kind == .chamferRect || kind == .circle || kind == .glassPanel,
                  emitter.primitives[index].fill.a > 0, frameMatches(emitter.primitives[index]) else { continue }
            emitter.primitives[index].gradient = gradient
            emitter.primitives[index].fill = gradient.startColor
            applied = true
        }
        if !applied {
            var backdrop = RenderPrimitive(
                frame: frame, kind: .roundedRect, fill: gradient.startColor, opacity: emitter.opacity,
                clipRect: emitter.clip, zIndex: emitter.zIndex, nodeID: id, scrollGroup: emitter.space)
            backdrop.gradient = gradient
            emitter.primitives.insert(backdrop, at: start)
        }
    }

    private func frameMatches(_ primitive: RenderPrimitive) -> Bool {
        if primitive.frame == frame { return true }
        guard primitive.kind == .circle else { return false }
        return abs(primitive.frame.midX - frame.midX) < 0.5 && abs(primitive.frame.midY - frame.midY) < 0.5
    }
}
