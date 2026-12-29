import Foundation
import QuartzCore

/// Per-primitive GPU animation parameters evaluated directly in the vertex shader
/// with zero layout passes or scene buffer rebuilds.
public struct PrimitiveMotion: Equatable, Hashable, Sendable {
    /// Center of rotation in viewport point coordinates.
    public var pivot: Point2D
    /// Angular speed in full revolutions (cycles) per second. `0` means static.
    public var rate: Float
    /// Initial phase offset in cycles `[0, 1)` at `clock == 0`.
    public var phase: Float

    public init(pivot: Point2D = .zero, rate: Float = 0, phase: Float = 0) {
        self.pivot = pivot
        self.rate = rate
        self.phase = phase
    }

    public static let none = PrimitiveMotion()
    public var isAnimated: Bool { rate != 0 && rate.isFinite }
}

/// Shared monotonic timebase and rate quantization for seamless GPU animation wraps.
public enum GPUMotionClock {
    /// Repeating wrap period in seconds. Quantizing rates to `1 / wrapPeriod` ensures
    /// `rate * wrapPeriod` is an integer, so the phase wraps with zero discontinuity.
    public static let wrapPeriod: Double = 256

    /// An absolute epoch at launch, then a monotonic clock that includes sleep.
    /// A wall-clock correction cannot move an in-flight animation backwards.
    public struct PersistentTimeline: Sendable {
        private let origin: Double
        private let start: ContinuousClock.Instant

        public init(wall: Date = Date(), start: ContinuousClock.Instant = .now) {
            origin = wall.timeIntervalSinceReferenceDate
            self.start = start
        }

        public func time(at instant: ContinuousClock.Instant = .now) -> Double {
            let parts = start.duration(to: instant).components
            return origin + Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        }
    }

    @TaskLocal private static var optsIn = false
    /// The first use of the clock fixes this for the life of the process. Only `usePersistentTimeline()`
    /// evaluates it with `optsIn` set.
    private static let persistent: PersistentTimeline? = optsIn ? PersistentTimeline() : nil

    /// Opt in before creating any scenes or hosts. Repeated calls preserve the original epoch.
    /// Stops the process if the clock was already read without this call.
    public static func usePersistentTimeline() {
        guard $optsIn.withValue(true, operation: { persistent }) != nil else {
            fatalError("Call GPUMotionClock.usePersistentTimeline() before the first use of GPUMotionClock")
        }
    }

    public static func now() -> Double {
        persistent?.time() ?? CACurrentMediaTime()
    }

    package static func displayTime(_ timestamp: Double) -> Double {
        guard let clock = persistent else { return timestamp }
        return clock.time() + (timestamp - CACurrentMediaTime())
    }

    public static func wrapped(_ time: Double) -> Float {
        guard time.isFinite else { return 0 }
        let rem = time.truncatingRemainder(dividingBy: wrapPeriod)
        return Float(rem < 0 ? rem + wrapPeriod : rem)
    }

    /// Quantizes `rate` (cycles/sec) to an exact multiple of `1 / wrapPeriod`.
    public static func quantize(rate: Double) -> Float {
        guard rate.isFinite else { return 0 }
        let steps = (rate * wrapPeriod).rounded()
        return Float(steps / wrapPeriod)
    }
}

/// Phase-continuous GPU rotor descriptor. Rebase when speed changes or freeze when
/// motion is shed so visual rotation never jumps across speed or state transitions.
public struct GPURotor: Equatable, Hashable, Sendable, Codable {
    /// Quantized speed in cycles per second (`0` = frozen at `phase`).
    public var rate: Float
    /// Phase in cycles `[0, 1)` at `clock == 0`.
    public var phase: Float

    public init(rate: Float = 0, phase: Float = 0) {
        self.rate = rate.isFinite ? rate : 0
        self.phase = Self.normalizedCycles(Double(phase))
    }

    public var isSpinning: Bool { rate != 0 }

