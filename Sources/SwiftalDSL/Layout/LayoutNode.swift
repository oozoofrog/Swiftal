import SwiftalCore

/// One node of the per-pass layout tree. Confined to the engine's `LayoutDomain`.
///
/// Protocol: `measure(_:)` (pure, memoised per proposal) → `place(in:)` (assigns `frame`) → `emit(_:)`.
///
/// The functions that recurse are async: their frames live on the heap, so the depth of a tree does not depend on
/// the small stack of a pool thread. They never suspend. An async call costs several times as much as a plain call,
/// so a node that needs no recursion to answer uses the synchronous functions: `immediateSize(_:)` and `paint(_:)`.
public class _LayoutNode {
    let id: UInt64
    /// Axes along which the node grows to absorb extra space (drives stack flex distribution).
    final fileprivate(set) var flexible: FlexibleAxes
    /// Levels of nodes below this one.
    final let height: Int
    final private(set) var frame: Rect2D = .zero

    init(id: UInt64, flexible: FlexibleAxes, height: Int) {
        self.id = id
        self.flexible = flexible
        self.height = height
    }

    @inline(__always)
    final func measure(_ proposal: ProposedSize) async -> Size2D {
        if let size = immediateSize(proposal) { return size }
        let size = await sizeThatFits(proposal)
        remember(size, for: proposal)
        return size
    }

    @inline(__always)
    final func place(in rect: Rect2D) async {
        frame = rect
        if height > 0 { await placeChildren(in: rect) }
    }

    @inline(__always)
    final func emit(_ emitter: Emitter) async {
        if height > 0 { await emitChildren(emitter) } else { paint(emitter) }
    }

    /// The size, if the node knows it without asking other nodes.
    func immediateSize(_ proposal: ProposedSize) -> Size2D? { nil }
    fileprivate func remember(_ size: Size2D, for proposal: ProposedSize) {}

    // Leaves only.
    func paint(_ emitter: Emitter) {}

    // Containers only.
    func sizeThatFits(_ proposal: ProposedSize) async -> Size2D { .zero }
    func placeChildren(in rect: Rect2D) async {}
    func emitChildren(_ emitter: Emitter) async {}
    /// Appends the direct children.
    func appendChildren(to list: inout [LayoutNode]) {}

    /// This node and everything below it, parents first.
    final func flattened() -> [LayoutNode] {
        var list = [self]
        var next = 0
        while next < list.count {
            list[next].appendChildren(to: &list)
            next += 1
        }
        return list
    }
}

extension [LayoutNode] {
    fileprivate var flexible: FlexibleAxes { reduce(into: []) { $0.formUnion($1.flexible) } }
    fileprivate var height: Int { reduce(0) { Swift.max($0, $1.height) } }
}

typealias LayoutNode = _LayoutNode

/// A node without children. It overrides `immediateSize(_:)` and `paint(_:)`.
class LeafNode: LayoutNode {
    init(id: UInt64, flexible: FlexibleAxes = []) {
        super.init(id: id, flexible: flexible, height: 0)
    }
}

/// A node with children. It overrides the async functions and `appendChildren(to:)`.
class ContainerNode: LayoutNode {
    // 4-slot memo of proposal → size; stack distribution probes a node with at most a few distinct proposals.
    private var keys: (ProposedSize?, ProposedSize?, ProposedSize?, ProposedSize?) = (nil, nil, nil, nil)
    private var values: (Size2D, Size2D, Size2D, Size2D) = (.zero, .zero, .zero, .zero)
    private var cursor = 0

    override func immediateSize(_ proposal: ProposedSize) -> Size2D? {
        if keys.0 == proposal { return values.0 }
        if keys.1 == proposal { return values.1 }
        if keys.2 == proposal { return values.2 }
        if keys.3 == proposal { return values.3 }
        return nil
    }

    fileprivate final override func remember(_ size: Size2D, for proposal: ProposedSize) {
        switch cursor {
        case 0: keys.0 = proposal; values.0 = size
        case 1: keys.1 = proposal; values.1 = size
        case 2: keys.2 = proposal; values.2 = size
        default: keys.3 = proposal; values.3 = size
        }
        cursor = (cursor + 1) & 3
    }
}

