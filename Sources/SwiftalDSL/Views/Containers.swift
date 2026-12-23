import SwiftalCore

/// Container drawing a chamfered (`.chamferRect`) card with border and outer glow behind its content.
///
/// Sized by its content (like `content.background(...)`); multiple children are stacked in an
/// implicit leading-aligned `VStack(spacing: 8)`. Add `.padding(_:)` inside for insets.
/// With empty content the card fills the proposed size.
public struct ChamferCard<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let cut: Float
    public let fill: ColorRGBA
    public let border: ColorRGBA
    public let borderWidth: Float
    public let glow: Float
    public let content: Content

    public init(
        cut: Float = 10,
        fill: ColorRGBA = .surface,
        border: ColorRGBA = .cyan,
        borderWidth: Float = 1,
        glow: Float = 0,
        @ViewBuilder content: () -> Content
    ) {
        self.cut = cut
        self.fill = fill
        self.border = border
        self.borderWidth = borderWidth
        self.glow = glow
        self.content = content()
    }
}

/// Liquid-glass container (`.glassPanel`; `param0` = specular, `param1` = tint opacity) behind its content.
/// Layout rules match `ChamferCard`.
public struct GlassPanel<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let cornerRadius: Float
    public let tint: ColorRGBA
    public let specular: Float
    public private(set) var profile: GlassProfile?
    public private(set) var appearance: GlassAppearance = .light
    /// Background sampling radius and maximum edge displacement, in points.
    public let blurRadius: Float
    public let refraction: Float
    /// Nonzero IDs join nearby panels in the same coordinate space, clip and z layer.
    /// The first panel paints the shared material behind all members.
    public let glassGroup: UInt32
    public let border: ColorRGBA
    public let content: Content

    /// Use a size-dependent optical profile with an optional tint above the filtered backdrop.
    public init(
        profile: GlassProfile,
        appearance: GlassAppearance = .light,
        cornerRadius: Float = 14,
        tint: ColorRGBA = .clear,
        specular: Float = 0.7,
        glassGroup: UInt32 = 0,
        border: ColorRGBA = .clear,
        @ViewBuilder content: () -> Content
    ) {
        self.init(cornerRadius: cornerRadius, tint: tint, specular: specular, blurRadius: 0,
                  refraction: 0, glassGroup: glassGroup, border: border, content: content)
        self.profile = profile
        self.appearance = appearance
    }

    public init(
        cornerRadius: Float = 14,
        tint: ColorRGBA = ColorRGBA.ground.opacity(0.6),
        specular: Float = 0.7,
        blurRadius: Float = 8,
        refraction: Float = 4,
        glassGroup: UInt32 = 0,
        border: ColorRGBA = ColorRGBA.cyan.opacity(0.45),
        @ViewBuilder content: () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.specular = specular
        self.blurRadius = blurRadius.isFinite ? max(0, blurRadius) : 0
        self.glassGroup = glassGroup
        self.refraction = refraction.isFinite ? max(0, refraction) : 0
        self.border = border
        self.content = content()
    }
}

extension ChamferCard {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        await resolveCard(
            context,
            content: content,
            template: RenderPrimitive(
                frame: .zero,
                kind: .chamferRect,
                fill: fill,
                borderColor: border,
                borderWidth: borderWidth,
                cornerRadius: cut,
                glowRadius: glow
            ),
            into: &nodes
        )
    }
}

extension GlassPanel {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        var panel = RenderPrimitive(
            frame: .zero, kind: .glassPanel, fill: tint, borderColor: border,
            borderWidth: border.a > 0 ? 1 : 0, cornerRadius: cornerRadius,
            param0: specular, param1: profile == nil ? tint.a : 1,
            param2: blurRadius, param3: refraction, streamID: glassGroup
        )
        panel.glassProfile = profile
        panel.glassAppearance = appearance
        await resolveCard(context, content: content, template: panel, into: &nodes)
    }
}

private func resolveCard<Content: SwiftalView>(
    _ context: ResolveContext,
    content: Content,
    template: RenderPrimitive,
    into nodes: inout [LayoutNode]
) async {
    let id = context.nodeID(.card)
    let background = ShapeNode(
        id: Identity.mix(id, NodeTag.cardBackground.rawValue),
        template: template,
        sizing: .fill(ideal: Size2D(width: 10, height: 10))
    )
    var inner = context
    inner.identity = id
    var children: [LayoutNode] = []
    await resolveView(content, inner, into: &children)
    let main: LayoutNode
    switch children.count {
    case 0:
        nodes.append(background)
        return
    case 1:
        main = children[0]
    default:
        main = StackNode(
            id: Identity.mix(id, NodeTag.cardContent.rawValue),
            axis: .vertical,
            alignment: .start,
            spacing: 8,
            children: children
        )
    }
    nodes.append(DecorationNode(id: id, main: main, decoration: background, inFront: false))
}
