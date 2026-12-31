import SwiftalCore

/// A view with one fluent modifier applied. Modifiers on a multi-view list (`ForEach`, `TupleView`)
/// apply to each element, like SwiftUI's `Group`.
public struct ModifiedContent<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    @usableFromInline let content: Content
    @usableFromInline let modifier: ViewModifierKind

    @inlinable
    init(content: Content, modifier: ViewModifierKind) {
        self.content = content
        self.modifier = modifier
    }
}

/// A rounded rect behind or in front of a view.
@usableFromInline
struct DecorationShape: Sendable {
    @usableFromInline var fill, border: ColorRGBA
    @usableFromInline var borderWidth, cornerRadius, glowRadius: Float
    @usableFromInline var inFront: Bool

    @inlinable
    init(fill: ColorRGBA = .clear, border: ColorRGBA = .clear, borderWidth: Float = 0, cornerRadius: Float = 0,
         glowRadius: Float = 0, inFront: Bool = false) {
        self.fill = fill
        self.border = border
        self.borderWidth = borderWidth
        self.cornerRadius = cornerRadius
        self.glowRadius = glowRadius
        self.inFront = inFront
    }
}

// Every modifier in a chain copies the ones before it, so large payloads are boxed or reduced.
@usableFromInline
enum ViewModifierKind: Sendable {
    // Environment / identity (no layout node of their own).
    case foreground(ColorRGBA)
    case font(FontSpec)
    case lineLimit(Int?)
    case truncation(TextTruncationMode)
    case minimumScale(Float)
    indirect case accessibility(AccessibilityNode)
    case focus(String, (@MainActor @Sendable () -> Void)?, (@MainActor @Sendable (Int) -> Void)?)
    case cursor(PointerCursor)
    case tracking(Float)
    case textAlignment(TextAlignment)
    case identity(UInt64)
    // Layout & decoration.
    case padding(EdgeInsets)
    case frame(FrameSpec)
    case shape(DecorationShape)
    case backgroundView(AnySwiftalView)
    case overlayView(AnySwiftalView)
    case chamfer(cut: Float, border: ColorRGBA, borderWidth: Float)
    // Emit-state effects.
    case opacity(Float)
    case clipped
    case inert(Bool)
    case zIndex(Int32)
    case shadow(color: ColorRGBA, radius: Float, offset: Point2D)
    case gradient(LinearGradient)
    // Interaction.
    case onTap(@MainActor @Sendable () -> Void)
    case onHover(@MainActor @Sendable (Bool) -> Void)
    indirect case interaction(InteractionHandlers)
}

// Inlinable, so that the module of the client gets specialized code. The generic code looks up the metadata of every
// modified type and copies the content through its value witnesses, for every view of every pass.
extension SwiftalView {
    @inlinable
    func modifier(_ kind: ViewModifierKind) -> ModifiedContent<Self> {
        ModifiedContent(content: self, modifier: kind)
    }

    // MARK: Layout

    /// Keep painting this subtree, but remove its controls, accessibility
    /// actions, editing portals and scrolling while a modal surface owns input.
    @inlinable
    public func inert(_ value: Bool = true) -> ModifiedContent<Self> {
        modifier(.inert(value))
    }

    @inlinable
    public func padding(_ all: Float) -> ModifiedContent<Self> {
        modifier(.padding(EdgeInsets(all)))
    }

    @inlinable
    public func padding(_ insets: EdgeInsets) -> ModifiedContent<Self> {
        modifier(.padding(insets))
    }

    @inlinable
    public func padding(horizontal: Float = 0, vertical: Float = 0) -> ModifiedContent<Self> {
        modifier(.padding(EdgeInsets(horizontal: horizontal, vertical: vertical)))
    }

    /// Fixed (`width` / `height`) or flexible (`min…` / `max…`) frame; pass `.infinity` to fill.
    @inlinable
    public func frame(
        width: Float? = nil,
        height: Float? = nil,
        minWidth: Float? = nil,
        maxWidth: Float? = nil,
        minHeight: Float? = nil,
        maxHeight: Float? = nil,
        alignment: Alignment = .center
    ) -> ModifiedContent<Self> {
        modifier(.frame(FrameSpec(
            width: width, height: height,
            minWidth: minWidth, maxWidth: maxWidth,
            minHeight: minHeight, maxHeight: maxHeight,
            alignment: alignment
        )))
    }