/// A node with one child. Without overrides, the child gets the same proposal and the same place.
class WrapperNode: ContainerNode {
    final let child: LayoutNode

    /// `flexible` is nil when the node grows as its child does.
    init(id: UInt64, flexible: FlexibleAxes? = nil, child: LayoutNode) {
        self.child = child
        super.init(id: id, flexible: flexible ?? child.flexible, height: child.height + 1)
    }

    final override func appendChildren(to list: inout [LayoutNode]) { list.append(child) }

    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D { await child.measure(proposal) }
    override func placeChildren(in rect: Rect2D) async { await child.place(in: rect) }
    override func emitChildren(_ emitter: Emitter) async { await child.emit(emitter) }
}

// MARK: - Stacks

final class StackNode: ContainerNode {
    let axis: Axis
    let alignment: AxisAlignment
    let spacing: Float
    let children: [LayoutNode]

    init(id: UInt64, axis: Axis, alignment: AxisAlignment, spacing: Float, children: [LayoutNode]) {
        self.axis = axis
        self.alignment = alignment
        self.spacing = spacing
        self.children = children
        for case let spacer as SpacerNode in children {
            spacer.axis = axis
        }
        super.init(id: id, flexible: children.flexible, height: children.height + 1)
    }

    override func appendChildren(to list: inout [LayoutNode]) { list += children }

    /// Rigid children take their ideal main size; flexible children split the remainder,
    /// least-flexible (smallest cap) first, so `Spacer`s soak up whatever is left.
    private func distribute(_ proposal: ProposedSize) async -> [Size2D] {
        let count = children.count
        var sizes = [Size2D](repeating: .zero, count: count)
        guard count > 0 else { return sizes }
        let mainProposal = proposal.value(axis)
        let crossProposal = proposal.value(axis.other)
        var used = spacing * Float(count - 1)
        var flexible: [Int] = []

        for (index, child) in children.enumerated() {
            if mainProposal != nil, child.flexible.contains(axis) {
                flexible.append(index)
                continue
            }
            let size = await child.measure(ProposedSize(axis: axis, main: nil, cross: crossProposal))
            sizes[index] = size
            used += size.value(axis)
        }

        guard let mainProposal, !flexible.isEmpty else { return sizes }

        guard mainProposal.isFinite else {
            for index in flexible {
                sizes[index] = await children[index].measure(ProposedSize(axis: axis, main: mainProposal, cross: crossProposal))
            }
            return sizes
        }

        var caps = [Float]()
        for index in flexible {
            let size = await children[index].measure(ProposedSize(axis: axis, main: .infinity, cross: crossProposal))
            caps.append(size.value(axis))
        }
        let order = flexible.indices.sorted { (caps[$0], $0) < (caps[$1], $1) }
        var remaining = max(0, mainProposal - used)
        var left = flexible.count
        for slot in order {
            let index = flexible[slot]
            let share = remaining / Float(left)
            let size = await children[index].measure(ProposedSize(axis: axis, main: share, cross: crossProposal))
            sizes[index] = size
            remaining = max(0, remaining - size.value(axis))
            left -= 1
        }
        return sizes
    }

    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D {
        let sizes = await distribute(proposal)
        guard !sizes.isEmpty else { return .zero }
        var main = spacing * Float(sizes.count - 1)
        var cross: Float = 0
        for size in sizes {
            main += size.value(axis)
            cross = max(cross, size.value(axis.other))
        }
        return Size2D(axis: axis, main: main, cross: cross)
    }

    override func placeChildren(in rect: Rect2D) async {
        let sizes = await distribute(ProposedSize(rect.size))
        let crossExtent = rect.size.value(axis.other)
        var cursor = rect.origin(axis)
        let crossOrigin = rect.origin(axis.other)
        for (child, size) in zip(children, sizes) {
            let crossOffset = crossOrigin + alignment.offset(container: crossExtent, child: size.value(axis.other))
            let childRect = axis == .horizontal
                ? Rect2D(x: cursor, y: crossOffset, width: size.width, height: size.height)
                : Rect2D(x: crossOffset, y: cursor, width: size.width, height: size.height)
            await child.place(in: childRect)
            cursor += size.value(axis) + spacing
        }
    }

