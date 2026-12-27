import Foundation
import SwiftalCore

struct TransformOverride: Sendable, Equatable {
    var value: GroupTransform
    /// Declared transform the override was set against; a relayout that changes it drops the override.
    var declared: GroupTransform?
}

struct RenderPresentation: Sendable {
    /// Vertical offset of the primary scroll region (legacy single-offset API).
    var offset: Float = 0
    var glassPointer = SIMD4<Float>.zero
    var scroll: ScrollTransition?
    var transition: CRTTransition?
    var focus: AccessibilityNode?
    /// Offsets of every scroll region by `ScrollRegionInfo.id`. The primary region's y lives in `offset`.
    var offsets = [String: Point2D]()
    var transforms = [String: TransformOverride]()
    /// Cameras, `Surface3D` / `Scene3D` placements, their flights and debug-depth flags.
    var spatial = SpatialPresentation()

    func offset(of region: ScrollRegionInfo, primary: String?, at time: Double) -> Point2D {
        var point = offsets[region.id] ?? .zero
        if region.id == primary { point.y = scroll?.offset(at: time) ?? offset }
        return point
    }

    func transform(of region: TransformRegionInfo) -> GroupTransform {
        if let o = transforms[region.id], o.declared == nil || o.declared == region.declared { return o.value }
        return region.declared
    }

    /// Content -> view mapping of every coordinate space at `time` (index = group id).
    func spaces(for scene: RenderScene, at time: Double) -> [SpaceTransform] {
        guard scene.hasCoordinateSpaces else { return [.identity] }
        let primary = scene.primaryScrollRegion?.id
        return spatial.spaces(for: scene, at: time, scrollOffset: { offset(of: $0, primary: primary, at: time) },
                              transform: { transform(of: $0) })
    }

    func uniforms(at time: Double, clockDriven: Bool) -> PresentationUniforms {
        let epoch = floor(time / GPUMotionClock.wrapPeriod)
        func timing(_ timeline: GPUTimeline?) -> SIMD4<Float> {
            guard let timeline else { return .zero }
            var start = timeline.startTime - epoch * GPUMotionClock.wrapPeriod
            if timeline.repeats && timeline.duration > 0 && start < 0 {
                start.formTruncatingRemainder(dividingBy: Double(timeline.duration))
            }
            return SIMD4(Float(start), timeline.duration, Float(timeline.curve.rawValue), timeline.repeats ? 1 : 0)
        }
        var crt = SIMD4<Float>.zero
        if let transition {
            crt = SIMD4(Float(transition.kind.rawValue + 1), transition.intensity,
                        Float(transition.seed % 65521) / 256, 0)
        }
        return PresentationUniforms(state: SIMD4(Float(epoch), scroll?.from ?? offset,
                                                 scroll?.to ?? offset, clockDriven ? 1 : 0),
                                    scrollTime: timing(scroll?.timeline),
                                    crtTime: timing(transition?.timeline), crt: crt)
    }
}

struct PresentationUniforms {
    var state, scrollTime, crtTime, crt: SIMD4<Float>
}

/// What a layout pass and the main actor send past `RenderInput`, in one stream, so a hold never waits behind a scene.
enum EarlyScene: Sendable {
    case show(ReadyScene)
    /// The scene with this serial does not come early any more.
    case hold(UInt64)
}

/// A scene and everything that only depends on it.
final class ReadyScene: Sendable {
    let scene: RenderScene
    let serial: UInt64
    /// The last `RenderInput` that main sent before the pass. An early scene never overtakes it.
    let revision: UInt64
    /// All streams of a scene that comes from the layout. The main actor registers them later.
    let streams: [GPURingStream]
    let numericStreams: [GPUNumericStream]
    let animationEnd: Double
    let inkViewports: [String: Bool]
    let animatedPrimitiveCount: Int
    let tracksGlass: Bool

    init(_ scene: RenderScene, serial: UInt64, revision: UInt64 = 0, streams: [GPURingStream] = [],
         numericStreams: [GPUNumericStream] = []) {
        self.scene = scene
        self.serial = serial
        self.revision = revision
        self.streams = streams
        self.numericStreams = numericStreams
        var tracksGlass = false
        animatedPrimitiveCount = scene.animatedPrimitiveCount
        animationEnd = scene.primitives.reduce(0.0) { end, item -> Double in
            if item.requiresBackdrop { tracksGlass = true }
            if item.motion.isAnimated { return .infinity }
            guard let fx = item.effect, fx.needsAnimationFrames else { return end }
            return fx.duration > 0 ? max(end, fx.startTime + Double(fx.duration)) : .infinity
        }
        self.tracksGlass = tracksGlass
        // Inspect weights only once per scene, never on the display-link path.
        var inkViewports: [String: Bool] = [:]
        for instance in scene.meshes3D where !instance.debugDepth {
            let mesh = instance.mesh
            guard let ink = mesh.reliefInk, ink.isEnabled, ink.animated, mesh.triangleCount > 0 else { continue }
            if let glow = ink.anchoredParameters, glow.x == 0 || glow.y == 0 { continue }
            guard inkViewports[instance.viewportID] == nil,
                  let viewport = scene.viewports3D.first(where: { $0.id == instance.viewportID }),
                  mesh.indices.contains(where: { index in
                      Int(index) < mesh.vertices.count && mesh.vertices[Int(index)].emissive > 0
                  }) else { continue }
            inkViewports[instance.viewportID] = viewport.debugDepthBuffer
        }
        self.inkViewports = inkViewports
    }
}

