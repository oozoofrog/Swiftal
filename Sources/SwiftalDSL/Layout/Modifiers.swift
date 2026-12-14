import SwiftalCore

/// A view with one fluent modifier applied. Modifiers on a multi-view list (`ForEach`, `TupleView`)
/// apply to each element, like SwiftUI's `Group`.
public struct ModifiedContent<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    let content: Content
    let modifier: ViewModifierKind
}

enum ViewModifierKind: Sendable {
    // Environment / identity (no layout node of their own).
    case foreground(ColorRGBA)
    case font(FontSpec)
    case lineLimit(Int?)
    case truncation(TextTruncationMode)
    case accessibility(AccessibilityNode)
    case focus(String, (@Sendable () -> Void)?, (@Sendable (Int) -> Void)?)
    case cursor(PointerCursor)
    case tracking(Float)
    case textAlignment(TextAlignment)
    case identity(UInt64)
    // Layout & decoration.
    case padding(EdgeInsets)
    case frame(FrameSpec)
    case backgroundShape(RenderPrimitive)
    case backgroundView(AnySwiftalView)
    case overlayShape(RenderPrimitive)
    case overlayView(AnySwiftalView)
    case chamfer(cut: Float, border: ColorRGBA, borderWidth: Float)
    // Emit-state effects.
    case opacity(Float)
    case clipped
    case zIndex(Int32)
    // Interaction.
    case onTap(@Sendable () -> Void)
    case onHover(@Sendable (Bool) -> Void)
}

extension SwiftalView {
    func modifier(_ kind: ViewModifierKind) -> ModifiedContent<Self> {
        ModifiedContent(content: self, modifier: kind)
    }

    // MARK: Layout

    public func padding(_ all: Float) -> ModifiedContent<Self> {
        modifier(.padding(EdgeInsets(all)))
    }

    public func padding(_ insets: EdgeInsets) -> ModifiedContent<Self> {
        modifier(.padding(insets))
    }

    public func padding(horizontal: Float = 0, vertical: Float = 0) -> ModifiedContent<Self> {
        modifier(.padding(EdgeInsets(horizontal: horizontal, vertical: vertical)))
    }

    /// Fixed (`width` / `height`) or flexible (`min…` / `max…`) frame; pass `.infinity` to fill.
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

    public func background(_ color: ColorRGBA, cornerRadius: Float = 0) -> ModifiedContent<Self> {
        modifier(.backgroundShape(RenderPrimitive(frame: .zero, kind: .roundedRect, fill: color, cornerRadius: cornerRadius)))
    }

    public func background<Background: SwiftalView>(@ViewBuilder _ view: () -> Background) -> ModifiedContent<Self> {
        modifier(.backgroundView(AnySwiftalView(view())))
    }

    public func overlay<Overlay: SwiftalView>(@ViewBuilder _ view: () -> Overlay) -> ModifiedContent<Self> {
        modifier(.overlayView(AnySwiftalView(view())))
    }

    /// Stroked rounded-rect outline painted above the content.
    public func border(_ color: ColorRGBA, width: Float = 1, cornerRadius: Float = 0) -> ModifiedContent<Self> {
        modifier(.overlayShape(RenderPrimitive(
            frame: .zero, kind: .roundedRect, borderColor: color, borderWidth: width, cornerRadius: cornerRadius
        )))
    }

    /// Re-shapes this view's own full-frame `background` / `border` / `glow` rects into chamfered
    /// `.chamferRect`s (corner cut = `cut`); draws a chamfer outline if there is nothing to re-shape.
    public func chamfer(_ cut: Float, border: ColorRGBA = .clear, borderWidth: Float = 0) -> ModifiedContent<Self> {
        modifier(.chamfer(cut: cut, border: border, borderWidth: borderWidth))
    }

    /// Outer glow painted behind the content (`glowRadius = radius`, colour in `borderColor`).
    public func glow(_ color: ColorRGBA, radius: Float = 8) -> ModifiedContent<Self> {
        modifier(.backgroundShape(RenderPrimitive(frame: .zero, kind: .roundedRect, borderColor: color, glowRadius: radius)))
    }

    // MARK: Environment

    public func foregroundColor(_ color: ColorRGBA) -> ModifiedContent<Self> {
        modifier(.foreground(color))
    }

    public func font(_ font: FontSpec) -> ModifiedContent<Self> {
        modifier(.font(font))
    }

    /// Overrides the font's letter spacing in points.
    public func tracking(_ value: Float) -> ModifiedContent<Self> {
        modifier(.tracking(value))
    }

    public func multilineTextAlignment(_ alignment: TextAlignment) -> ModifiedContent<Self> {
        modifier(.textAlignment(alignment))
    }

    // MARK: Effects

    /// Multiplies the opacity of every primitive and text run in the subtree.
    public func opacity(_ value: Float) -> ModifiedContent<Self> {
        modifier(.opacity(value))
    }

    /// Intersects every descendant's `clipRect` (and hit region clip) with this view's frame.
    public func clipped() -> ModifiedContent<Self> {
        modifier(.clipped)
    }

    /// Adds `value` to the subtree's `zIndex`; the scene is stably sorted by `zIndex` and hit-testing
    /// prefers higher `zIndex`.
    public func zIndex(_ value: Int32) -> ModifiedContent<Self> {
        modifier(.zIndex(value))
    }