    override func emitChildren(_ emitter: Emitter) async {
        for child in children { await child.emit(emitter) }
    }
}

final class ZStackNode: ContainerNode {
    let alignment: Alignment
    let children: [LayoutNode]

    init(id: UInt64, alignment: Alignment, children: [LayoutNode]) {
        self.alignment = alignment
        self.children = children
        super.init(id: id, flexible: children.flexible, height: children.height + 1)
    }

    override func appendChildren(to list: inout [LayoutNode]) { list += children }

    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D {
        var result = Size2D.zero
        for child in children {
            let size = await child.measure(proposal)
            result.width = max(result.width, size.width)
            result.height = max(result.height, size.height)
        }
        return result
    }

    override func placeChildren(in rect: Rect2D) async {
        let proposal = ProposedSize(rect.size)
        for child in children {
            await child.place(in: alignment.place(await child.measure(proposal), in: rect))
        }
    }

    override func emitChildren(_ emitter: Emitter) async {
        for child in children { await child.emit(emitter) }
    }
}

final class SpacerNode: LeafNode {
    let minLength: Float
    /// Set by the enclosing stack; `nil` means the spacer expands on both axes.
    var axis: Axis? {
        didSet { flexible = axis.map { FlexibleAxes($0) } ?? .both }
    }

    init(id: UInt64, minLength: Float) {
        self.minLength = minLength
        super.init(id: id, flexible: .both)
    }

    override func immediateSize(_ proposal: ProposedSize) -> Size2D {
        guard let axis else {
            return Size2D(width: max(minLength, proposal.width ?? minLength), height: max(minLength, proposal.height ?? minLength))
        }
        return Size2D(axis: axis, main: max(minLength, proposal.value(axis) ?? minLength), cross: 0)
    }
}

// MARK: - Leaves

/// Measures text for the nodes of one pass. The caches of the pass's domain are at hand here; a call of
/// `CoreTextMeasurer` has to find the running pass first.
final class TextSizer {
    private let measurer: any TextMeasurer
    private let caches: TextCaches
    let isCoreText: Bool

    init(measurer: any TextMeasurer, caches: TextCaches) {
        self.measurer = measurer
        self.caches = caches
        isCoreText = measurer is CoreTextMeasurer
    }

    /// Text without a line limit. A client's measurer can answer this overload in its own way.
    func size(of text: String, font: FontSpec, maxWidth: Float?) -> Size2D {
        if isCoreText {
            return caches.measure(text, font: font, maxWidth: maxWidth, lineLimit: nil, truncationMode: .tail)
        }
        return measurer.measure(text, font: font, maxWidth: maxWidth)
    }

    func measured(_ text: String, spans: [Markdown.Span], font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                  truncationMode: TextTruncationMode) -> MeasuredText {
        if !spans.isEmpty {
            let layout = caches.layout(text, font: font, width: maxWidth, limit: lineLimit, mode: truncationMode, spans: spans)
            return MeasuredText(size: layout.size, overflows: layout.overflows)
        }
        if isCoreText {
            return caches.measured(text, font: font, maxWidth: maxWidth, lineLimit: lineLimit, truncationMode: truncationMode)
        }
        return MeasuredText(size: measurer.measure(text, font: font, maxWidth: maxWidth, lineLimit: lineLimit,
                                                   truncationMode: truncationMode))
    }

    /// `font`, made smaller until the text needs no more than `lineLimit` lines.
    func scaled(_ font: FontSpec, _ text: String, spans: [Markdown.Span], width: Float, lineLimit: Int,
                minimumScaleFactor: Float) -> FontSpec {
        font.scaled(width: width, lineLimit: lineLimit, minimumScaleFactor: minimumScaleFactor) {
            measured(text, spans: spans, font: $0, maxWidth: $1, lineLimit: $2, truncationMode: .tail)
        }
    }

    func fixedCellMetrics(for font: FontSpec) -> CoreTextMeasurer.FixedCellMetrics { caches.fixedCellMetrics(for: font) }
}