    // MARK: Decoration

    @inlinable
    public func background(_ color: ColorRGBA, cornerRadius: Float = 0) -> ModifiedContent<Self> {
        modifier(.shape(DecorationShape(fill: color, cornerRadius: cornerRadius)))
    }

    @inlinable
    public func background<Background: SwiftalView>(@ViewBuilder _ view: () -> Background) -> ModifiedContent<Self> {
        modifier(.backgroundView(AnySwiftalView(view())))
    }

    @inlinable
    public func overlay<Overlay: SwiftalView>(@ViewBuilder _ view: () -> Overlay) -> ModifiedContent<Self> {
        modifier(.overlayView(AnySwiftalView(view())))
    }

    /// Stroked rounded-rect outline painted above the content.
    @inlinable
    public func border(_ color: ColorRGBA, width: Float = 1, cornerRadius: Float = 0) -> ModifiedContent<Self> {
        modifier(.shape(DecorationShape(border: color, borderWidth: width, cornerRadius: cornerRadius, inFront: true)))
    }

    /// Re-shapes this view's own full-frame `background` / `border` / `glow` rects into chamfered
    /// `.chamferRect`s (corner cut = `cut`); draws a chamfer outline if there is nothing to re-shape.
    @inlinable
    public func chamfer(_ cut: Float, border: ColorRGBA = .clear, borderWidth: Float = 0) -> ModifiedContent<Self> {
        modifier(.chamfer(cut: cut, border: border, borderWidth: borderWidth))
    }

    /// Outer glow painted behind the content (`glowRadius = radius`, colour in `borderColor`).
    @inlinable
    public func glow(_ color: ColorRGBA, radius: Float = 8) -> ModifiedContent<Self> {
        modifier(.shape(DecorationShape(border: color, glowRadius: radius)))
    }

    // MARK: Environment

    @inlinable
    public func foregroundColor(_ color: ColorRGBA) -> ModifiedContent<Self> {
        modifier(.foreground(color))
    }

    @inlinable
    public func font(_ font: FontSpec) -> ModifiedContent<Self> {
        modifier(.font(font))
    }

    /// Overrides the font's letter spacing in points.
    @inlinable
    public func tracking(_ value: Float) -> ModifiedContent<Self> {
        modifier(.tracking(value))
    }

    @inlinable
    public func multilineTextAlignment(_ alignment: TextAlignment) -> ModifiedContent<Self> {
        modifier(.textAlignment(alignment))
    }

    // MARK: Effects

    /// Multiplies the opacity of every primitive and text run in the subtree.
    @inlinable
    public func opacity(_ value: Float) -> ModifiedContent<Self> {
        modifier(.opacity(value))
    }

    /// Intersects every descendant's `clipRect` (and hit region clip) with this view's frame.
    @inlinable
    public func clipped() -> ModifiedContent<Self> {
        modifier(.clipped)
    }

    /// Adds `value` to the subtree's `zIndex`; the scene is stably sorted by `zIndex` and hit-testing
    /// prefers higher `zIndex`.
    @inlinable
    public func zIndex(_ value: Int32) -> ModifiedContent<Self> {
        modifier(.zIndex(value))
    }

    @inlinable
    public func lineLimit(_ count: Int?) -> ModifiedContent<Self> { modifier(.lineLimit(count)) }

    @inlinable
    public func truncationMode(_ mode: TextTruncationMode) -> ModifiedContent<Self> { modifier(.truncation(mode)) }

    /// Texts with a line limit get smaller before they are truncated, down to `factor` times their font size.
    @inlinable
    public func minimumScaleFactor(_ factor: Float) -> ModifiedContent<Self> { modifier(.minimumScale(factor)) }

    // MARK: Interaction