    public func lineLimit(_ count: Int?) -> ModifiedContent<Self> { modifier(.lineLimit(count)) }

    public func truncationMode(_ mode: TextTruncationMode) -> ModifiedContent<Self> { modifier(.truncation(mode)) }

    // MARK: Interaction

    public func focusable(id: String, action: (@Sendable () -> Void)? = nil,
                          onAdjust: (@Sendable (Int) -> Void)? = nil) -> ModifiedContent<Self> {
        modifier(.focus(id, action, onAdjust))
    }

    public func accessibility(identifier: String? = nil, label: String, value: String? = nil,
                              help: String? = nil, role: AccessibilityRole = .button,
                              isSelected: Bool = false, isEnabled: Bool = true,
                              pressAction: (@Sendable () -> Void)? = nil,
                              adjustAction: (@Sendable (Int) -> Void)? = nil) -> ModifiedContent<Self> {
        modifier(.accessibility(AccessibilityNode(id: 0, frame: .zero, identifier: identifier,
            label: label, value: value, help: help, role: role, isSelected: isSelected,
            isEnabled: isEnabled, pressAction: pressAction, adjustAction: adjustAction)))
    }

    public func cursor(_ cursor: PointerCursor) -> ModifiedContent<Self> { modifier(.cursor(cursor)) }


    /// Registers a `HitRegion` over this view; `SwiftalEngine.handleTap(at:)` invokes `action`.
    public func onTap(_ action: @escaping @Sendable () -> Void) -> ModifiedContent<Self> {
        modifier(.onTap(action))
    }

    /// Registers a `HitRegion` over this view; `SwiftalEngine.handleHover(at:)` reports enter (`true`) / exit (`false`).
    public func onHover(_ action: @escaping @Sendable (Bool) -> Void) -> ModifiedContent<Self> {
        modifier(.onHover(action))
    }

    // MARK: Identity

    /// Mixes an explicit stable identity into the `nodeID` of this view and all its descendants.
    public func id<H: Hashable & Sendable>(_ id: H) -> ModifiedContent<Self> {
        modifier(.identity(UInt64(bitPattern: Int64(id.hashValue)) ^ Identity.explicitSalt))
    }
}

extension ModifiedContent: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        var inner = context
        switch modifier {
        case .lineLimit(let limit):
            inner.lineLimit = .some(limit)
            resolveView(content, inner, into: &nodes)
            return
        case .truncation(let mode):
            inner.truncationMode = mode
            resolveView(content, inner, into: &nodes)
            return
        case .foreground(let color):
            inner.foreground = color
            resolveView(content, inner, into: &nodes)
            return
        case .font(let font):
            inner.font = font
            resolveView(content, inner, into: &nodes)
            return
        case .tracking(let value):
            inner.tracking = value
            resolveView(content, inner, into: &nodes)
            return
        case .textAlignment(let alignment):
            inner.textAlignment = alignment
            resolveView(content, inner, into: &nodes)
            return
        case .identity(let salt):
            resolveView(content, context.scoped(salt), into: &nodes)
            return
        default:
            break
        }

        var children: [LayoutNode] = []
        resolveView(content, context, into: &children)
        for child in children {
            nodes.append(wrap(child, context))
        }
    }

    private func wrap(_ child: LayoutNode, _ context: ResolveContext) -> LayoutNode {
        func id(_ tag: NodeTag) -> UInt64 { Identity.mix(child.id, tag.rawValue) }

        switch modifier {
        case .lineLimit, .truncation, .foreground, .font, .tracking, .textAlignment, .identity:
            return child
        case .padding(let insets):
            return PaddingNode(id: id(.padding), insets: insets, child: child)
        case .frame(let spec):
            return FrameNode(id: id(.frame), spec: spec, child: child)
        case .backgroundShape(let template):
            let shape = ShapeNode(id: id(.backgroundShape), template: template, sizing: .fill(ideal: .zero))
            return DecorationNode(id: id(.decoration), main: child, behind: [shape], front: [])
        case .overlayShape(let template):
            let shape = ShapeNode(id: id(.overlayShape), template: template, sizing: .fill(ideal: .zero))
            return DecorationNode(id: id(.decoration), main: child, behind: [], front: [shape])
        case .backgroundView(let view):
            let decoration = resolveSingle(view, context.scoped(id(.decorationContent)))
            return DecorationNode(id: id(.decoration), main: child, behind: decoration.map { [$0] } ?? [], front: [])
        case .overlayView(let view):
            let decoration = resolveSingle(view, context.scoped(id(.decorationContent)))
            return DecorationNode(id: id(.decoration), main: child, behind: [], front: decoration.map { [$0] } ?? [])
        case .chamfer(let cut, let border, let borderWidth):
            return ChamferNode(id: id(.chamfer), cut: cut, border: border, borderWidth: borderWidth, child: child)
        case .opacity(let value):
            return EffectNode(id: id(.opacity), effect: .opacity(value), child: child)
        case .clipped:
            return EffectNode(id: id(.clip), effect: .clip, child: child)
        case .zIndex(let value):
            return EffectNode(id: id(.zIndex), effect: .zIndex(value), child: child)
        case .focus, .cursor, .accessibility:
            let node = child as? InteractionNode ?? InteractionNode(id: id(.interaction), handlers: .init(), child: child)
            switch modifier {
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