final class TextNode: LeafNode {
    let spans: [Markdown.Span]
    let text: String
    let font: FontSpec
    let color: ColorRGBA
    let alignment: TextAlignment
    let lineLimit: Int?
    let truncationMode: TextTruncationMode
    let minimumScaleFactor: Float
    let sizer: TextSizer
    /// The text without a line break. It holds for every width that the text fits into.
    private var natural: MeasuredText?
    private var last: (width: Float?, font: FontSpec, measured: MeasuredText)?

    init(id: UInt64, text: String, spans: [Markdown.Span] = [], font: FontSpec, color: ColorRGBA, alignment: TextAlignment,
         lineLimit: Int?, truncationMode: TextTruncationMode, minimumScaleFactor: Float = 1, sizer: TextSizer) {
        self.text = text
        self.spans = spans
        self.font = font
        self.color = color
        self.alignment = alignment
        self.lineLimit = lineLimit
        self.truncationMode = truncationMode
        self.minimumScaleFactor = minimumScaleFactor
        self.sizer = sizer
        super.init(id: id)
    }

    /// Single-line ideal size, wrapping only when a finite width smaller than the ideal is proposed.
    override func immediateSize(_ proposal: ProposedSize) -> Size2D {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        if let natural, width.map({ $0 >= natural.size.width }) ?? true { return natural.size }
        if let last, last.width == width { return last.measured.size }
        return measure(at: width).size
    }

    /// The font that the text has at `width`.
    private func font(at width: Float?) -> FontSpec {
        guard minimumScaleFactor < 1, let lineLimit, let width else { return font }
        if let last, last.width == width { return last.font }
        return sizer.scaled(font, text, spans: spans, width: width, lineLimit: lineLimit,
                            minimumScaleFactor: minimumScaleFactor)
    }

    private func measure(at width: Float?) -> MeasuredText {
        let font = font(at: width)
        let measured = sizer.measured(text, spans: spans, font: font, maxWidth: width, lineLimit: lineLimit,
                                      truncationMode: truncationMode)
        // Wrapped text is as wide as its proposal. A line limit can cut the text at a line break of its own.
        if sizer.isCoreText, lineLimit == nil, width.map({ measured.size.width < $0 }) ?? true {
            natural = measured
        } else {
            last = (width, font, measured)
        }
        return measured
    }

    /// The glyphs of the text in its frame. Nil for a text that the renderer has to shape.
    private func shaped(_ font: FontSpec) -> ShapedText? {
        for measured in [natural, last?.font == font ? last?.measured : nil] {
            switch measured?.glyphs {
            case .shaped(let shaped) where shaped.fits(frame.width): return shaped
            case .missingFont: return nil
            default: break
            }
        }
        guard sizer.isCoreText, spans.isEmpty, frame.width.isFinite, text.utf8.count <= TextCaches.maxShapedLength else {
            return nil
        }
        return measure(at: frame.width).shaped.flatMap { $0.fits(frame.width) ? $0 : nil }
    }

    override func paint(_ emitter: Emitter) {
        let font = font(at: frame.width)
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
        run.glyphs.shaped = shaped(font)
        emitter.textRuns.append(run)
    }
}

final class NumericTextNode: LeafNode {
    let stream: GPUNumericStream
    let maxSlots: Int
    let slotAdvance: Float
    let charset: String
    let font: FontSpec
    let color: ColorRGBA
    let alignment: TextAlignment
    private let metrics: CoreTextMeasurer.FixedCellMetrics

    init(
        id: UInt64,
        stream: GPUNumericStream,
        maxSlots: Int,
        slotAdvance: Float,
        charset: String,
        font: FontSpec,
        color: ColorRGBA,
        alignment: TextAlignment,
        sizer: TextSizer
    ) {
        self.stream = stream
        self.maxSlots = max(1, maxSlots)
        self.slotAdvance = max(0, slotAdvance)
        self.charset = charset
        self.font = font
        self.color = color
        self.alignment = alignment
        metrics = sizer.fixedCellMetrics(for: font)
        super.init(id: id)
    }

