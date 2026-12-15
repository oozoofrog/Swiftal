import SwiftalCore

/// Filled rounded rectangle (`.roundedRect`); fills the proposed size like a SwiftUI `Shape`.
public struct RoundedRect: SwiftalView {
    public typealias Body = Never
    public let cornerRadius: Float
    public let fill: ColorRGBA

    // Keep this at <= 24 bytes: larger values are heap-boxed by the `as? any ResolvableView` cast in
    // `resolveView`, once per node. Gradients go through `.linearGradient(...)` instead.
    public init(cornerRadius: Float = 8, fill: ColorRGBA = .surface) {
        self.cornerRadius = cornerRadius
        self.fill = fill
    }
}

/// Disc or ring (`.circle`; `param0` = ring width, `param1` = sweep). Sizes to the largest fitting square.
public struct Circle: SwiftalView {
    public typealias Body = Never
    public let fill: ColorRGBA
    public let ringWidth: Float
    public let sweep: Float

    // 24 bytes, the inline existential buffer size (see `RoundedRect`).
    public init(fill: ColorRGBA = .cyan, ringWidth: Float = 0, sweep: Float = 1) {
        self.fill = fill
        self.ringWidth = ringWidth
        self.sweep = sweep
    }
}

/// Segmented heat / progress bar (`.heatBar`). Fills the proposed width; 8 pt tall unless framed.
/// The track colour travels in `RenderPrimitive.borderColor`.
public struct HeatBar: SwiftalView {
    public typealias Body = Never
    public let fraction: Float
    public let segments: Int
    public let gap: Float
    public let fill: ColorRGBA
    public let track: ColorRGBA

    public init(fraction: Float, segments: Int = 12, gap: Float = 2, fill: ColorRGBA = .cyan, track: ColorRGBA = .track) {
        self.fraction = fraction
        self.segments = segments
        self.gap = gap
        self.fill = fill
        self.track = track
    }
}

/// Glowing line segment (`.lineSegment`). `from` / `to` are local to the view, whose size is the
/// endpoints' bounding box from the local origin; the primitive carries viewport-space endpoints.
public struct LineTrace: SwiftalView {
    public typealias Body = Never
    public let from: Point2D
    public let to: Point2D
    public let color: ColorRGBA
    public let width: Float
    public let glow: Float

    public init(from: Point2D, to: Point2D, color: ColorRGBA = .cyan, width: Float = 1.5, glow: Float = 4) {
        self.from = from
        self.to = to
        self.color = color
        self.width = width
        self.glow = glow
    }
}

/// Zero-copy GPU sparkline slot bound to a `GPURingStream` (`.sparklineSlot`, `streamID = stream.id`).
/// The engine registers the stream with its `SwiftalSceneConsumer` the first time it is emitted.
public struct Sparkline: SwiftalView {
    public typealias Body = Never
    public let stream: GPURingStream
    public let color: ColorRGBA
    public let strokeWidth: Float
    public let fillAlpha: Float
    /// Leave empty slots on the left while the stream fills, keeping sample spacing constant.
    public let reservesCapacity: Bool

    public init(stream: GPURingStream, color: ColorRGBA = .cyan, strokeWidth: Float = 2, fillAlpha: Float = 0.22,
                reservesCapacity: Bool = false) {
        self.stream = stream
        self.color = color
        self.strokeWidth = strokeWidth
        self.fillAlpha = fillAlpha
        self.reservesCapacity = reservesCapacity
    }
}

extension RoundedRect: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(ShapeNode(
            id: context.nodeID(.shape),
            template: RenderPrimitive(frame: .zero, kind: .roundedRect, fill: fill, cornerRadius: cornerRadius),
            sizing: .fill(ideal: Size2D(width: 10, height: 10))
        ))
    }
}

extension Circle: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(ShapeNode(
            id: context.nodeID(.shape),
            template: RenderPrimitive(frame: .zero, kind: .circle, fill: fill, borderColor: fill, param0: ringWidth, param1: sweep),
            sizing: .square(ideal: 24)
        ))
    }
}

extension HeatBar: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(ShapeNode(
            id: context.nodeID(.shape),
            template: RenderPrimitive(
                frame: .zero,
                kind: .heatBar,
                fill: fill,
                borderColor: track,
                param0: min(1, max(0, fraction)),
                param1: Float(max(1, segments)),
                param2: gap
            ),
            sizing: .flexibleWidth(height: 8, idealWidth: 120)
        ))
    }
}

extension LineTrace: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(LineNode(id: context.nodeID(.line), from: from, to: to, color: color, width: width, glow: glow))
    }
}

extension Sparkline: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(ShapeNode(
            id: context.nodeID(.shape),
            template: RenderPrimitive(
                frame: .zero,
                kind: .sparklineSlot,
                fill: color,
                borderColor: color,
                borderWidth: strokeWidth,
                param0: strokeWidth,
                param1: fillAlpha,
                param2: reservesCapacity ? Float(stream.capacity) : 0,
                streamID: stream.id
            ),
            sizing: .fill(ideal: Size2D(width: 120, height: 32)),
            stream: stream
        ))
    }
}