    /// Exact rotation in cycles `[0, 1)` at `time` (same timebase as `GPUMotionClock.now()`).
    public func cycles(at time: Double) -> Double {
        let t = Double(GPUMotionClock.wrapped(time))
        let raw = Double(phase) + Double(rate) * t
        return raw - floor(raw)
    }

    /// Exact rotation in radians `[0, 2π)` at `time`.
    public func radians(at time: Double) -> Double {
        cycles(at: time) * 2 * .pi
    }

    /// Returns a rotor spinning at quantized `newRate` (cycles/sec) with no angle jump at `time`.
    public func rebased(rate newRate: Double, at time: Double = GPUMotionClock.now()) -> GPURotor {
        let quantized = GPUMotionClock.quantize(rate: newRate)
        if quantized == rate { return self }
        let current = cycles(at: time)
        let t = Double(GPUMotionClock.wrapped(time))
        let nextPhase = Self.normalizedCycles(current - Double(quantized) * t)
        return GPURotor(rate: quantized, phase: nextPhase)
    }

    /// Freezes the rotor at its exact current angle at `time` (`rate = 0`).
    public func frozen(at time: Double = GPUMotionClock.now()) -> GPURotor {
        guard rate != 0 else { return self }
        return GPURotor(rate: 0, phase: Float(cycles(at: time)))
    }

    private static func normalizedCycles(_ value: Double) -> Float {
        guard value.isFinite else { return 0 }
        let frac = value - floor(value)
        return Float(frac >= 1 ? 0 : frac)
    }
}

/// Display-link frame pacing and power budget for continuous GPU animation.
public enum FrameRatePolicy: Equatable, Hashable, Sendable {
    /// Adapts automatically (up to 60 fps normally, 15 fps in Low Power Mode).
    case automatic
    /// Targets a fixed maximum frame rate (clamped to 1...120 fps). On iPhone more than 60 fps needs
    /// `CADisableMinimumFrameDurationOnPhone` in the Info.plist of the app.
    case capped(Int)
    /// Targets `maximum` normally and `lowPower` when macOS Low Power Mode is enabled.
    case adaptive(maximum: Int, lowPower: Int)
    /// Freezes continuous GPU animation while still rendering explicit scene updates.
    case onDemand

    public func effectiveFPS(lowPowerMode: Bool) -> Int {
        switch self {
        case .automatic:
            return lowPowerMode ? 15 : 60
        case .capped(let fps):
            return max(1, min(120, fps))
        case .adaptive(let maximum, let lowPower):
            let chosen = lowPowerMode ? lowPower : maximum
            return max(1, min(120, chosen))
        case .onDemand:
            return 0
        }
    }
}

/// Raw values are stable and append-only (`grid == 0` … `pulse == 5`, `arc == 6` …).
public enum GPUProceduralEffect: UInt32, Sendable, Hashable, Codable {
    case grid, shimmer, scanline, stripes, sparks, pulse
    /// Jagged 6-segment lightning bolt with two forks between local endpoints
    /// `parameters.xy` → `parameters.zw` (points relative to the frame center).
    case arc
    /// 16 ballistic embers spawned on a die perimeter of half extents `parameters.xy`
    /// (default `0.35 ×` the frame's half extents), white → `color` → `secondaryColor`.
    case ember
    /// Expanding ring (ease-out-expo) with per-channel RGB split. `parameters.x` is the
    /// final radius (default `0.95 ×` the smaller half extent), `parameters.y` the ring width.
    case shockwave
    /// Chromatic double outline (`color` / `secondaryColor`) jittering ±0.7 pt at 8 Hz.
    /// `parameters.y` is the stroke width. The interior is never drawn.
    case jitterOutline

    /// Additive VFX kinds that consume `secondaryColor`, `glow`, `intensity`, and the
    /// Reduce Motion flag. Earlier kinds render exactly as before.
    public var isAdditiveVFX: Bool { rawValue >= Self.arc.rawValue }
}

