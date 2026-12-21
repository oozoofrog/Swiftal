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

/// Local `PrimitiveEmitter.transformed` scope (mapped to a global GPU transform group at emit time).
struct CanvasSpace: Sendable {
    let id: String
    let frame: Rect2D
    let declared: GroupTransform
    let parent: UInt32
    let clips: Bool
}

/// Collects primitives / text runs / streams drawn by a `Canvas`.
public struct PrimitiveEmitter: Sendable {
    public let bounds: Rect2D
    public private(set) var primitives: [RenderPrimitive] = []
    public private(set) var textRuns: [TextRun] = []
    public private(set) var numericTextSlots: [NumericTextSlot] = []
    public private(set) var streams: [GPURingStream] = []
    public private(set) var numericStreams: [GPUNumericStream] = []
    private(set) var transformSpaces: [CanvasSpace] = []
    /// 1-based index into `transformSpaces` of the innermost open `transformed` scope (0 = none).
    private var localSpace: UInt32 = 0

    private(set) var particleAttraction: ParticleAttraction?
    private(set) var particleMorphs: [ParticleMorph] = []

    /// Draw an independent, clipped point cloud at this position in paint order.
    public mutating func particleMorph(_ effect: ParticleMorph, in frame: Rect2D) {
        guard effect.count > 0, frame.width > 0, frame.height > 0 else { return }
        var marker = RenderPrimitive(frame: frame, kind: .circle, clipRect: frame,
                                     streamID: UInt32(particleMorphs.count))
        marker.styleFlags |= RenderPrimitive.morphBit
        particleMorphs.append(effect)
        emit(marker)
    }

    /// Attract particles from the whole composited viewport to this canvas.
    /// The last visible declaration in scene traversal owns the effect.
    public mutating func attractParticles(_ effect: ParticleAttraction) {
        var value = effect
        value.scrollGroup = localSpace
        particleAttraction = value
    }

    public init(bounds: Rect2D) {
        self.bounds = bounds
    }

    /// Appends `primitive`. Inside `transformed`, its `scrollGroup` is replaced by the scope's space.
    public mutating func emit(_ primitive: RenderPrimitive) {
        var primitive = primitive
        if localSpace > 0 { primitive.scrollGroup = localSpace }
        primitives.append(primitive)
    }

    public mutating func emit(_ run: TextRun) {
        var run = run
        if localSpace > 0 { run.scrollGroup = localSpace }
        textRuns.append(run)
    }

    public mutating func emit(_ slot: NumericTextSlot) {
        var slot = slot
        if localSpace > 0 { slot.scrollGroup = localSpace }
        numericTextSlots.append(slot)
    }

    /// Emits `body` inside a GPU transform group: `origin + (p - origin) * scale + offset`, with
    /// `origin = clip?.origin ?? bounds.origin`, clipped to `clip ?? bounds`. Update it at runtime with
    /// `SwiftalEngine.setTransform(_:forGroup:)` / `SwiftalHostView.setTransform(id:offset:scale:)` —
    /// pan and zoom then cost zero layout passes and zero geometry rebuilds.
    public mutating func transformed(id: String, offset: Point2D = .zero, scale: Float = 1, clip: Rect2D? = nil,
                                     _ body: (inout PrimitiveEmitter) -> Void) {
        transformSpaces.append(CanvasSpace(id: id, frame: clip ?? bounds,
                                           declared: GroupTransform(offset: offset, scale: scale),
                                           parent: localSpace, clips: true))
        let saved = localSpace
        localSpace = UInt32(transformSpaces.count)
        body(&self)
        localSpace = saved
    }

