import SwiftalCore

/// Escape hatch emitting arbitrary GPU primitives inside any layout.
///
/// `draw` runs in the background layout pass, during emit, and receives the canvas's
/// placed frame in viewport coordinates. Wrap a drawing in `PrimitiveEmitter.translated(by:clip:_:)` to start at zero
/// instead. The engine then intersects each primitive's `clipRect`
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
    var frame: Rect2D
    let declared: GroupTransform
    var parent: UInt32
    let clips: Bool
    /// The clip around the scope, in the coordinates of its parent.
    var outerClip: Rect2D = .infinite
}

/// Collects primitives / text runs / streams drawn by a `Canvas`.
public struct PrimitiveEmitter: Sendable {
    /// The canvas. Inside `translated(by:clip:_:)`, it is given in the coordinates of the scope.
    public private(set) var bounds: Rect2D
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

    /// Emits `body` moved by `offset`, so a drawing can start at zero and stand anywhere:
    /// `out.translated(by: frame.origin) { drawGauge(&$0) }`. `clip` is in the coordinates of `body`.
    ///
    /// The numbers are moved while the scene is built. For content that moves between layouts, use `transformed`.
    public mutating func translated(by offset: Point2D, clip: Rect2D? = nil, _ body: (inout PrimitiveEmitter) -> Void) {
        let start = mark(), outer = bounds, attraction = particleAttraction
        particleAttraction = nil
        bounds = outer.offset(by: Point2D(x: -offset.x, y: -offset.y))
        body(&self)
        bounds = outer
        move(from: start, by: offset, clip: clip)
        particleAttraction = particleAttraction ?? attraction
    }

    /// Adds everything that `recording` holds, moved by `offset`. `clip` is in the coordinates of the recording.
    ///
    /// Record a drawing once and place it in many canvases or layouts. Text keeps its measured size.
    public mutating func emit(_ recording: PrimitiveEmitter, at offset: Point2D = .zero, clip: Rect2D? = nil) {
        let start = mark(), morphs = UInt32(particleMorphs.count), attraction = particleAttraction
        let known = UInt32(recording.transformSpaces.count), base = UInt32(transformSpaces.count), space = localSpace
        func global(_ local: UInt32) -> UInt32 { local > 0 && local <= known ? base + local : space }
        for var scope in recording.transformSpaces {
            scope.parent = global(scope.parent)
            transformSpaces.append(scope)
        }
        primitives.reserveCapacity(primitives.count + recording.primitives.count)
        for var primitive in recording.primitives {
            primitive.scrollGroup = global(primitive.scrollGroup)
            if primitive.isMorph { primitive.streamID += morphs }
            primitives.append(primitive)
        }
        for var run in recording.textRuns {
            run.scrollGroup = global(run.scrollGroup)
            textRuns.append(run)
        }
        for var slot in recording.numericTextSlots {
            slot.scrollGroup = global(slot.scrollGroup)
            numericTextSlots.append(slot)
        }
        particleMorphs += recording.particleMorphs
        streams += recording.streams
        numericStreams += recording.numericStreams
        particleAttraction = recording.particleAttraction
        particleAttraction?.scrollGroup = global(recording.particleAttraction?.scrollGroup ?? 0)
        move(from: start, by: offset, clip: clip)
        particleAttraction = particleAttraction ?? attraction
    }

    private typealias Mark = (primitives: Int, textRuns: Int, slots: Int, spaces: Int)

    private func mark() -> Mark { (primitives.count, textRuns.count, numericTextSlots.count, transformSpaces.count) }