/// Speed is in cycles per second. A nonpositive duration loops indefinitely.
/// Parameters x/y override pitch and stroke in points. z/w offset the local origin.
///
/// `secondaryColor`, `glow` (bloom radius in points), `intensity` (`0..<2`, 8-bit on the GPU),
/// and `staticUnderReduceMotion` apply to additive VFX kinds (`arc` and later). When
/// `staticUnderReduceMotion` is set the effect renders frozen at `phase`.
public struct GPUEffectDescriptor: Sendable, Hashable, Codable {
    public var kind: GPUProceduralEffect
    public var parameters: SIMD4<Float>
    public var speed, phase: Float
    public var seed: UInt32
    public var startTime: Double
    public var duration: Float
    public var secondaryColor: ColorRGBA
    public var glow: Float
    public var intensity: Float
    public var staticUnderReduceMotion: Bool

    public init(kind: GPUProceduralEffect, parameters: SIMD4<Float> = .zero,
                speed: Float = 1, phase: Float = 0, seed: UInt32 = 0,
                startTime: Double = 0, duration: Float = 0,
                secondaryColor: ColorRGBA = .clear, glow: Float = 0, intensity: Float = 1,
                staticUnderReduceMotion: Bool = false) {
        self.kind = kind
        self.parameters = parameters
        self.speed = speed
        self.phase = phase
        self.seed = seed
        self.startTime = startTime
        self.duration = duration
        self.secondaryColor = secondaryColor
        self.glow = glow
        self.intensity = intensity
        self.staticUnderReduceMotion = staticUnderReduceMotion
    }

    private enum CodingKeys: String, CodingKey {
        case kind, parameters, speed, phase, seed, startTime, duration
        case secondaryColor, glow, intensity, staticUnderReduceMotion
    }

    // 0.6.0 payloads omit the VFX fields; decode them as their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(kind: try c.decode(GPUProceduralEffect.self, forKey: .kind),
                  parameters: try c.decode(SIMD4<Float>.self, forKey: .parameters),
                  speed: try c.decode(Float.self, forKey: .speed),
                  phase: try c.decode(Float.self, forKey: .phase),
                  seed: try c.decode(UInt32.self, forKey: .seed),
                  startTime: try c.decode(Double.self, forKey: .startTime),
                  duration: try c.decode(Float.self, forKey: .duration),
                  secondaryColor: (try c.decodeIfPresent(SIMD4<Float>.self, forKey: .secondaryColor)).map {
                      ColorRGBA(r: $0.x, g: $0.y, b: $0.z, a: $0.w)
                  } ?? .clear,
                  glow: try c.decodeIfPresent(Float.self, forKey: .glow) ?? 0,
                  intensity: try c.decodeIfPresent(Float.self, forKey: .intensity) ?? 1,
                  staticUnderReduceMotion: try c.decodeIfPresent(Bool.self, forKey: .staticUnderReduceMotion) ?? false)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(parameters, forKey: .parameters)
        try c.encode(speed, forKey: .speed)
        try c.encode(phase, forKey: .phase)
        try c.encode(seed, forKey: .seed)
        try c.encode(startTime, forKey: .startTime)
        try c.encode(duration, forKey: .duration)
        try c.encode(secondaryColor.simd, forKey: .secondaryColor)
        try c.encode(glow, forKey: .glow)
        try c.encode(intensity, forKey: .intensity)
        try c.encode(staticUnderReduceMotion, forKey: .staticUnderReduceMotion)
    }

    /// True while the GPU needs fresh frames: a moving effect, or a frozen one-shot that still has to expire.
    package var needsAnimationFrames: Bool {
        speed != 0 && !(kind.isAdditiveVFX && staticUnderReduceMotion && duration <= 0)
    }
}

public enum GPUTimingCurve: UInt32, Sendable, Hashable, Codable {
    case linear, easeInOut, easeOut
}

public struct GPUTimeline: Sendable, Hashable, Codable {
    public var startTime: Double
    public var duration: Float
    public var curve: GPUTimingCurve
    public var repeats: Bool

    public init(startTime: Double = GPUMotionClock.now(), duration: Float,
                curve: GPUTimingCurve = .linear, repeats: Bool = false) {
        self.startTime = startTime
        self.duration = duration
        self.curve = curve
        self.repeats = repeats
    }