    @inlinable
    public func focusable(id: String, action: (@MainActor @Sendable () -> Void)? = nil,
                          onAdjust: (@MainActor @Sendable (Int) -> Void)? = nil) -> ModifiedContent<Self> {
        modifier(.focus(id, action, onAdjust))
    }

    @inlinable
    public func accessibility(identifier: String? = nil, label: String, value: String? = nil,
                              help: String? = nil, role: AccessibilityRole = .button,
                              isSelected: Bool = false, isEnabled: Bool = true,
                              pressAction: (@MainActor @Sendable () -> Void)? = nil,
                              adjustAction: (@MainActor @Sendable (Int) -> Void)? = nil) -> ModifiedContent<Self> {
        modifier(.accessibility(AccessibilityNode(id: 0, frame: .zero, identifier: identifier,
            label: label, value: value, help: help, role: role, isSelected: isSelected,
            isEnabled: isEnabled, pressAction: pressAction, adjustAction: adjustAction)))
    }

    @inlinable
    public func cursor(_ cursor: PointerCursor) -> ModifiedContent<Self> { modifier(.cursor(cursor)) }

    /// Registers a `HitRegion` over this view; `SwiftalEngine.handleTap(at:)` invokes `action`.
    @inlinable
    public func onTap(_ action: @escaping @MainActor @Sendable () -> Void) -> ModifiedContent<Self> {
        modifier(.onTap(action))
    }

    /// Registers a `HitRegion` over this view; `SwiftalEngine.handleHover(at:)` reports enter (`true`) / exit (`false`).
    @inlinable
    public func onHover(_ action: @escaping @MainActor @Sendable (Bool) -> Void) -> ModifiedContent<Self> {
        modifier(.onHover(action))
    }

    /// Receives the changed contacts in each host update. Each finger is captured
    /// separately from its initial hit until release or cancellation, even outside
    /// the view. Captured contacts do not also generate a tap, drag or scroll.
    /// The first contact's handler owns the gesture until the last contact leaves.
    /// Use a distinct `id(_:)` when replacing the surface at the same layout slot.
    public func onTouches(_ handler: @escaping @MainActor @Sendable ([TouchEvent]) -> Void) -> ModifiedContent<Self> {
        var handlers = InteractionHandlers()
        handlers.touches = handler
        return modifier(.interaction(handlers))
    }

    /// Receives every pointer event (any button) of a press that starts on this view. The press is
    /// **captured**: `.changed` / `.ended` keep arriving here until the button is released, even when the
    /// pointer leaves the view (or the window). Invoked on the main thread by `SwiftalHostView`.
    public func onPointer(_ handler: @escaping @MainActor @Sendable (PointerEvent) -> Void) -> ModifiedContent<Self> {
        var handlers = InteractionHandlers()
        handlers.pointer = handler
        return modifier(.interaction(handlers))
    }

    /// Captured left-button drag (`.began` on press, `.changed` while moving, `.ended` on release).
    public func onDrag(_ handler: @escaping @MainActor @Sendable (PointerEvent) -> Void) -> ModifiedContent<Self> {
        onPointer { event in if event.button == .left { handler(event) } }
    }

    /// Secondary click; the point is in view coordinates (suitable for anchoring a context menu).
    public func onRightClick(_ handler: @escaping @MainActor @Sendable (Point2D, KeyModifiers) -> Void) -> ModifiedContent<Self> {
        var handlers = InteractionHandlers()
        handlers.rightClick = handler
        return modifier(.interaction(handlers))
    }

    /// Two-axis wheel / trackpad scroll over this view. Takes precedence over enclosing `ScrollView`s.
    public func onScroll(_ handler: @escaping @MainActor @Sendable (ScrollEvent) -> Void) -> ModifiedContent<Self> {
        var handlers = InteractionHandlers()
        handlers.scroll = handler
        return modifier(.interaction(handlers))
    }

    /// Trackpad pinch over this view (captured from `.began` to `.ended`).
    public func onMagnify(_ handler: @escaping @MainActor @Sendable (MagnifyEvent) -> Void) -> ModifiedContent<Self> {
        var handlers = InteractionHandlers()
        handlers.magnify = handler
        return modifier(.interaction(handlers))
    }

    // MARK: Shadow & gradient