    /// Moves everything after `start`. A group moves with its origin, so its content needs the same offset. Only what
    /// stands directly in this scope takes `clip`: a group clips its content in coordinates that pan and zoom.
    private mutating func move(from start: Mark, by offset: Point2D, clip: Rect2D?) {
        let space = localSpace
        func moved(_ rect: Rect2D, in group: UInt32) -> Rect2D {
            var rect = rect
            if group == space, let clip { rect = rect == .infinite ? clip : rect.intersected(with: clip) }
            return rect == .infinite ? rect : rect.offset(by: offset)
        }
        for i in start.primitives..<primitives.count {
            primitives[i].frame = primitives[i].frame.offset(by: offset)
            primitives[i].clipRect = moved(primitives[i].clipRect, in: primitives[i].scrollGroup)
            if primitives[i].kind == .lineSegment {
                primitives[i].param0 += offset.x
                primitives[i].param1 += offset.y
                primitives[i].param2 += offset.x
                primitives[i].param3 += offset.y
            }
            // A point that stands still has a perspective around its pivot too, and that can be zero.
            if primitives[i].motion != .none || primitives[i].styleFlags & RenderPrimitive.spinningPointBit != 0 {
                primitives[i].motion.pivot.x += offset.x
                primitives[i].motion.pivot.y += offset.y
            }
        }
        for i in start.textRuns..<textRuns.count {
            textRuns[i].frame = textRuns[i].frame.offset(by: offset)
            textRuns[i].clipRect = moved(textRuns[i].clipRect, in: textRuns[i].scrollGroup)
        }
        for i in start.slots..<numericTextSlots.count {
            numericTextSlots[i].frame = numericTextSlots[i].frame.offset(by: offset)
            numericTextSlots[i].clipRect = moved(numericTextSlots[i].clipRect, in: numericTextSlots[i].scrollGroup)
        }
        for i in start.spaces..<transformSpaces.count {
            transformSpaces[i].frame = transformSpaces[i].frame.offset(by: offset)
            transformSpaces[i].outerClip = moved(transformSpaces[i].outerClip, in: transformSpaces[i].parent)
        }
        if var effect = particleAttraction {
            effect.center.x += offset.x
            effect.center.y += offset.y
            effect.region = effect.region?.offset(by: offset)
            if effect.protectedRegion != .zero { effect.protectedRegion = effect.protectedRegion.offset(by: offset) }
            effect.clipRect = moved(effect.clipRect, in: effect.scrollGroup)
            particleAttraction = effect
        }
    }

    /// RGBA texture quad bound to a `SwiftalTextureRegistry` entry (`uvRect` is normalized).
    public mutating func image(rect: Rect2D, textureKey: TextureKey,
                               uvRect: Rect2D = Rect2D(x: 0, y: 0, width: 1, height: 1),
                               cornerRadius: Float = 0, opacity: Float = 1,
                               contentMode: ImageContentMode = .stretch, tint: ColorRGBA = .white) {
        emit(RenderPrimitive(frame: rect, kind: .image, fill: tint, cornerRadius: cornerRadius, opacity: opacity,
                             param0: uvRect.x, param1: uvRect.y, param2: uvRect.width, param3: uvRect.height)
            .with(texture: textureKey).with(contentMode: contentMode))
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

    /// Joins `points` with straight lines. A translucent color shows where two lines meet.
    public mutating func polyline(_ points: [Point2D], color: ColorRGBA, width: Float = 1.5, glow: Float = 4) {
        for (from, to) in zip(points, points.dropFirst()) {
            line(from: from, to: to, color: color, width: width, glow: glow)
        }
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

    /// With a `lineLimit`, the text gets smaller until it fits into the width of `frame`, down to `minimumScaleFactor`
    /// times its font size. What is still too long ends in `…`.
    public mutating func text(_ string: String, frame: Rect2D, font: FontSpec = .body, color: ColorRGBA = .text,
                              alignment: TextAlignment = .leading, lineLimit: Int? = nil,
                              minimumScaleFactor: Float = 1) {
        var font = font
        if minimumScaleFactor < 1, let lineLimit {
            font = font.scaled(width: frame.width, lineLimit: lineLimit, minimumScaleFactor: minimumScaleFactor) {
                CoreTextMeasurer.shared.measured(string, font: $0, maxWidth: $1, lineLimit: $2)
            }
        }
        emit(TextRun(text: string, frame: frame, font: font, color: color, alignment: alignment, lineLimit: lineLimit))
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

extension Canvas {
    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? {
        CanvasNode(id: context.nodeID(.canvas), size: size, draw: draw)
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
