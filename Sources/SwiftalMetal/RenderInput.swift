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
    /// Increases with each submitted scene.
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
    var visible = false
    /// Limit for continuous animation.
    var fps = 0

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