    override func immediateSize(_ proposal: ProposedSize) -> Size2D {
        let advance = slotAdvance > 0 ? slotAdvance : metrics.advance
        let idealWidth = (advance * Float(maxSlots)).rounded(.up)
        let width = proposal.width.flatMap { $0.isFinite ? min($0, idealWidth) : nil } ?? idealWidth
        return Size2D(width: max(0, width), height: metrics.lineHeight)
    }

    override func paint(_ emitter: Emitter) {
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

    var flexible: FlexibleAxes {
        switch self {
        case .fill, .square: .both
        case .flexibleWidth: .horizontal
        case .fixed: []
        }
    }
}

/// GPU-native SDF leaf: copies `template` and stamps frame / clip / opacity / zIndex / nodeID at emit time.
final class ShapeNode: LeafNode {
    let template: RenderPrimitive
    let sizing: ShapeSizing
    let stream: GPURingStream?

    init(id: UInt64, template: RenderPrimitive, sizing: ShapeSizing, stream: GPURingStream? = nil) {
        self.template = template
        self.sizing = sizing
        self.stream = stream
        super.init(id: id, flexible: sizing.flexible)
    }

    override func immediateSize(_ proposal: ProposedSize) -> Size2D {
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

    override func paint(_ emitter: Emitter) {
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
final class LineNode: LeafNode {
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

    override func immediateSize(_ proposal: ProposedSize) -> Size2D {
        Size2D(width: max(0, from.x, to.x), height: max(0, from.y, to.y))
    }

    override func paint(_ emitter: Emitter) {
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

final class CanvasNode: LeafNode {
    let size: Size2D?
    let draw: @Sendable (Rect2D, inout PrimitiveEmitter) -> Void

    init(id: UInt64, size: Size2D?, draw: @escaping @Sendable (Rect2D, inout PrimitiveEmitter) -> Void) {
        self.size = size
        self.draw = draw
        super.init(id: id, flexible: size == nil ? .both : [])
    }

    override func immediateSize(_ proposal: ProposedSize) -> Size2D {
        size ?? Size2D(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }

    override func paint(_ emitter: Emitter) {
        var canvas = PrimitiveEmitter(bounds: frame)
        draw(frame, &canvas)
        // Local `transformed` scopes become global GPU spaces (parents first, so ids stay ordered).
        var spaces = [emitter.space]
        for local in canvas.transformSpaces {
            let parent = spaces[Int(local.parent)]
            let groupId = emitter.allocateSpace()
            let clip = local.parent == 0 ? local.outerClip.intersected(with: emitter.clip) : local.outerClip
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

final class PaddingNode: WrapperNode {
    let insets: EdgeInsets

    init(id: UInt64, insets: EdgeInsets, child: LayoutNode) {
        self.insets = insets
        super.init(id: id, child: child)
    }


    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D {
        let size = await child.measure(proposal.inset(by: insets))
        return Size2D(width: size.width + insets.horizontalTotal, height: size.height + insets.verticalTotal)
    }

    override func placeChildren(in rect: Rect2D) async {
        await child.place(in: rect.inset(by: insets))
    }

}

@usableFromInline
struct FrameSpec: Sendable {
    @usableFromInline var width, height, minWidth, maxWidth, minHeight, maxHeight: Float?
    @usableFromInline var alignment: Alignment

    @inlinable
    init(width: Float?, height: Float?, minWidth: Float?, maxWidth: Float?, minHeight: Float?, maxHeight: Float?,
         alignment: Alignment) {
        self.width = width
        self.height = height
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.alignment = alignment
    }
}

/// SwiftUI `frame` semantics: fixed dimensions win; otherwise min/max clamp the child against the proposal.
final class FrameNode: WrapperNode {
    let spec: FrameSpec

    init(id: UInt64, spec: FrameSpec, child: LayoutNode) {
        self.spec = spec
        var flexible: FlexibleAxes = []
        if spec.width == nil, spec.maxWidth != nil || child.flexible.contains(.horizontal) { flexible.insert(.horizontal) }
        if spec.height == nil, spec.maxHeight != nil || child.flexible.contains(.vertical) { flexible.insert(.vertical) }
        super.init(id: id, flexible: flexible, child: child)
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

    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D {
        let size = await child.measure(childProposal(proposal))
        return Size2D(
            width: Self.resolve(fixed: spec.width, minimum: spec.minWidth, maximum: spec.maxWidth, proposed: proposal.width, child: size.width),
            height: Self.resolve(fixed: spec.height, minimum: spec.minHeight, maximum: spec.maxHeight, proposed: proposal.height, child: size.height)
        )
    }

    override func placeChildren(in rect: Rect2D) async {
        let size = await child.measure(childProposal(ProposedSize(rect.size)))
        await child.place(in: spec.alignment.place(size, in: rect))
    }

}

/// `background` / `overlay`: sized by `main`; the decoration is proposed `main`'s size and centred on it.
final class DecorationNode: ContainerNode {
    let main: LayoutNode
    let decoration: LayoutNode?
    let inFront: Bool

    init(id: UInt64, main: LayoutNode, decoration: LayoutNode?, inFront: Bool) {
        self.main = main
        self.decoration = decoration
        self.inFront = inFront
        super.init(id: id, flexible: main.flexible, height: max(main.height, decoration?.height ?? 0) + 1)
    }

    override func appendChildren(to list: inout [LayoutNode]) {
        list.append(main)
        if let decoration { list.append(decoration) }
    }

    override func sizeThatFits(_ proposal: ProposedSize) async -> Size2D { await main.measure(proposal) }

    override func placeChildren(in rect: Rect2D) async {
        await main.place(in: rect)
        guard let decoration else { return }
        await decoration.place(in: Alignment.center.place(await decoration.measure(ProposedSize(rect.size)), in: rect))
    }

    override func emitChildren(_ emitter: Emitter) async {
        if !inFront, let decoration { await decoration.emit(emitter) }
        await main.emit(emitter)
        if inFront, let decoration { await decoration.emit(emitter) }
    }
}

/// Pass-through layout that changes inherited emit state (clip / opacity / zIndex).
final class EffectNode: WrapperNode {
    enum Effect {
        case inert
        case clip
        case opacity(Float)
        case zIndex(Int32)
    }

    let effect: Effect

    init(id: UInt64, effect: Effect, child: LayoutNode) {
        self.effect = effect
        super.init(id: id, child: child)
    }


    override func emitChildren(_ emitter: Emitter) async {
        switch effect {
        case .inert:
            let saved = emitter.inert
            emitter.inert = true
            await child.emit(emitter)
            emitter.inert = saved
        case .clip:
            let saved = emitter.clip
            emitter.clip = saved.intersected(with: frame)
            await child.emit(emitter)
            emitter.clip = saved
        case .opacity(let value):
            let saved = emitter.opacity
            emitter.opacity = saved * value
            await child.emit(emitter)
            emitter.opacity = saved
        case .zIndex(let value):
            let saved = emitter.zIndex
            emitter.zIndex = saved &+ value
            if value != 0 { emitter.needsZSort = true }
            await child.emit(emitter)
            emitter.zIndex = saved
        }
    }
}

/// `.chamfer(...)`: re-shapes the view's own rounded-rect decorations (those exactly covering its frame)
/// into `.chamferRect`; emits a border-only chamfer outline when there is nothing to re-shape.
final class ChamferNode: WrapperNode {
    let cut: Float
    let border: ColorRGBA
    let borderWidth: Float

    init(id: UInt64, cut: Float, border: ColorRGBA, borderWidth: Float, child: LayoutNode) {
        self.cut = cut
        self.border = border
        self.borderWidth = borderWidth
        super.init(id: id, child: child)
    }


    override func emitChildren(_ emitter: Emitter) async {
        let start = emitter.primitives.count
        await child.emit(emitter)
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
final class InteractionNode: WrapperNode {
    var handlers: InteractionHandlers

    init(id: UInt64, handlers: InteractionHandlers, child: LayoutNode) {
        self.handlers = handlers
        super.init(id: id, child: child)
    }


    override func emitChildren(_ emitter: Emitter) async {
        emitter.addHitRegion(nodeID: id, frame: frame, handlers: handlers)
        await child.emit(emitter)
    }
}
