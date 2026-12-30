import SwiftalCore

/// One node of the per-pass layout tree. Confined to the engine's serial layout queue.
///
/// Protocol: `measure(_:)` (pure, memoised per proposal) → `place(in:)` (assigns `frame`) → `emit(_:)`.
class LayoutNode {
    let id: UInt64
    var frame: Rect2D = .zero

    // 4-slot memo of proposal → size; stack distribution probes a node with at most a few distinct proposals.
    private var keys: (ProposedSize?, ProposedSize?, ProposedSize?, ProposedSize?) = (nil, nil, nil, nil)
    private var values: (Size2D, Size2D, Size2D, Size2D) = (.zero, .zero, .zero, .zero)
    private var cursor = 0
    private var flexibleH: Bool?
    private var flexibleV: Bool?

    init(id: UInt64) {
        self.id = id
    }

    final func measure(_ proposal: ProposedSize) -> Size2D {
        if keys.0 == proposal { return values.0 }
        if keys.1 == proposal { return values.1 }
        if keys.2 == proposal { return values.2 }
        if keys.3 == proposal { return values.3 }
        let size = sizeThatFits(proposal)
        switch cursor {
        case 0: keys.0 = proposal; values.0 = size
        case 1: keys.1 = proposal; values.1 = size
        case 2: keys.2 = proposal; values.2 = size
        default: keys.3 = proposal; values.3 = size
        }
        cursor = (cursor + 1) & 3
        return size
    }

    /// Whether the node grows to absorb extra space along `axis` (drives stack flex distribution).
    final func isFlexible(_ axis: Axis) -> Bool {
        switch axis {
        case .horizontal:
            if let cached = flexibleH { return cached }
            let value = computeFlexible(.horizontal)
            flexibleH = value
            return value
        case .vertical:
            if let cached = flexibleV { return cached }
            let value = computeFlexible(.vertical)
            flexibleV = value
            return value
        }
    }

    func sizeThatFits(_ proposal: ProposedSize) -> Size2D { .zero }
    func computeFlexible(_ axis: Axis) -> Bool { false }
    func place(in rect: Rect2D) { frame = rect }
    func emit(_ emitter: Emitter) {}
}

// MARK: - Stacks

final class StackNode: LayoutNode {
    let axis: Axis
    let alignment: AxisAlignment
    let spacing: Float
    let children: [LayoutNode]

    init(id: UInt64, axis: Axis, alignment: AxisAlignment, spacing: Float, children: [LayoutNode]) {
        self.axis = axis
        self.alignment = alignment
        self.spacing = spacing
        self.children = children
        super.init(id: id)
        for case let spacer as SpacerNode in children {
            spacer.axis = axis
        }
    }

    override func computeFlexible(_ axis: Axis) -> Bool {
        children.contains { $0.isFlexible(axis) }
    }

    /// Rigid children take their ideal main size; flexible children split the remainder,
    /// least-flexible (smallest cap) first, so `Spacer`s soak up whatever is left.
    private func distribute(_ proposal: ProposedSize) -> [Size2D] {
        let count = children.count
        var sizes = [Size2D](repeating: .zero, count: count)
        guard count > 0 else { return sizes }
        let mainProposal = proposal.value(axis)
        let crossProposal = proposal.value(axis.other)
        var used = spacing * Float(count - 1)
        var flexible: [Int] = []

        for (index, child) in children.enumerated() {
            if mainProposal != nil, child.isFlexible(axis) {
                flexible.append(index)
                continue
            }
            let size = child.measure(ProposedSize(axis: axis, main: nil, cross: crossProposal))
            sizes[index] = size
            used += size.value(axis)
        }

        guard let mainProposal, !flexible.isEmpty else { return sizes }

        guard mainProposal.isFinite else {
            for index in flexible {
                sizes[index] = children[index].measure(ProposedSize(axis: axis, main: mainProposal, cross: crossProposal))
            }
            return sizes
        }

        let caps = flexible.map {
            children[$0].measure(ProposedSize(axis: axis, main: .infinity, cross: crossProposal)).value(axis)
        }
        let order = flexible.indices.sorted { (caps[$0], $0) < (caps[$1], $1) }
        var remaining = max(0, mainProposal - used)
        var left = flexible.count
        for slot in order {
            let index = flexible[slot]
            let share = remaining / Float(left)
            let size = children[index].measure(ProposedSize(axis: axis, main: share, cross: crossProposal))
            sizes[index] = size
            remaining = max(0, remaining - size.value(axis))
            left -= 1
        }
        return sizes
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let sizes = distribute(proposal)
        guard !sizes.isEmpty else { return .zero }
        var main = spacing * Float(sizes.count - 1)
        var cross: Float = 0
        for size in sizes {
            main += size.value(axis)
            cross = max(cross, size.value(axis.other))
        }
        return Size2D(axis: axis, main: main, cross: cross)
    }