    /// RGBA texture quad bound to a `SwiftalTextureRegistry` entry (`uvRect` is normalized).
    public mutating func image(rect: Rect2D, textureKey: TextureKey,
                               uvRect: Rect2D = Rect2D(x: 0, y: 0, width: 1, height: 1),
                               cornerRadius: Float = 0, opacity: Float = 1,
                               contentMode: ImageContentMode = .stretch, tint: ColorRGBA = .white) {
        emit(RenderPrimitive(frame: rect, kind: .image, fill: tint, cornerRadius: cornerRadius, opacity: opacity,
                             param0: uvRect.x, param1: uvRect.y, param2: uvRect.width, param3: uvRect.height,
                             streamID: textureKey.id).with(contentMode: contentMode))
    }

    /// Soft drop shadow for a shape occupying `frame` (`shape`: `.roundedRect`, `.chamferRect` or `.circle`).
    public mutating func shadow(_ frame: Rect2D, cornerRadius: Float = 0, shape: PrimitiveKind = .roundedRect,
                                color: ColorRGBA = ColorRGBA.black.opacity(0.35), radius: Float = 8,
                                offsetX: Float = 0, offsetY: Float = 2) {
        emit(.shadow(for: frame, kind: shape, cornerRadius: cornerRadius, color: color, radius: radius,
                     offsetX: offsetX, offsetY: offsetY))
    }

    /// Rounded rectangle filled with a two-stop linear gradient.
    public mutating func linearGradient(_ frame: Rect2D, startColor: ColorRGBA, endColor: ColorRGBA,
                                        angleRadians: Float = 0, cornerRadius: Float = 0) {
        emit(RenderPrimitive(frame: frame, kind: .roundedRect, fill: startColor, cornerRadius: cornerRadius,
                             ).with(gradient: LinearGradient(startColor: startColor, endColor: endColor,
                                                             angleRadians: angleRadians)))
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
        glow: Float = 0,
        gradient: LinearGradient? = nil
    ) {
        emit(RenderPrimitive(frame: frame, kind: .roundedRect, fill: gradient?.startColor ?? fill, borderColor: border,
                             borderWidth: borderWidth, cornerRadius: cornerRadius, glowRadius: glow).with(gradient: gradient))
    }

    public mutating func chamferRect(
        _ frame: Rect2D,
        cut: Float,
        fill: ColorRGBA,
        border: ColorRGBA = .clear,
        borderWidth: Float = 0,
        glow: Float = 0,
        gradient: LinearGradient? = nil
    ) {
        emit(RenderPrimitive(frame: frame, kind: .chamferRect, fill: gradient?.startColor ?? fill, borderColor: border,
                             borderWidth: borderWidth, cornerRadius: cut, glowRadius: glow).with(gradient: gradient))
    }

