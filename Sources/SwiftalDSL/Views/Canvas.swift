import SwiftalCore

/// Escape hatch emitting arbitrary GPU primitives inside any layout.
///
/// `draw` runs on the background layout queue during the emit pass and receives the canvas's
/// placed frame in viewport coordinates. The engine then intersects each primitive's `clipRect`
/// with the inherited clip, multiplies opacity, offsets `zIndex`, and fills a zero `nodeID`.
/// With `size == nil` the canvas fills its proposal like a shape.
public struct Canvas: SwiftalView {
    public typealias Body = Never
    public let size: Size2D?
    public let draw: @Sendable (Rect2D, inout PrimitiveEmitter) -> Void

    public init(size: Size2D? = nil, draw: @escaping @Sendable (Rect2D, inout PrimitiveEmitter) -> Void) {
        self.size = size
        self.draw = draw
    }
}

/// Collects primitives / text runs / streams drawn by a `Canvas`.
public struct PrimitiveEmitter: Sendable {
    public let bounds: Rect2D
    public private(set) var primitives: [RenderPrimitive] = []
    public private(set) var textRuns: [TextRun] = []
    public private(set) var streams: [GPURingStream] = []

    public init(bounds: Rect2D) {
        self.bounds = bounds
    }

    public mutating func emit(_ primitive: RenderPrimitive) {
        primitives.append(primitive)
    }

    public mutating func emit(_ run: TextRun) {
        textRuns.append(run)
    }

    /// Emits a GPU procedural effect. Non-nil `secondary`, `glow`, `intensity` and
    /// `staticUnderReduceMotion` override the descriptor and drive additive VFX kinds
    /// (`.arc`, `.ember`, `.shockwave`, `.jitterOutline`). They are packed into the existing
    /// 128-byte instance, so no extra GPU buffers are allocated.
    public mutating func effect(_ descriptor: GPUEffectDescriptor, in frame: Rect2D, color: ColorRGBA,
                                border: ColorRGBA = .clear, cornerRadius: Float = 0,
                                secondary: ColorRGBA? = nil, glow: Float? = nil, intensity: Float? = nil,
                                staticUnderReduceMotion: Bool? = nil) {
        var descriptor = descriptor
        if let secondary { descriptor.secondaryColor = secondary }
        if let glow { descriptor.glow = glow }
        if let intensity { descriptor.intensity = intensity }
        if let staticUnderReduceMotion { descriptor.staticUnderReduceMotion = staticUnderReduceMotion }
        emit(RenderPrimitive(frame: frame, kind: .roundedRect, fill: color, borderColor: border,
                             borderWidth: border.a > 0 ? 1 : 0, cornerRadius: cornerRadius, effect: descriptor))
    }

    public mutating func roundedRect(
        _ frame: Rect2D,
        fill: ColorRGBA,
        cornerRadius: Float = 0,
        border: ColorRGBA = .clear,
        borderWidth: Float = 0,
        glow: Float = 0
    ) {
        emit(RenderPrimitive(frame: frame, kind: .roundedRect, fill: fill, borderColor: border,
                             borderWidth: borderWidth, cornerRadius: cornerRadius, glowRadius: glow))
    }

    public mutating func chamferRect(
        _ frame: Rect2D,
        cut: Float,
        fill: ColorRGBA,
        border: ColorRGBA = .clear,
        borderWidth: Float = 0,
        glow: Float = 0
    ) {
        emit(RenderPrimitive(frame: frame, kind: .chamferRect, fill: fill, borderColor: border,
                             borderWidth: borderWidth, cornerRadius: cut, glowRadius: glow))
    }

    public mutating func circle(_ frame: Rect2D, fill: ColorRGBA, ringWidth: Float = 0, sweep: Float = 1) {
        emit(RenderPrimitive(frame: frame, kind: .circle, fill: fill, borderColor: fill, param0: ringWidth, param1: sweep))
    }

    public mutating func line(from: Point2D, to: Point2D, color: ColorRGBA, width: Float = 1.5, glow: Float = 4) {
        let pad = width * 0.5 + glow
        let frame = Rect2D(
            x: min(from.x, to.x) - pad,
            y: min(from.y, to.y) - pad,
            width: abs(to.x - from.x) + pad * 2,
            height: abs(to.y - from.y) + pad * 2
        )
        emit(RenderPrimitive(frame: frame, kind: .lineSegment, fill: color, borderColor: color, borderWidth: width,
                             glowRadius: glow, param0: from.x, param1: from.y, param2: to.x, param3: to.y))
    }

    public mutating func sparkline(
        _ stream: GPURingStream,
        frame: Rect2D,
        color: ColorRGBA = .cyan,
        strokeWidth: Float = 2,
        fillAlpha: Float = 0.22
    ) {
        streams.append(stream)
        emit(RenderPrimitive(frame: frame, kind: .sparklineSlot, fill: color, borderColor: color, borderWidth: strokeWidth,
                             param0: strokeWidth, param1: fillAlpha, streamID: stream.id))
    }

    public mutating func text(_ string: String, frame: Rect2D, font: FontSpec = .body, color: ColorRGBA = .text,
                              alignment: TextAlignment = .leading) {
        emit(TextRun(text: string, frame: frame, font: font, color: color, alignment: alignment))
    }

    /// Evaluates `body` once during layout emission and attaches GPU-driven rotation
    /// around `pivot` to every `.lineSegment` emitted inside the scope.
    ///
    /// Rotating primitives advance on the GPU via `Uniforms.clock` with zero layout
    /// passes or buffer rebuilds. Non-line primitives remain static.
    public mutating func rotating(
        about pivot: Point2D,
        rate: Float,
        phase: Float = 0,
        _ body: (inout PrimitiveEmitter) -> Void
    ) {
        let start = primitives.count
        body(&self)
        let motion = PrimitiveMotion(pivot: pivot, rate: rate, phase: phase)
        guard motion.isAnimated || motion.phase != 0 else { return }
        for i in start..<primitives.count {
            if primitives[i].kind == .lineSegment {
                primitives[i].motion = motion
            }
        }
    }

    /// Convenience overload attaching a phase-continuous `GPURotor` to emitted `.lineSegment`s.
    public mutating func rotating(
        about pivot: Point2D,
        rotor: GPURotor,
        _ body: (inout PrimitiveEmitter) -> Void
    ) {
        rotating(about: pivot, rate: rotor.rate, phase: rotor.phase, body)
    }
}

extension Canvas: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(CanvasNode(id: context.nodeID(.canvas), size: size, draw: draw))
    }
}