/// One sent `RenderInput`. A stream of the plain value (1.5 KB) keeps several copies of it in the memory of its task.
final class SentInput: Sendable {
    let value: RenderInput
    init(_ value: RenderInput) { self.value = value }
}

/// Everything that a frame of one view depends on. The main actor owns it and sends the whole value after each change,
/// so the newest value replaces the older ones and `RenderCore` never sees a part of a change.
struct RenderInput: Sendable {
    /// Increases with each value that is sent. `RenderCore` ignores a value that is not newer than its own.
    var revision: UInt64 = 0
    /// Increases with each change that a frame must show.
    var drawRevision: UInt64 = 0
    var scene: RenderScene?
    var textures = TextureTable()
    /// Increases with each scene.
    var serial: UInt64 = 0
    var presentation = RenderPresentation()
    var screenEffect = CRTScreenEffect.off
    /// Increases when an effect ends. Then its textures go, also when `RenderCore` never saw the effect.
    var effectEnds: UInt64 = 0
    var envelope = CRTEnvelope.identity
    var animationEnd: Double = 0
    /// Viewports with animated ink, with their declared debug-depth defaults.
    var inkViewports: [String: Bool] = [:]
    var animatedPrimitiveCount = 0
    var streams = [UInt32: GPURingStream]()
    var numericStreams = [UInt32: GPUNumericStream]()
    /// Increases when a stream comes or goes.
    var streamRevision: UInt64 = 0
    var preview: PreviewClient?
    var surfacePreview: PreviewSurfaceClient?
    var surface: RenderSurface?
    /// The size of the layer while the view draws. `RenderCore` makes the layer small when the view rests.
    var drawableSize = CGSize.zero
    var visible = false
    /// Limit for continuous animation.
    var fps = 0

    /// The main actor and `RenderCore` both do this, so a scene that comes early looks the same after main submits it.
    mutating func show(_ next: ReadyScene, serial: UInt64) {
        let scene = next.scene
        animationEnd = next.animationEnd
        inkViewports = next.inkViewports
        animatedPrimitiveCount = next.animatedPrimitiveCount
        presentation.offset = min(presentation.offset, scene.scrollOverflow)
        presentation.scroll = presentation.scroll?.clamped(to: scene.scrollOverflow)
        for region in scene.effectiveScrollRegions {
            if let offset = presentation.offsets[region.id] { presentation.offsets[region.id] = region.clamp(offset) }
        }
        for region in scene.transformRegions {
            guard var o = presentation.transforms[region.id] else { continue }
            if o.declared == nil {
                o.declared = region.declared
                presentation.transforms[region.id] = o
            } else if o.declared != region.declared {
                presentation.transforms[region.id] = nil
            }
        }
        if let id = presentation.focus?.focusID {
            presentation.focus = scene.accessibilityNodes.first { $0.focusID == id && $0.isEnabled }
        }
        if scene.has3D || !presentation.spatial.isEmpty {
            presentation.spatial.reconcile(with: scene, at: GPUMotionClock.now())
        }
        for stream in next.streams where streams[stream.id] == nil {
            streams[stream.id] = stream
            streamRevision &+= 1
        }
        for stream in next.numericStreams where numericStreams[stream.id] == nil {
            numericStreams[stream.id] = stream
            streamRevision &+= 1
        }
        self.scene = scene
        self.serial = serial
    }

    var animatesInk: Bool {
        !screenEffect.reduceMotion && inkViewports.contains { id, debug in
            !(presentation.spatial.debugDepth[id] ?? debug)
        }
    }

    func isAnimating(at time: Double) -> Bool {
        animationEnd > time || (presentation.transition?.timeline.end ?? 0) > time
            || (!screenEffect.reduceMotion && scene?.particleMorphs.contains { $0.isAnimating(at: time) } == true)
            || (!screenEffect.reduceMotion && scene?.particleAttraction?.isAnimating(at: time) == true)
            || (presentation.scroll?.timeline.end ?? 0) > time
            || (screenEffect.enabled && screenEffect.clockDriven && screenEffect.glitchIntensity > 0)
            || (screenEffect.enabled && screenEffect.hasLivingRim)
            || animatesInk
            || presentation.spatial.isAnimating(at: time)
    }
}