    package var end: Double {
        repeats && duration > 0 ? .infinity : startTime + Double(max(0, duration))
    }

    // CPU mirror for input and accessibility queries during GPU interpolation.
    package func progress(at time: Double) -> Float {
        guard time >= startTime else { return 0 }
        guard duration > 0 else { return 1 }
        let elapsed = (time - startTime) / Double(duration)
        let t = Float(repeats ? elapsed - floor(elapsed) : min(1, elapsed))
        switch curve {
        case .linear: return t
        case .easeInOut: return t * t * (3 - 2 * t)
        case .easeOut: return 1 - (1 - t) * (1 - t) * (1 - t)
        }
    }
}

public enum CRTTransitionKind: UInt32, Sendable, Hashable, Codable {
    case powerOn, powerOff, glitch
    /// Single smooth 0.25 s Gaussian phosphor flash (peak 0.28 × intensity). WCAG 2.3.1-safe:
    /// one pulse per transition; callers keep impacts at or below one per two seconds.
    case impact
}

public struct CRTTransition: Sendable, Hashable, Codable {
    public var kind: CRTTransitionKind
    public var timeline: GPUTimeline
    public var intensity: Float
    public var seed: UInt32

    public init(kind: CRTTransitionKind, timeline: GPUTimeline, intensity: Float = 1, seed: UInt32 = 0) {
        self.kind = kind
        self.timeline = timeline
        self.intensity = intensity
        self.seed = seed
    }
}

public struct ScrollTransition: Sendable, Hashable {
    public var from, to: Float
    public var timeline: GPUTimeline

    public init(from: Float, to: Float, timeline: GPUTimeline) {
        self.from = from
        self.to = to
        self.timeline = timeline
    }

    package func clamped(to overflow: Float) -> Self {
        Self(from: min(overflow, max(0, from)), to: min(overflow, max(0, to)), timeline: timeline)
    }

    package func offset(at time: Double) -> Float {
        from + (to - from) * timeline.progress(at: time)
    }
}

/// GPU-interpolated flight of one `Surface3D` (or `Scene3D`) between two placements. The renderer and
/// the engine's hit-testing evaluate the same CPU timeline, so neither needs a layout pass.
/// A zero-duration timeline snaps to `to` immediately (Reduce Motion).
public struct SpatialTransition: Sendable, Hashable, Codable {
    public var id: String
    public var from, to: Transform3D
    public var timeline: GPUTimeline

    public init(id: String, from: Transform3D, to: Transform3D, timeline: GPUTimeline) {
        self.id = id
        self.from = from
        self.to = to
        self.timeline = timeline
    }

    public func transform(at time: Double) -> Transform3D {
        from.interpolated(to: to, t: timeline.progress(at: time))
    }

    package func isRunning(at time: Double) -> Bool { timeline.end > time }
}

/// Camera flight of one `Viewport3D`. A zero-duration timeline snaps to `to` immediately (Reduce Motion).
public struct CameraTransition: Sendable, Hashable, Codable {
    public var viewportID: String
    public var from, to: Camera3D
    public var timeline: GPUTimeline

    public init(viewportID: String, from: Camera3D, to: Camera3D, timeline: GPUTimeline) {
        self.viewportID = viewportID
        self.from = from
        self.to = to
        self.timeline = timeline
    }

    public func camera(at time: Double) -> Camera3D {
        from.interpolated(to: to, t: timeline.progress(at: time))
    }

    package func isRunning(at time: Double) -> Bool { timeline.end > time }
}