    override func place(in rect: Rect2D) {
        frame = rect
        let sizes = distribute(ProposedSize(rect.size))
        let crossExtent = rect.size.value(axis.other)
        var cursor = rect.origin(axis)
        let crossOrigin = rect.origin(axis.other)
        for (child, size) in zip(children, sizes) {
            let crossOffset = crossOrigin + alignment.offset(container: crossExtent, child: size.value(axis.other))
            let childRect = axis == .horizontal
                ? Rect2D(x: cursor, y: crossOffset, width: size.width, height: size.height)
                : Rect2D(x: crossOffset, y: cursor, width: size.width, height: size.height)
            child.place(in: childRect)
            cursor += size.value(axis) + spacing
        }
    }

    override func emit(_ emitter: Emitter) {
        for child in children { child.emit(emitter) }
    }
}

final class ZStackNode: LayoutNode {
    let alignment: Alignment
    let children: [LayoutNode]

    init(id: UInt64, alignment: Alignment, children: [LayoutNode]) {
        self.alignment = alignment
        self.children = children
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool {
        children.contains { $0.isFlexible(axis) }
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        var result = Size2D.zero
        for child in children {
            let size = child.measure(proposal)
            result.width = max(result.width, size.width)
            result.height = max(result.height, size.height)
        }
        return result
    }

    override func place(in rect: Rect2D) {
        frame = rect
        let proposal = ProposedSize(rect.size)
        for child in children {
            child.place(in: alignment.place(child.measure(proposal), in: rect))
        }
    }

    override func emit(_ emitter: Emitter) {
        for child in children { child.emit(emitter) }
    }
}

final class SpacerNode: LayoutNode {
    let minLength: Float
    /// Set by the enclosing stack; `nil` means the spacer expands on both axes.
    var axis: Axis?

    init(id: UInt64, minLength: Float) {
        self.minLength = minLength
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool {
        self.axis.map { $0 == axis } ?? true
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        guard let axis else {
            return Size2D(width: max(minLength, proposal.width ?? minLength), height: max(minLength, proposal.height ?? minLength))
        }
        return Size2D(axis: axis, main: max(minLength, proposal.value(axis) ?? minLength), cross: 0)
    }
}

// MARK: - Leaves

final class TextNode: LayoutNode {
    let spans: [Markdown.Span]
    let text: String
    let font: FontSpec
    let color: ColorRGBA
    let alignment: TextAlignment
    let lineLimit: Int?
    let truncationMode: TextTruncationMode
    let measurer: any TextMeasurer

    init(id: UInt64, text: String, spans: [Markdown.Span] = [], font: FontSpec, color: ColorRGBA, alignment: TextAlignment,
         lineLimit: Int?, truncationMode: TextTruncationMode, measurer: any TextMeasurer) {
        self.text = text
        self.spans = spans
        self.font = font
        self.color = color
        self.alignment = alignment
        self.lineLimit = lineLimit
        self.truncationMode = truncationMode
        self.measurer = measurer
        super.init(id: id)
    }

    /// Single-line ideal size, wrapping only when a finite width smaller than the ideal is proposed.
    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        #if canImport(CoreText)
        if !spans.isEmpty {
            return CoreTextMeasurer.layout(text, font: font, width: width, limit: lineLimit,
                                           mode: truncationMode, spans: spans).size
        }
        #endif
        return measurer.measure(text, font: font, maxWidth: width, lineLimit: lineLimit, truncationMode: truncationMode)
    }