    /// Soft drop shadow cast by this view's own full-frame background shape (or its frame).
    @inlinable
    public func shadow(color: ColorRGBA = ColorRGBA.black.opacity(0.35), radius: Float = 8,
                       offsetX: Float = 0, offsetY: Float = 2) -> ModifiedContent<Self> {
        modifier(.shadow(color: color, radius: radius, offset: Point2D(x: offsetX, y: offsetY)))
    }

    /// Replaces the fill of this view's own full-frame rounded rect / chamfer / circle / glass background
    /// with a linear gradient, or paints a gradient rect behind the view when it has none.
    @inlinable
    public func linearGradient(startColor: ColorRGBA, endColor: ColorRGBA, angleRadians: Float = 0) -> ModifiedContent<Self> {
        modifier(.gradient(LinearGradient(startColor: startColor, endColor: endColor, angleRadians: angleRadians)))
    }

    // MARK: Identity

    /// Mixes an explicit stable identity into the `nodeID` of this view and all its descendants.
    public func id<H: Hashable & Sendable>(_ id: H) -> ModifiedContent<Self> {
        modifier(.identity(UInt64(bitPattern: Int64(id.hashValue)) ^ Identity.explicitSalt))
    }
}

extension ModifiedContent {
    // Inlined into the protocol witness, which already has the metadata of this type. A function of its own would ask
    // the runtime for it, for every view of every pass, and engines that run at the same time wait for each other there.
    @inline(__always)
    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? {
        switch modifier {
        case .backgroundView, .overlayView: return nil
        default:
            guard let child = content._leaf(modifier.inherited(context) ?? context) else { return nil }
            return modifier.wrap(child)
        }
    }

    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        let start = nodes.count
        switch modifier {
        case .backgroundView(let view):
            await resolveView(content, context, into: &nodes)
            for index in start..<nodes.count {
                nodes[index] = await decorate(nodes[index], with: view, inFront: false, context)
            }
        case .overlayView(let view):
            await resolveView(content, context, into: &nodes)
            for index in start..<nodes.count {
                nodes[index] = await decorate(nodes[index], with: view, inFront: true, context)
            }
        default:
            await content._resolve(modifier.inherited(context) ?? context, into: &nodes)
            for index in start..<nodes.count { nodes[index] = modifier.wrap(nodes[index]) }
        }
    }

    private func decorate(_ child: LayoutNode, with view: AnySwiftalView, inFront: Bool,
                          _ context: ResolveContext) async -> LayoutNode {
        let decoration = await resolveSingle(view, context.scoped(Identity.mix(child.id, NodeTag.decorationContent.rawValue)))
        return DecorationNode(id: Identity.mix(child.id, NodeTag.decoration.rawValue), main: child,
                              decoration: decoration, inFront: inFront)
    }
}

extension ViewModifierKind {
    /// The context of the content, or nil if this modifier does not change it.
    fileprivate func inherited(_ context: ResolveContext) -> ResolveContext? {
        var inner: ResolveContext
        switch self {
        case .lineLimit(let limit): inner = context; inner.lineLimit = .some(limit)
        case .truncation(let mode): inner = context; inner.truncationMode = mode
        case .minimumScale(let factor): inner = context; inner.minimumScaleFactor = factor
        case .foreground(let color): inner = context; inner.foreground = color
        case .font(let font): inner = context; inner.font = font
        case .tracking(let value): inner = context; inner.tracking = value
        case .textAlignment(let alignment): inner = context; inner.textAlignment = alignment
        case .identity(let salt): inner = context.scoped(salt)
        default: return nil
        }
        return inner
    }