    public mutating func circle(_ frame: Rect2D, fill: ColorRGBA, ringWidth: Float = 0, sweep: Float = 1,
                                gradient: LinearGradient? = nil) {
        emit(RenderPrimitive(frame: frame, kind: .circle, fill: gradient?.startColor ?? fill, borderColor: fill,
                             param0: ringWidth, param1: sweep).with(gradient: gradient))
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

    /// A looping point centered on an anchor. The travel vector is the full
    /// displacement per cycle. The particle fades at the ends so the reset
    /// is invisible. Adjacent points can share a rate and offset their phases.
    public mutating func flowPoint(at anchor: Point2D, travel: SIMD2<Float>, rate: Float,
                                   phase: Float, color: ColorRGBA, diameter: Float, trail: Float = 0) {
        let speed = GPUMotionClock.quantize(rate: Double(rate))
        guard speed != 0, phase.isFinite, travel.x.isFinite, travel.y.isFinite else {
            line(from: anchor, to: anchor, color: color, width: diameter, glow: 0)
            return
        }
        let tail = min(1, max(0, trail))
        let dx = abs(travel.x) * (0.5 + tail) + diameter / 2
        let dy = abs(travel.y) * (0.5 + tail) + diameter / 2
        var point = RenderPrimitive(frame: Rect2D(x: anchor.x - dx, y: anchor.y - dy, width: 2*dx, height: 2*dy),
                                    kind: .lineSegment, fill: color,
                                    borderColor: ColorRGBA(r: travel.x, g: travel.y, b: 0),
                                    borderWidth: diameter, cornerRadius: tail,
                                    param0: anchor.x, param1: anchor.y, param2: anchor.x, param3: anchor.y,
                                    motion: PrimitiveMotion(pivot: anchor, rate: speed, phase: phase))
        point.styleFlags |= RenderPrimitive.flowPointBit
        emit(point)
    }

    /// One point in a rigid cloud rotating around a shared axis. The position is
    /// local to the pivot, in points, with positive Z toward the viewer.
    public mutating func spinningPoint(_ position: SIMD3<Float>, about pivot: Point2D,
                                       axis: SIMD3<Float>, rate: Double, phase: Float = 0,
                                       focalDistance: Float, color: ColorRGBA, diameter: Float, glow: Float = 0) {
        let norm = (axis.x * axis.x + axis.y * axis.y + axis.z * axis.z).squareRoot()
        guard norm.isFinite, norm > 0, focalDistance.isFinite, focalDistance > 0 else { return }
        let n = axis / norm
        let x = pivot.x + position.x, y = pivot.y + position.y
        let pad = diameter * 0.5 + glow
        // A point is a zero-length line. Its unused stroke color and corner
        // radius carry the axis, focal distance and Z without a larger instance.
        var point = RenderPrimitive(frame: Rect2D(x: x - pad, y: y - pad, width: 2 * pad, height: 2 * pad),
                                    kind: .lineSegment, fill: color,
                                    borderColor: ColorRGBA(r: n.x, g: n.y, b: n.z, a: focalDistance),
                                    borderWidth: diameter, cornerRadius: position.z, glowRadius: glow,
                                    param0: x, param1: y, param2: x, param3: y,
                                    motion: PrimitiveMotion(pivot: pivot, rate: GPUMotionClock.quantize(rate: rate), phase: phase))
        point.styleFlags |= RenderPrimitive.spinningPointBit
        emit(point)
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

    public mutating func numericText(
        _ stream: GPUNumericStream,
        frame: Rect2D,
        font: FontSpec = .readout,
        color: ColorRGBA = .text,
        alignment: TextAlignment = .trailing,
        maxSlots: Int? = nil,
        slotAdvance: Float = 0,
        charset: String = GPUNumericStream.telemetryCharset
    ) {
        numericStreams.append(stream)
        emit(NumericTextSlot(
            streamID: stream.id,
            frame: frame,
            font: font,
            color: color,
            alignment: alignment,
            maxSlots: maxSlots ?? stream.maxSlots,
            slotAdvance: slotAdvance,
            charset: charset
        ))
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
            if primitives[i].kind == .lineSegment && !primitives[i].isFlowPoint {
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

extension RenderPrimitive {
    /// Drop-shadow primitive cast by a `kind` shape at `frame` (offset applied to the returned frame).
    public static func shadow(for frame: Rect2D, kind: PrimitiveKind = .roundedRect, cornerRadius: Float = 0,
                              color: ColorRGBA = ColorRGBA.black.opacity(0.35), radius: Float = 8,
                              offsetX: Float = 0, offsetY: Float = 2) -> RenderPrimitive {
        let shape: Float = switch kind {
        case .chamferRect: 1
        case .circle: 2
        default: 0
        }
        var moved = frame
        moved.x += offsetX
        moved.y += offsetY
        return RenderPrimitive(frame: moved, kind: .shadow, fill: color, cornerRadius: cornerRadius,
                               glowRadius: max(0, radius), param0: shape)
    }
}

extension RenderPrimitive {
    fileprivate func with(gradient: LinearGradient?) -> RenderPrimitive {
        var copy = self
        if let gradient { copy.gradient = gradient }
        return copy
    }

    fileprivate func with(contentMode: ImageContentMode) -> RenderPrimitive {
        var copy = self
        copy.contentMode = contentMode
        return copy
    }
}