    override func emit(_ emitter: Emitter) {
        var run = TextRun(
            text: text,
            frame: frame,
            font: font,
            color: color,
            alignment: alignment,
            opacity: emitter.opacity,
            clipRect: emitter.clip,
            zIndex: emitter.zIndex,
            nodeID: id, scrollGroup: emitter.space, lineLimit: lineLimit, truncationMode: truncationMode
        )
        run.spans = spans
        emitter.textRuns.append(run)
    }
}

final class NumericTextNode: LayoutNode {
    let stream: GPUNumericStream
    let maxSlots: Int
    let slotAdvance: Float
    let charset: String
    let font: FontSpec
    let color: ColorRGBA
    let alignment: TextAlignment

    init(
        id: UInt64,
        stream: GPUNumericStream,
        maxSlots: Int,
        slotAdvance: Float,
        charset: String,
        font: FontSpec,
        color: ColorRGBA,
        alignment: TextAlignment
    ) {
        self.stream = stream
        self.maxSlots = max(1, maxSlots)
        self.slotAdvance = max(0, slotAdvance)
        self.charset = charset
        self.font = font
        self.color = color
        self.alignment = alignment
        super.init(id: id)
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let metrics = PlatformTextMeasurer.fixedCellMetrics(for: font)
        let advance = slotAdvance > 0 ? slotAdvance : metrics.advance
        let idealWidth = (advance * Float(maxSlots)).rounded(.up)
        let width = proposal.width.flatMap { $0.isFinite ? min($0, idealWidth) : nil } ?? idealWidth
        return Size2D(width: max(0, width), height: metrics.lineHeight)
    }

    override func emit(_ emitter: Emitter) {
        emitter.register(stream)
        emitter.numericTextSlots.append(NumericTextSlot(
            streamID: stream.id,
            frame: frame,
            font: font,
            color: color,
            alignment: alignment,
            opacity: emitter.opacity,
            clipRect: emitter.clip,
            zIndex: emitter.zIndex,
            nodeID: id,
            scrollGroup: emitter.space,
            maxSlots: maxSlots,
            slotAdvance: slotAdvance,
            charset: charset
        ))
    }
}

enum ShapeSizing {
    /// Fills the proposal on both axes (ideal size when unproposed).
    case fill(ideal: Size2D)
    /// Largest square fitting the proposal.
    case square(ideal: Float)
    /// Fills the proposed width; fixed height.
    case flexibleWidth(height: Float, idealWidth: Float)
    case fixed(Size2D)
}

/// GPU-native SDF leaf: copies `template` and stamps frame / clip / opacity / zIndex / nodeID at emit time.
final class ShapeNode: LayoutNode {
    let template: RenderPrimitive
    let sizing: ShapeSizing
    let stream: GPURingStream?