    fileprivate func wrap(_ child: LayoutNode) -> LayoutNode {
        func id(_ tag: NodeTag) -> UInt64 { Identity.mix(child.id, tag.rawValue) }

        switch self {
        case .lineLimit, .truncation, .minimumScale, .foreground, .font, .tracking, .textAlignment, .identity,
             .backgroundView, .overlayView:
            return child
        case .padding(let insets):
            return PaddingNode(id: id(.padding), insets: insets, child: child)
        case .frame(let spec):
            return FrameNode(id: id(.frame), spec: spec, child: child)
        case .shape(let shape):
            let template = RenderPrimitive(frame: .zero, kind: .roundedRect, fill: shape.fill, borderColor: shape.border,
                                           borderWidth: shape.borderWidth, cornerRadius: shape.cornerRadius,
                                           glowRadius: shape.glowRadius)
            let node = ShapeNode(id: id(shape.inFront ? .overlayShape : .backgroundShape), template: template,
                                 sizing: .fill(ideal: .zero))
            return DecorationNode(id: id(.decoration), main: child, decoration: node, inFront: shape.inFront)
        case .chamfer(let cut, let border, let borderWidth):
            return ChamferNode(id: id(.chamfer), cut: cut, border: border, borderWidth: borderWidth, child: child)
        case .opacity(let value):
            return EffectNode(id: id(.opacity), effect: .opacity(value), child: child)
        case .clipped:
            return EffectNode(id: id(.clip), effect: .clip, child: child)
        case .inert(let value):
            return value ? EffectNode(id: child.id, effect: .inert, child: child) : child
        case .zIndex(let value):
            return EffectNode(id: id(.zIndex), effect: .zIndex(value), child: child)
        case .shadow(let color, let radius, let offset):
            return ShadowNode(id: id(.shadow), color: color, radius: radius, offset: offset, child: child)
        case .gradient(let gradient):
            return GradientNode(id: id(.gradient), gradient: gradient, child: child)
        case .interaction(let extra):
            let node = child as? InteractionNode ?? InteractionNode(id: id(.interaction), handlers: .init(), child: child)
            node.handlers.merge(extra)
            return node
        case .focus, .cursor, .accessibility:
            let node = child as? InteractionNode ?? InteractionNode(id: id(.interaction), handlers: .init(), child: child)
            switch self {
            case .focus(let focus, let action, let adjust):
                node.handlers.focusID = focus
                node.handlers.activate = action
                node.handlers.adjust = adjust
            case .cursor(let cursor): node.handlers.cursor = cursor
            case .accessibility(let metadata): node.handlers.accessibility = metadata
            default: break
            }
            return node
        case .onTap(let action):
            if let interaction = child as? InteractionNode, interaction.handlers.tap == nil {
                interaction.handlers.tap = action
                return interaction
            }
            return InteractionNode(id: id(.interaction), handlers: InteractionHandlers(tap: action), child: child)
        case .onHover(let action):
            if let interaction = child as? InteractionNode, interaction.handlers.hover == nil {
                interaction.handlers.hover = action
                return interaction
            }
            return InteractionNode(id: id(.interaction), handlers: InteractionHandlers(hover: action), child: child)
        }
    }
}

extension InteractionHandlers {
    /// Adds `other`'s handlers; closures already present on both sides are composed (both run).
    mutating func merge(_ other: InteractionHandlers) {
        if let next = other.touches {
            if let first = touches { touches = { first($0); next($0) } } else { touches = next }
        }
        if let next = other.pointer {
            if let first = pointer { pointer = { first($0); next($0) } } else { pointer = next }
        }
        if let next = other.rightClick {
            if let first = rightClick { rightClick = { first($0, $1); next($0, $1) } } else { rightClick = next }
        }
        if let next = other.scroll {
            if let first = scroll { scroll = { first($0); next($0) } } else { scroll = next }
        }
        if let next = other.magnify {
            if let first = magnify { magnify = { first($0); next($0) } } else { magnify = next }
        }
        if let next = other.tap {
            if let first = tap { tap = { first(); next() } } else { tap = next }
        }
        if let next = other.hover {
            if let first = hover { hover = { first($0); next($0) } } else { hover = next }
        }
        if let next = other.adjust {
            if let first = adjust { adjust = { first($0); next($0) } } else { adjust = next }
        }
        cursor = cursor ?? other.cursor
        accessibility = accessibility ?? other.accessibility
        focusID = focusID ?? other.focusID
        activate = activate ?? other.activate
        menu = menu ?? other.menu
        textInput = textInput ?? other.textInput
        panZoom = panZoom ?? other.panZoom
    }
}