/// Runtime 3D state (camera / layer overrides and their transitions) shared by the engine and the renderer.
/// An override set against a declared value is dropped when a relayout changes that declared value.
package struct SpatialPresentation: Sendable, Equatable {
    package struct Override<Value: Sendable & Equatable>: Sendable, Equatable {
        package var value: Value
        package var declared: Value?
    }

    package var cameras = [String: Override<Camera3D>]()
    package var cameraTransitions = [String: CameraTransition]()
    package var transforms = [String: Override<Transform3D>]()
    package var transforms3DTransitions = [String: SpatialTransition]()
    package var debugDepth = [String: Bool]()

    package init() {}

    package var isEmpty: Bool {
        cameras.isEmpty && cameraTransitions.isEmpty && transforms.isEmpty && transforms3DTransitions.isEmpty
            && debugDepth.isEmpty
    }

    package func camera(id: String, declared: Camera3D, at time: Double) -> Camera3D {
        if let flight = cameraTransitions[id], flight.isRunning(at: time) { return flight.camera(at: time) }
        if let o = cameras[id], o.declared == nil || o.declared == declared { return o.value }
        return declared
    }

    package func transform(id: String, declared: Transform3D, at time: Double) -> Transform3D {
        if let flight = transforms3DTransitions[id], flight.isRunning(at: time) { return flight.transform(at: time) }
        if let o = transforms[id], o.declared == nil || o.declared == declared { return o.value }
        return declared
    }

    package func isAnimating(at time: Double) -> Bool {
        cameraTransitions.values.contains { $0.isRunning(at: time) }
            || transforms3DTransitions.values.contains { $0.isRunning(at: time) }
    }

    package mutating func setCamera(_ camera: Camera3D, id: String, declared: Camera3D?) {
        cameraTransitions[id] = nil
        cameras[id] = Override(value: camera, declared: declared)
    }

    package mutating func play(_ flight: CameraTransition, declared: Camera3D?) {
        cameraTransitions[flight.viewportID] = flight
        cameras[flight.viewportID] = Override(value: flight.to, declared: declared)
    }

    package mutating func setTransform(_ transform: Transform3D, id: String, declared: Transform3D?) {
        transforms3DTransitions[id] = nil
        transforms[id] = Override(value: transform, declared: declared)
    }

    package mutating func play(_ flight: SpatialTransition, declared: Transform3D?) {
        transforms3DTransitions[flight.id] = flight
        transforms[flight.id] = Override(value: flight.to, declared: declared)
    }

    /// Adopts / invalidates overrides against a freshly laid-out scene and drops finished flights.
    package mutating func reconcile(with scene: RenderScene, at time: Double) {
        for vp in scene.viewports3D {
            guard var o = cameras[vp.id] else { continue }
            if o.declared == nil {
                o.declared = vp.camera
                cameras[vp.id] = o
            } else if o.declared != vp.camera {
                cameras[vp.id] = nil
                cameraTransitions[vp.id] = nil
            }
        }
        func adopt(_ id: String, _ declared: Transform3D) {
            guard var o = transforms[id] else { return }
            if o.declared == nil {
                o.declared = declared
                transforms[id] = o
            } else if o.declared != declared {
                transforms[id] = nil
                transforms3DTransitions[id] = nil
            }
        }
        for layer in scene.spatialLayers { adopt(layer.id, layer.declared) }
        for mesh in scene.meshes3D { adopt(mesh.id, mesh.transform) }
        cameraTransitions = cameraTransitions.filter { $0.value.isRunning(at: time) }
        transforms3DTransitions = transforms3DTransitions.filter { $0.value.isRunning(at: time) }
    }

    /// Resolves every coordinate space of `scene` at `time` with these overrides applied.
    package func spaces(for scene: RenderScene, at time: Double, scrollOffset: (ScrollRegionInfo) -> Point2D,
                        transform: (TransformRegionInfo) -> GroupTransform) -> [SpaceTransform] {
        scene.resolveSpaces(scrollOffset: scrollOffset, transform: transform,
                            spatial: { id, declared in self.transform(id: id, declared: declared, at: time) },
                            camera: { self.camera(id: $0.id, declared: $0.camera, at: time) })
    }

    package func meshes(for scene: RenderScene, spaces: [SpaceTransform], at time: Double) -> [ResolvedMesh3D] {
        scene.resolveMeshes(spaces: spaces,
                            spatial: { id, declared in self.transform(id: id, declared: declared, at: time) },
                            camera: { self.camera(id: $0.id, declared: $0.camera, at: time) },
                            debugDepth: { debugDepth[$0] })
    }
}