    init(id: UInt64, template: RenderPrimitive, sizing: ShapeSizing, stream: GPURingStream? = nil) {
        self.template = template
        self.sizing = sizing
        self.stream = stream
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool {
        switch sizing {
        case .fill, .square: true
        case .flexibleWidth: axis == .horizontal
        case .fixed: false
        }
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        switch sizing {
        case .fill(let ideal):
            return Size2D(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
        case .square(let ideal):
            let side = min(proposal.width ?? ideal, proposal.height ?? ideal)
            return Size2D(width: side, height: side)
        case .flexibleWidth(let height, let idealWidth):
            return Size2D(width: proposal.width ?? idealWidth, height: height)
        case .fixed(let size):
            return size
        }
    }

    override func emit(_ emitter: Emitter) {
        var primitive = template
        primitive.frame = frame
        primitive.clipRect = emitter.clip
        primitive.opacity = template.opacity * emitter.opacity
        primitive.zIndex = emitter.zIndex
        primitive.nodeID = id
        primitive.scrollGroup = emitter.space
        if let stream { emitter.register(stream) }
        if primitive.requiresBackdrop { emitter.breakPaintSegment() }
        emitter.primitives.append(primitive)
    }
}

/// `LineTrace`: endpoints are local to the node; emitted in viewport space (`param0...3`).
final class LineNode: LayoutNode {
    let from: Point2D
    let to: Point2D
    let color: ColorRGBA
    let width: Float
    let glow: Float

    init(id: UInt64, from: Point2D, to: Point2D, color: ColorRGBA, width: Float, glow: Float) {
        self.from = from
        self.to = to
        self.color = color
        self.width = width
        self.glow = glow
        super.init(id: id)
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        Size2D(width: max(0, from.x, to.x), height: max(0, from.y, to.y))
    }

    override func emit(_ emitter: Emitter) {
        let x1 = frame.x + from.x, y1 = frame.y + from.y
        let x2 = frame.x + to.x, y2 = frame.y + to.y
        let pad = width * 0.5 + glow
        let bounds = Rect2D(
            x: min(x1, x2) - pad,
            y: min(y1, y2) - pad,
            width: abs(x2 - x1) + pad * 2,
            height: abs(y2 - y1) + pad * 2
        )
        emitter.primitives.append(RenderPrimitive(
            frame: bounds,
            kind: .lineSegment,
            fill: color,
            borderColor: color,
            borderWidth: width,
            glowRadius: glow,
            opacity: emitter.opacity,
            param0: x1, param1: y1, param2: x2, param3: y2,
            clipRect: emitter.clip,
            zIndex: emitter.zIndex,
            nodeID: id,
            scrollGroup: emitter.space
        ))
    }
}

final class CanvasNode: LayoutNode {
    let size: Size2D?
    let draw: @Sendable (Rect2D, inout PrimitiveEmitter) -> Void

    init(id: UInt64, size: Size2D?, draw: @escaping @Sendable (Rect2D, inout PrimitiveEmitter) -> Void) {
        self.size = size
        self.draw = draw
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { size == nil }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        size ?? Size2D(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }

    override func emit(_ emitter: Emitter) {
        var canvas = PrimitiveEmitter(bounds: frame)
        draw(frame, &canvas)
        // Local `transformed` scopes become global GPU spaces (parents first, so ids stay ordered).
        var spaces = [emitter.space]
        for local in canvas.transformSpaces {
            let parent = spaces[Int(local.parent)]
            let groupId = emitter.allocateSpace()
            let clip = local.parent == 0 ? emitter.clip : .infinite
            emitter.transformRegions.append(TransformRegionInfo(
                id: local.id, groupId: groupId, frame: local.frame, declared: local.declared,
                parentGroup: UInt16(truncatingIfNeeded: parent), clipRect: clip, clips: local.clips,
                zIndex: emitter.zIndex))
            spaces.append(UInt32(groupId))
        }
        func resolve(_ local: UInt32, clip: Rect2D) -> (UInt32, Rect2D) {
            guard local > 0, Int(local) < spaces.count else { return (emitter.space, clip.intersected(with: emitter.clip)) }
            return (spaces[Int(local)], clip)
        }
        if var flow = canvas.particleAttraction, emitter.opacity > 0 {
            (flow.scrollGroup, flow.clipRect) = resolve(flow.scrollGroup, clip: flow.clipRect)
            flow.strength *= emitter.opacity
            emitter.particleAttraction = flow
        }
        for var primitive in canvas.primitives {
            if primitive.isMorph {
                let local = Int(primitive.streamID)
                guard canvas.particleMorphs.indices.contains(local), emitter.opacity > 0 else { continue }
                primitive.streamID = UInt32(emitter.particleMorphs.count)
                emitter.particleMorphs.append(canvas.particleMorphs[local])
            }
            (primitive.scrollGroup, primitive.clipRect) = resolve(primitive.scrollGroup, clip: primitive.clipRect)
            primitive.opacity *= emitter.opacity
            primitive.zIndex = primitive.zIndex &+ emitter.zIndex
            if primitive.nodeID == 0 { primitive.nodeID = id }
            if primitive.zIndex != 0 { emitter.needsZSort = true }
            emitter.primitives.append(primitive)
        }
        for var run in canvas.textRuns {
            (run.scrollGroup, run.clipRect) = resolve(run.scrollGroup, clip: run.clipRect)
            run.opacity *= emitter.opacity
            run.zIndex = run.zIndex &+ emitter.zIndex
            if run.nodeID == 0 { run.nodeID = id }
            if run.zIndex != 0 { emitter.needsZSort = true }
            emitter.textRuns.append(run)
        }
        for var slot in canvas.numericTextSlots {
            (slot.scrollGroup, slot.clipRect) = resolve(slot.scrollGroup, clip: slot.clipRect)
            slot.opacity *= emitter.opacity
            slot.zIndex = slot.zIndex &+ emitter.zIndex
            if slot.nodeID == 0 { slot.nodeID = id }
            if slot.zIndex != 0 { emitter.needsZSort = true }
            emitter.numericTextSlots.append(slot)
        }
        for stream in canvas.streams { emitter.register(stream) }
        for stream in canvas.numericStreams { emitter.register(stream) }
    }
}

// MARK: - Modifier nodes

final class PaddingNode: LayoutNode {
    let insets: EdgeInsets
    let child: LayoutNode

    init(id: UInt64, insets: EdgeInsets, child: LayoutNode) {
        self.insets = insets
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { child.isFlexible(axis) }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let size = child.measure(proposal.inset(by: insets))
        return Size2D(width: size.width + insets.horizontalTotal, height: size.height + insets.verticalTotal)
    }

    override func place(in rect: Rect2D) {
        frame = rect
        child.place(in: rect.inset(by: insets))
    }

    override func emit(_ emitter: Emitter) { child.emit(emitter) }
}

struct FrameSpec: Sendable {
    var width: Float?
    var height: Float?
    var minWidth: Float?
    var maxWidth: Float?
    var minHeight: Float?
    var maxHeight: Float?
    var alignment: Alignment
}

/// SwiftUI `frame` semantics: fixed dimensions win; otherwise min/max clamp the child against the proposal.
final class FrameNode: LayoutNode {
    let spec: FrameSpec
    let child: LayoutNode

    init(id: UInt64, spec: FrameSpec, child: LayoutNode) {
        self.spec = spec
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool {
        let fixed = axis == .horizontal ? spec.width : spec.height
        let maximum = axis == .horizontal ? spec.maxWidth : spec.maxHeight
        if fixed != nil { return false }
        if maximum != nil { return true }
        return child.isFlexible(axis)
    }

    private static func clamp(_ value: Float, _ lower: Float?, _ upper: Float?) -> Float {
        var result = value
        if let upper { result = min(result, upper) }
        if let lower { result = max(result, lower) }
        return result
    }

    private func childProposal(_ proposal: ProposedSize) -> ProposedSize {
        ProposedSize(
            width: spec.width ?? proposal.width.map { Self.clamp($0, spec.minWidth, spec.maxWidth) },
            height: spec.height ?? proposal.height.map { Self.clamp($0, spec.minHeight, spec.maxHeight) }
        )
    }

    private static func resolve(fixed: Float?, minimum: Float?, maximum: Float?, proposed: Float?, child: Float) -> Float {
        if let fixed { return fixed }
        var result = child
        if let minimum { result = max(minimum, min(result, proposed ?? result)) }
        if let maximum { result = min(maximum, max(result, proposed ?? result)) }
        return result
    }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let size = child.measure(childProposal(proposal))
        return Size2D(
            width: Self.resolve(fixed: spec.width, minimum: spec.minWidth, maximum: spec.maxWidth, proposed: proposal.width, child: size.width),
            height: Self.resolve(fixed: spec.height, minimum: spec.minHeight, maximum: spec.maxHeight, proposed: proposal.height, child: size.height)
        )
    }

    override func place(in rect: Rect2D) {
        frame = rect
        let size = child.measure(childProposal(ProposedSize(rect.size)))
        child.place(in: spec.alignment.place(size, in: rect))
    }

    override func emit(_ emitter: Emitter) { child.emit(emitter) }
}

/// `background` / `overlay`: sized by `main`; decorations are proposed `main`'s size and centred on it.
final class DecorationNode: LayoutNode {
    let main: LayoutNode
    let behind: [LayoutNode]
    let front: [LayoutNode]

    init(id: UInt64, main: LayoutNode, behind: [LayoutNode], front: [LayoutNode]) {
        self.main = main
        self.behind = behind
        self.front = front
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { main.isFlexible(axis) }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D { main.measure(proposal) }

    override func place(in rect: Rect2D) {
        frame = rect
        main.place(in: rect)
        let proposal = ProposedSize(rect.size)
        for decoration in behind { decoration.place(in: Alignment.center.place(decoration.measure(proposal), in: rect)) }
        for decoration in front { decoration.place(in: Alignment.center.place(decoration.measure(proposal), in: rect)) }
    }

    override func emit(_ emitter: Emitter) {
        for decoration in behind { decoration.emit(emitter) }
        main.emit(emitter)
        for decoration in front { decoration.emit(emitter) }
    }
}

/// Pass-through layout that changes inherited emit state (clip / opacity / zIndex).
final class EffectNode: LayoutNode {
    enum Effect {
        case inert
        case clip
        case opacity(Float)
        case zIndex(Int32)
    }

    let effect: Effect
    let child: LayoutNode

    init(id: UInt64, effect: Effect, child: LayoutNode) {
        self.effect = effect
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
        switch effect {
        case .inert:
            let saved = emitter.inert
            emitter.inert = true
            child.emit(emitter)
            emitter.inert = saved
        case .clip:
            let saved = emitter.clip
            emitter.clip = saved.intersected(with: frame)
            child.emit(emitter)
            emitter.clip = saved
        case .opacity(let value):
            let saved = emitter.opacity
            emitter.opacity = saved * value
            child.emit(emitter)
            emitter.opacity = saved
        case .zIndex(let value):
            let saved = emitter.zIndex
            emitter.zIndex = saved &+ value
            if value != 0 { emitter.needsZSort = true }
            child.emit(emitter)
            emitter.zIndex = saved
        }
    }
}

/// `.chamfer(...)`: re-shapes the view's own rounded-rect decorations (those exactly covering its frame)
/// into `.chamferRect`; emits a border-only chamfer outline when there is nothing to re-shape.
final class ChamferNode: LayoutNode {
    let cut: Float
    let border: ColorRGBA
    let borderWidth: Float
    let child: LayoutNode

    init(id: UInt64, cut: Float, border: ColorRGBA, borderWidth: Float, child: LayoutNode) {
        self.cut = cut
        self.border = border
        self.borderWidth = borderWidth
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
        var reshaped = false
        for index in start..<emitter.primitives.count
        where emitter.primitives[index].kind == .roundedRect && emitter.primitives[index].frame == frame {
            emitter.primitives[index].kind = .chamferRect
            emitter.primitives[index].cornerRadius = cut
            if borderWidth > 0 {
                emitter.primitives[index].borderColor = border
                emitter.primitives[index].borderWidth = borderWidth
            }
            reshaped = true
        }
        if !reshaped, borderWidth > 0 {
            emitter.primitives.append(RenderPrimitive(
                frame: frame,
                kind: .chamferRect,
                borderColor: border,
                borderWidth: borderWidth,
                cornerRadius: cut,
                opacity: emitter.opacity,
                clipRect: emitter.clip,
                zIndex: emitter.zIndex,
                nodeID: id,
                scrollGroup: emitter.space
            ))
        }
    }
}

/// Registers a `HitRegion` (frame + inherited clip/zIndex + paint order) and its tap/hover closures.
final class InteractionNode: LayoutNode {
    var handlers: InteractionHandlers
    let child: LayoutNode

    init(id: UInt64, handlers: InteractionHandlers, child: LayoutNode) {
        self.handlers = handlers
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
        emitter.addHitRegion(nodeID: id, frame: frame, handlers: handlers)
        child.emit(emitter)
    }
}
