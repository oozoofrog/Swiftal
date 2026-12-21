import CoreGraphics
import Foundation
import Metal
import QuartzCore
import SwiftalCore
import os
import simd

public enum MetalRenderError: Error {
    case noScene, noDevice, allocation, invalidDimensions, invalidIterations, commandFailed
}

public struct RenderMetrics: Equatable, Sendable, Codable {
    public fileprivate(set) var cpuEncodeMS: Double = 0
    public fileprivate(set) var drawableWaitMS: Double = 0
    public fileprivate(set) var gpuMS: Double = 0
    public fileprivate(set) var primitiveCount = 0
    public fileprivate(set) var glyphCount = 0
    public fileprivate(set) var animatedPrimitiveCount = 0
    public fileprivate(set) var drawCallCount = 0
    public fileprivate(set) var frameCounter: UInt64 = 0
    public fileprivate(set) var layoutDrivenFrames: UInt64 = 0
    public fileprivate(set) var gpuOnlyFrames: UInt64 = 0
    public fileprivate(set) var slotRebuilds: UInt64 = 0
    public fileprivate(set) var drawableMisses: UInt64 = 0
    public fileprivate(set) var skippedTicks: UInt64 = 0
    public fileprivate(set) var textBatchReuses: UInt64 = 0
    public fileprivate(set) var shapedLineHits: UInt64 = 0
    public fileprivate(set) var shapedLineMisses: UInt64 = 0
    public fileprivate(set) var glyphRasterMisses: UInt64 = 0

    /// Fraction of completed frames rendered purely on GPU without a new scene serial.
    public var gpuOnlyRatio: Double? {
        let total = layoutDrivenFrames + gpuOnlyFrames
        return total > 0 ? Double(gpuOnlyFrames) / Double(total) : nil
    }

    /// Fraction of text batch/line lookups served from cache instead of CoreText shaping.
    public var textCacheHitRate: Double? {
        let hits = textBatchReuses + shapedLineHits
        let total = hits + shapedLineMisses
        return total > 0 ? Double(hits) / Double(total) : nil
    }
}

public struct OffscreenBenchmark: Sendable {
    public let averageCPUEncodeMS, medianCPUEncodeMS, p95CPUEncodeMS, p99CPUEncodeMS: Double
    public let averageGPUMS, p95GPUMS: Double
    public let drawCallCount: Int
    public let iterations: Int
    /// Elapsed wall time divided by frame count, including pipeline fill and drain.
    public let averageFrameMS: Double

    fileprivate init(_ frames: [RenderMetrics], elapsed: Double) {
        averageFrameMS = elapsed * 1000 / Double(frames.count)
        iterations = frames.count
        let cpu = frames.map(\.cpuEncodeMS).sorted()
        let gpu = frames.map(\.gpuMS).sorted()
        let index = Int(ceil(Double(frames.count) * 0.95)) - 1
        averageCPUEncodeMS = cpu.reduce(0, +) / Double(frames.count)
        averageGPUMS = gpu.reduce(0, +) / Double(frames.count)
        medianCPUEncodeMS = (cpu[(iterations - 1) / 2] + cpu[iterations / 2]) / 2
        p95CPUEncodeMS = cpu[index]
        p99CPUEncodeMS = cpu[Int(ceil(Double(iterations) * 0.99)) - 1]
        p95GPUMS = gpu[index]
        drawCallCount = frames.map(\.drawCallCount).max() ?? 0
    }
}

/// Mutable Metal resources are confined to renderQueue. Cross-thread inputs, free
/// slot indices and completion statistics are protected by separate short locks.
public final class MetalBackgroundRenderer: SwiftalSceneConsumer, @unchecked Sendable {
    public let device: MTLDevice
    public let context: SwiftalMetalContext
    private let shaders: SwiftalShaders
    private let renderQueue = DispatchQueue(label: "swiftal.metal.render", qos: .userInteractive,
                                             autoreleaseFrequency: .workItem)
    private let flights = DispatchSemaphore(value: 3)
    private let free = OSAllocatedUnfairLock(initialState: [0, 1, 2])
    private var frames = (0..<3).map { _ in FrameBuffers() }
    private let telemetry = OSAllocatedUnfairLock(initialState: RenderMetrics())
    private struct Timing {
        var sample = FrameTimingSnapshot()
        var lastPresentation = 0.0
        var lastPresentedClock = 0.0
    }
    private let timing = OSAllocatedUnfairLock(initialState: Timing())
    /// Time actually sampled by the last displayed drawable. A queued frame
    /// can reach the display well after the time it represents.
    public var lastPresentedClock: Double { timing.withLock { $0.lastPresentedClock } }
    struct TransformOverride: Sendable, Equatable {
        var value: GroupTransform
        /// Declared transform the override was set against; a relayout that changes it drops the override.
        var declared: GroupTransform?
    }

    private struct Presentation: Sendable {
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

    private struct PresentationUniforms {
        var state, scrollTime, crtTime, crt: SIMD4<Float>
    }

    private struct Input {
        var presentation = Presentation()
        var animationEnd: Double = 0
        // Map animated material viewports to their declared debug-depth defaults.
        var inkViewports: [String: Bool] = [:]

        var animatesInk: Bool {
            !screenEffect.reduceMotion && inkViewports.contains { id, debug in
                !(presentation.spatial.debugDepth[id] ?? debug)
            }
        }

        var generation: UInt64 = 0
        var subscriptions = [UInt32: UUID]()
        var numericSubscriptions = [UInt32: UUID]()
        var scene: RenderScene?
        var screenEffect = CRTScreenEffect.off
        var envelope = CRTEnvelope.identity
        var serial: UInt64 = 0
        var animatedPrimitiveCount = 0
        var tracksGlass = false
        var streams = [UInt32: GPURingStream]()
        var numericStreams = [UInt32: GPUNumericStream]()
        var wake: (@Sendable () -> Void)?
        var scheduled = false
        var textureToken: UUID?
        var preview: PreviewFrameTap?
        var surfacePreview: PreviewSurfaceTap?
        /// Bumped per camera / layer id so a newer request cancels an older flight's completion.
        var spatialGenerations = [String: UInt64]()
    }
    private let input = OSAllocatedUnfairLock(initialState: Input())
    // Confined to renderQueue.
    private var lastEncodedSerial: UInt64?

    public var metrics: RenderMetrics { telemetry.withLock { $0 } }
    public var isAnimating: Bool {
        let time = GPUMotionClock.now()
        return input.withLock { state in
            state.animationEnd > time || (state.presentation.transition?.timeline.end ?? 0) > time
                || (!state.screenEffect.reduceMotion && state.scene?.particleMorphs.contains { $0.isAnimating(at: time) } == true)
                || (!state.screenEffect.reduceMotion && state.scene?.particleAttraction?.isAnimating(at: time) == true)
                || (state.presentation.scroll?.timeline.end ?? 0) > time
                || (state.screenEffect.enabled && state.screenEffect.clockDriven && state.screenEffect.glitchIntensity > 0)
                || (state.screenEffect.enabled && state.screenEffect.hasLivingRim)
                || state.animatesInk
                || state.presentation.spatial.isAnimating(at: time)
        }
    }

    // MARK: 3D runtime controls (zero layout passes, scene serial unchanged)

    /// Current camera of `Viewport3D(id:)` (runtime override, running flight, or the declared camera).
    public func camera(forViewport id: String) -> Camera3D? {
        let time = GPUMotionClock.now()
        return input.withLock { state in
            if let vp = state.scene?.viewports3D.first(where: { $0.id == id }) {
                return state.presentation.spatial.camera(id: id, declared: vp.camera, at: time)
            }
            return state.presentation.spatial.cameras[id]?.value
        }
    }

    /// Current placement of `Surface3D(id:)` / `Scene3D(id:)`.
    public func spatialTransform(forLayer id: String) -> Transform3D? {
        let time = GPUMotionClock.now()
        return input.withLock { state in
            guard let declared = state.scene.flatMap({ $0.declaredTransform3D(id: id) }) else {
                return state.presentation.spatial.transforms[id]?.value
            }
            return state.presentation.spatial.transform(id: id, declared: declared, at: time)
        }
    }

    public func setCamera3D(_ camera: Camera3D, forViewport id: String) {
        input.withLock { state in
            let declared = state.scene?.viewports3D.first { $0.id == id }?.camera
            state.presentation.spatial.setCamera(camera, id: id, declared: declared)
            state.spatialGenerations["camera:" + id, default: 0] &+= 1
            return state.wake
        }?()
    }

    public func playCameraTransition(_ transition: CameraTransition,
                                     completion: (@MainActor @Sendable () -> Void)? = nil) {
        let key = "camera:" + transition.viewportID
        let (generation, wake) = input.withLock { state in
            let declared = state.scene?.viewports3D.first { $0.id == transition.viewportID }?.camera
            state.presentation.spatial.play(transition, declared: declared)
            state.spatialGenerations[key, default: 0] &+= 1
            return (state.spatialGenerations[key] ?? 0, state.wake)
        }
        wake?()
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self] in
            self?.input.withLock { $0.spatialGenerations[key] == generation } == true
        }
    }

    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {
        input.withLock { state in
            let declared = state.scene?.declaredTransform3D(id: id)
            state.presentation.spatial.setTransform(transform, id: id, declared: declared)
            state.spatialGenerations["layer:" + id, default: 0] &+= 1
            return state.wake
        }?()
    }

    public func playSpatialTransition(_ transition: SpatialTransition,
                                      completion: (@MainActor @Sendable () -> Void)? = nil) {
        let key = "layer:" + transition.id
        let (generation, wake) = input.withLock { state in
            let declared = state.scene?.declaredTransform3D(id: transition.id)
            state.presentation.spatial.play(transition, declared: declared)
            state.spatialGenerations[key, default: 0] &+= 1
            return (state.spatialGenerations[key] ?? 0, state.wake)
        }
        wake?()
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self] in
            self?.input.withLock { $0.spatialGenerations[key] == generation } == true
        }
    }

    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {
        input.withLock { state in
            state.presentation.spatial.debugDepth[id] = enabled
            return state.wake
        }?()
    }

    /// Scene serial of every flight slot (nil = not prepared). Camera and layer updates never change them.
    func frameSerials() -> [UInt64?] {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<[UInt64?]>(initialState: [])
        renderQueue.async { [self] in
            let serials = frames.map(\.serial)
            result.withLock { $0 = serials }
            done.signal()
        }
        done.wait()
        return result.withLock { $0 }
    }

    /// Serial of the latest `submit(scene:)`.
    var submittedSerial: UInt64 { input.withLock { $0.serial } }

    package var submittedScene: RenderScene? { input.withLock { $0.scene } }

    public var scrollOffsetY: Float {
        input.withLock { $0.presentation.scroll?.offset(at: GPUMotionClock.now()) ?? $0.presentation.offset }
    }

    public func setScrollOffsetY(_ offset: Float) {
        input.withLock { state in
            state.presentation.scroll = nil
            state.presentation.offset = min(state.scene?.scrollOverflow ?? 0, max(0, offset))
            return state.wake
        }?()
    }

    public func scrollBy(deltaY: Float) { setScrollOffsetY(scrollOffsetY + deltaY) }

    public func playScrollTransition(_ transition: ScrollTransition) {
        input.withLock { state in
            let limit = state.scene?.scrollOverflow ?? 0
            state.presentation.scroll = transition.clamped(to: limit)
            return state.wake
        }?()
    }

    /// Offset of the scroll region `id` (the primary region includes a running `playScrollTransition`).
    public func scrollOffset(forRegion id: String) -> Point2D {
        let time = GPUMotionClock.now()
        return input.withLock { state in
            guard let region = state.scene?.effectiveScrollRegions.first(where: { $0.id == id }) else {
                return state.presentation.offsets[id] ?? .zero
            }
            return state.presentation.offset(of: region, primary: state.scene?.primaryScrollRegion?.id, at: time)
        }
    }

    /// Scrolls region `id` without a layout pass. Offsets are clamped to the region's content.
    public func setScrollOffset(_ offset: Point2D, forRegion id: String) {
        input.withLock { state in
            let region = state.scene?.effectiveScrollRegions.first { $0.id == id }
            let value = region?.clamp(offset) ?? Point2D(x: max(0, offset.x), y: max(0, offset.y))
            state.presentation.offsets[id] = value
            if let region, region.id == state.scene?.primaryScrollRegion?.id {
                state.presentation.scroll = nil
                state.presentation.offset = value.y
            }
            return state.wake
        }?()
    }

    /// Current pan / zoom of transform group `id` (runtime override or the declared value).
    public func transform(forGroup id: String) -> GroupTransform {
        input.withLock { state in
            if let region = state.scene?.transformRegions.first(where: { $0.id == id }) {
                return state.presentation.transform(of: region)
            }
            return state.presentation.transforms[id]?.value ?? .identity
        }
    }

    /// Pans / zooms transform group `id` on the GPU with zero layout passes.
    public func setTransform(_ transform: GroupTransform, forGroup id: String) {
        input.withLock { state in
            let declared = state.scene?.transformRegions.first { $0.id == id }?.declared
            state.presentation.transforms[id] = TransformOverride(value: transform, declared: declared)
            return state.wake
        }?()
    }

    /// Resolved coordinate spaces of the submitted scene at the current time.
    public func currentSpaces() -> [SpaceTransform] {
        let time = GPUMotionClock.now()
        return input.withLock { state in
            state.scene.map { state.presentation.spaces(for: $0, at: time) } ?? [.identity]
        }
    }

    /// Topmost hit region under `point` (view coordinates) with every scroll / transform space applied.
    public func hitRegion(at point: Point2D) -> HitRegion? {
        let time = GPUMotionClock.now()
        let (scene, spaces): (RenderScene?, [SpaceTransform]) = input.withLock { state in
            (state.scene, state.scene.map { state.presentation.spaces(for: $0, at: time) } ?? [.identity])
        }
        return scene?.hitRegion(at: point, spaces: spaces)
    }

    public func setFocus(id: String?) {
        input.withLock { state in
            state.presentation.focus = id.flatMap { key in
                state.scene?.accessibilityNodes.first { $0.focusID == key && $0.isEnabled }
            }
            return state.wake
        }?()
    }

    public func playCRTTransition(_ transition: CRTTransition,
                                  completion: (@MainActor @Sendable () -> Void)? = nil) {
        let (generation, wake) = input.withLock { state in
            state.generation &+= 1
            state.presentation.transition = transition
            return (state.generation, state.wake)
        }
        wake?()
        guard let completion, transition.timeline.end.isFinite else { return }
        // Works even when the window is occluded. Validate on the delivery queue,
        // so a reopen cancels an already queued close.
        let delay = max(0, transition.timeline.end - GPUMotionClock.now())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard self?.input.withLock({ $0.generation == generation }) == true else { return }
            completion()
        }
    }

    public func stopCRTTransition() {
        input.withLock { state in
            state.generation &+= 1
            state.presentation.transition = nil
            return state.wake
        }?()
    }

    public convenience init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        if let device, device.registryID != MTLCreateSystemDefaultDevice()?.registryID {
            try self.init(context: SwiftalMetalContext(device: device))
        } else {
            try self.init(context: SwiftalMetalContext.shared())
        }
    }

    /// Apple GPUs keep a memoryless depth attachment in tile memory (0 bytes of RAM).
    private let supportsMemorylessDepth: Bool

    public init(context: SwiftalMetalContext) throws {
        self.context = context
        device = context.device
        supportsMemorylessDepth = context.device.supportsFamily(.apple4)
        shaders = context.shaders
        context.update(ObjectIdentifier(self), resources: MetalResourceSnapshot())
        let token = context.textures.addObserver { [weak self] in
            self?.input.withLock { $0.wake }?()
        }
        input.withLock { $0.textureToken = token }
    }

    /// Texture registry shared by every renderer on `context`.
    public var textures: SwiftalTextureRegistry { context.textures }

    deinit {
        let textureToken = input.withLock { state in
            for (id, token) in state.subscriptions { state.streams[id]?.removeObserver(token) }
            for (id, token) in state.numericSubscriptions { state.numericStreams[id]?.removeObserver(token) }
            return state.textureToken
        }
        if let textureToken { context.textures.removeObserver(textureToken) }
        context.clearScale(ObjectIdentifier(self))
        context.update(ObjectIdentifier(self), resources: nil)
    }

    public func resourceSnapshot() -> MetalResourceSnapshot { context.resources(for: ObjectIdentifier(self)) }
    public func frameTimingSnapshot() -> FrameTimingSnapshot { timing.withLock { $0.sample } }

    func recordMainThreadTick() {
        timing.withLock { $0.sample.mainActorCallbacks += 1 }
    }

    /// Delivers pixels from this renderer's live drawable path only, including
    /// post-processing. The callback runs on a private serial queue at up to
    /// 15 fps. Passing nil or releasing the surface ends delivery.
    public func setPreviewFrameHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        let tap = handler.map { handler in
            PreviewFrameTap(handler: handler) { [weak self] in self?.input.withLock { $0.wake }?() }
        }
        let old = input.withLock { state in
            let previous = state.preview
            state.preview = tap
            return previous
        }
        old?.cancel()
        if old != nil { renderQueue.async { [weak self] in self?.publishResources() } }
        if tap != nil { input.withLock { $0.wake }?() }
    }

    /// Delivers zero-copy IOSurface-backed `CVPixelBuffer` frames from this renderer's live
    /// drawable path for hardware video encoders (e.g. VideoToolbox). No CPU pixel copy occurs.
    package func setPreviewPixelBufferHandler(maxFPS: Double = 60, inFlightLimit: Int = 2, _ handler: (@Sendable (SendablePixelBuffer) -> Void)?) {
        let tap = handler.map { handler in
            PreviewSurfaceTap(maxFPS: maxFPS, inFlightLimit: inFlightLimit, handler: handler) { [weak self] in self?.input.withLock { $0.wake }?() }
        }
        let old = input.withLock { state in
            let previous = state.surfacePreview
            state.surfacePreview = tap
            return previous
        }
        old?.cancel()
        if tap != nil { input.withLock { $0.wake }?() }
    }

    private func publishResources() {
        var resources = MetalResourceSnapshot()
        var counted = Set<ObjectIdentifier>()
        for frame in frames { frame.addResources(to: &resources, counted: &counted) }
        resources.intermediateTextureBytes += input.withLock { $0.preview }?.bytes ?? 0
        context.update(ObjectIdentifier(self), resources: resources)
    }

    /// Call after hiding a surface. A later submission can rebuild from the retained scene.
    public func releaseResources(_ policy: ResourceReleasePolicy = .transient) async {
        setPreviewFrameHandler(nil)
        setPreviewPixelBufferHandler(nil)
        await withCheckedContinuation { continuation in
            renderQueue.async { [self] in
                for _ in frames { flights.wait() }
                frames = frames.map { _ in FrameBuffers() }
                for _ in frames { flights.signal() }
                context.clearScale(ObjectIdentifier(self))
                if policy == .allRecreatable { context.purgeUnusedResources() }
                publishResources()
                continuation.resume()
            }
        }
    }

    func onDemand(_ wake: @escaping @Sendable () -> Void) {
        input.withLock { $0.wake = wake }
    }

    /// View points, top-left origin. A nil location clears the highlight without rebuilding the scene.
    public func setGlassPointer(_ point: Point2D?, pressed: Bool = false) {
        let value = Self.pointerValue(point, pressed)
        input.withLock { state -> (@Sendable () -> Void)? in
            guard state.presentation.glassPointer != value else { return nil }
            state.presentation.glassPointer = value
            return state.tracksGlass || state.scene?.particleAttraction != nil ? state.wake : nil
        }?()
    }

    private static func pointerValue(_ point: Point2D?, _ pressed: Bool) -> SIMD4<Float> {
        guard let point, point.x.isFinite, point.y.isFinite else { return .zero }
        return SIMD4(point.x, point.y, pressed ? 1 : 0, 1)
    }

    public func submit(scene: RenderScene) {
        var tracksGlass = false
        let animated = scene.animatedPrimitiveCount
        let end = scene.primitives.reduce(0.0) { end, item -> Double in
            if item.requiresBackdrop { tracksGlass = true }
            if item.motion.isAnimated { return .infinity }
            guard let fx = item.effect, fx.needsAnimationFrames else { return end }
            return fx.duration > 0 ? max(end, fx.startTime + Double(fx.duration)) : .infinity
        }
        // Inspect weights only on submission, never on the display-link path.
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
        SwiftalSignpost.event("SceneSubmit")
        input.withLock { [tracksGlass, inkViewports] state in
            state.animationEnd = end
            state.inkViewports = inkViewports
            state.presentation.offset = min(state.presentation.offset, scene.scrollOverflow)
            state.presentation.scroll = state.presentation.scroll?.clamped(to: scene.scrollOverflow)
            for region in scene.effectiveScrollRegions {
                if let offset = state.presentation.offsets[region.id] {
                    state.presentation.offsets[region.id] = region.clamp(offset)
                }
            }
            for region in scene.transformRegions {
                guard var o = state.presentation.transforms[region.id] else { continue }
                if o.declared == nil {
                    o.declared = region.declared
                    state.presentation.transforms[region.id] = o
                } else if o.declared != region.declared {
                    state.presentation.transforms[region.id] = nil
                }
            }
            if let id = state.presentation.focus?.focusID {
                state.presentation.focus = scene.accessibilityNodes.first { $0.focusID == id && $0.isEnabled }
            }
            if scene.has3D || !state.presentation.spatial.isEmpty {
                state.presentation.spatial.reconcile(with: scene, at: GPUMotionClock.now())
            }
            state.tracksGlass = tracksGlass
            state.scene = scene
            state.serial &+= 1
            state.animatedPrimitiveCount = animated
            return state.wake
        }?()
    }

    /// Wake the display link without changing the scene serial or invalidating layout.
    public func setCRTEnvelope(_ envelope: CRTEnvelope) {
        input.withLock { state in
            state.generation &+= 1
            state.presentation.transition = nil
            state.envelope = envelope
            return state.wake
        }?()
    }

    /// Map a top-left display point to the scene before hit testing, scrolling or
    /// unprojecting a 3D surface. AppKit and UIKit input already applies this once.
    /// Like crtPostProcess, sample the source raster at the displayed pixel.
    /// Leave points outside the raster unclamped so the transparent rim misses.
    public func scenePoint(fromDisplay point: Point2D) -> Point2D {
        let (size, curvature) = input.withLock { state in
            (state.scene?.viewport, state.screenEffect.enabled ? state.screenEffect.curvature : 0)
        }
        guard curvature != 0, curvature.isFinite, let size, size.width > 0, size.height > 0 else { return point }
        let x = point.x * 2 / size.width - 1
        let y = point.y * 2 / size.height - 1
        let bend = curvature * (x * x + y * y)
        return Point2D(x: point.x + x * bend * size.width * 0.5,
                       y: point.y + y * bend * size.height * 0.5)
    }

    public func setScreenEffect(_ effect: CRTScreenEffect) {
        let wake: (@Sendable () -> Void)? = input.withLock { state in
            guard state.screenEffect != effect else { return nil }
            state.screenEffect = effect
            return state.wake
        }
        if !effect.enabled {
            renderQueue.async { [self] in dropIntermediates() }
        }
        wake?()
    }

    /// Drops the CRT intermediates and every depth attachment and 3D mesh / line buffer (0 bytes).
    /// The next frame re-prepares its slot from the retained scene.
    private func dropIntermediates() {
        guard frames.contains(where: { $0.intermediate != nil || $0.depth != nil || $0.meshVertices.storage != nil
            || $0.meshIndices.storage != nil || $0.meshLines.storage != nil || $0.layers.storage != nil }) else { return }
        // Metal command buffers retain their attachments and buffers through completion.
        for frame in frames {
            frame.dropIntermediate()
            frame.dropSpatial()
        }
        publishResources()
    }

    /// Per-frame: releases CRT intermediates once the post-process is off (3D resources stay).
    private func dropIntermediateTextures() {
        guard frames.contains(where: { $0.intermediate != nil }) else { return }
        for frame in frames { frame.dropIntermediate() }
        publishResources()
    }

    public func registerStream(_ stream: GPURingStream) {
        input.withLock { state in
            if state.subscriptions[stream.id] == nil {
                state.streams[stream.id] = stream
                state.subscriptions[stream.id] = stream.addObserver { [weak self] _, _ in
                    self?.input.withLock { $0.wake }?()
                }
            }
            return state.wake
        }?()
    }

    public func unregisterStream(_ stream: GPURingStream) {
        input.withLock { state in
            if let token = state.subscriptions.removeValue(forKey: stream.id) {
                state.streams.removeValue(forKey: stream.id)?.removeObserver(token)
            }
            return state.wake
        }?()
    }

    public func registerNumericStream(_ stream: GPUNumericStream) {
        input.withLock { state in
            if state.numericSubscriptions[stream.id] == nil {
                state.numericStreams[stream.id] = stream
                state.numericSubscriptions[stream.id] = stream.addObserver { [weak self] _, _ in
                    self?.input.withLock { $0.wake }?()
                }
            }
            return state.wake
        }?()
    }

    public func unregisterNumericStream(_ stream: GPUNumericStream) {
        input.withLock { state in
            if let token = state.numericSubscriptions.removeValue(forKey: stream.id) {
                state.numericStreams.removeValue(forKey: stream.id)?.removeObserver(token)
            }
            return state.wake
        }?()
    }

    // Restrict background access to CAMetalLayer's thread-safe drawable acquisition.
    private struct Surface: @unchecked Sendable {
        private let layer: CAMetalLayer
        init(_ layer: CAMetalLayer) { self.layer = layer }
        func acquire() -> CAMetalDrawable? { layer.nextDrawable() }
    }

    /// False means the display link should retry on the next refresh.
    @discardableResult
    public func render(to layer: CAMetalLayer, at timestamp: CFTimeInterval = GPUMotionClock.now()) -> Bool {
        guard input.withLock({ state in
            if state.scheduled { return false }
            state.scheduled = true
            return true
        }) else {
            telemetry.withLock { $0.skippedTicks &+= 1 }
            return false
        }
        let requested = CACurrentMediaTime()
        let surface = Surface(layer)
        renderQueue.async { [self] in
            let delay = (CACurrentMediaTime() - requested) * 1e6
            defer { input.withLock { $0.scheduled = false } }
            let snapshot = input.withLock { $0 }
            guard let scene = snapshot.scene, scene.viewport.width > 0, scene.viewport.height > 0,
                  scene.scale > 0 else { return }
            guard flights.wait(timeout: .now()) == .success else {
                telemetry.withLock { $0.skippedTicks &+= 1 }
                snapshot.wake?()
                return
            }
            let drawSignpost = SwiftalSignpost.begin("NextDrawable")
            let drawStart = CACurrentMediaTime()
            let drawable = surface.acquire()
            let drawableWaitMS = (CACurrentMediaTime() - drawStart) * 1000
            SwiftalSignpost.end("NextDrawable", drawSignpost)
            guard let drawable else {
                flights.signal()
                telemetry.withLock { $0.drawableMisses &+= 1 }
                snapshot.wake?()
                return
            }
            do {
                _ = try encode(scene, streams: snapshot.streams, numericStreams: snapshot.numericStreams,
                               target: drawable.texture,
                               drawable: drawable, serial: snapshot.serial, crtEnvelope: snapshot.envelope,
                               presentation: snapshot.presentation,
                               screenEffect: snapshot.screenEffect, animationClock: timestamp,
                               drawableWaitMS: drawableWaitMS, slotPreacquired: true,
                               animatedCount: snapshot.animatedPrimitiveCount, schedulingDelay: delay,
                               preview: snapshot.preview, surfacePreview: snapshot.surfacePreview)
            } catch {
                Logger(subsystem: "Swiftal", category: "Metal").error("Encoding failed: \(String(describing: error))")
            }
        }
        return true
    }

    private struct Pending {
        let command: MTLCommandBuffer
        let cpu: RenderMetrics

        func finish() throws -> RenderMetrics {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw command.error ?? MetalRenderError.commandFailed }
            var result = cpu
            result.gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1000
            return result
        }
    }

    // Matches CRTControls in SwiftalShaders (stride 64 bytes, inline setFragmentBytes, no MTLBuffer).
    struct CRTControls {
        var base: SIMD8<Float>
        /// Normalized UV `[minX, minY, maxX, maxY]`; inactive unless `z > x`.
        var tear: SIMD4<Float>
        /// strain, fury, blackwall, trail. A negative trail encodes Reduce Motion.
        var extra: SIMD4<Float>

        init(_ fx: CRTScreenEffect) {
            guard fx.enabled else {
                base = .zero
                tear = .zero
                extra = .zero
                return
            }
            func unit(_ v: Float) -> Float { v.isFinite ? min(1, max(0, v)) : 0 }
            base = SIMD8(fx.curvature, fx.scanlineIntensity, fx.grilleIntensity, fx.chromaticAberration,
                         fx.vignette, fx.bloom, fx.glitchIntensity, fx.time)
            let r = fx.tearRect
            tear = r.z > r.x && r.w > r.y ? r : .zero
            extra = SIMD4(unit(fx.strain), unit(fx.furyVignette), unit(fx.blackwall),
                          fx.reduceMotion ? -1 : unit(fx.sandevistan))
        }
    }

    // Matches Uniforms in SwiftalShaders (stride 64 bytes).
    struct Uniforms {
        var viewport: SIMD2<Float>
        var pixel, flash: Float
        var scale: SIMD2<Float>
        var brightness, alpha: Float
        var beam = SIMD4<Float>.zero
        var raster = SIMD2<Float>.zero
        var clock: Float = 0
        /// Depth of flat (non-3D) content: 0 without a depth pass, 1 (far plane) with one.
        var flatDepth: Float = 0
    }

    // Shares the scene and the last render pass with glass / CRT. One point
    // per source cell. Only the optional launch geometry needs a vertex buffer.
    private struct ParticleControls {
        static let duration = ParticleAttraction.absorptionDuration
        var field = SIMD4<Float>.zero      // focus.xy, protected radius, strength
        var grid = SIMD4<Float>.zero       // step in points, columns, phase, curvature

        var keep = SIMD4<Float>.zero
        var limits = SIMD4<Float>.zero
        var pointer = SIMD4<Float>.zero
        var focus = SIMD4<Float>.zero
        var segment = SIMD4<Float>.zero
        var disk = SIMD4<Float>.zero    // projected major axis, inclination, angular sweep
        var orbit = SIMD4<Float>.zero   // zoom (-1 for burst), turns, seconds from release, orbit radius
        var lens = SIMD4<Float>.zero    // orbit lens, or emitter count, model scale, reserved, grid count

        var style = SIMD4<Float>.zero  // size, opacity, stretch, brightness
        var tint = SIMD4<Float>.zero
        var path = SIMD4<Float>.zero   // drift.xy, wave amplitude, scatter
        var options = SIMD4<Float>.zero // wave cycles, spin, shape, seed
        var region = SIMD4<Float>.zero
        var ambient = SIMD4<Float>.zero
        var emission = SIMD4<Float>.zero
        var prism = SIMD4<Float>.zero         // half side, camera distance, lift threshold, intensity
        var rotor = SIMD4<Float>.zero         // normalized axis, quantized cycles per second
        var orientation = SIMD4<Float>.zero   // unit quaternion, xyzw
        var formation = SIMD4<Float>.zero     // core radius, compression, launch, final landing
        var fold = SIMD4<Float>.zero          // extent, phase, compression, sender focus / receiver drawing
        var contacts = SIMD4<Float>.zero      // local offsets from the emitter
        var afterglow = SIMD4<Float>.zero     // center in points, half length, seconds
        var convergence = SIMD4<Float>.zero   // center in points, gather radius, half length
        var event = SIMD4<Float>.zero         // seconds, handedness, first vertex, square width
        var rayGrid = SIMD4<UInt32>.zero      // columns, rows, tile pixels, seed
        var rayTime = SIMD4<Float>.zero       // first hit, last hit, longest flight, total duration
        var rayStyle = SIMD4<Float>.zero      // spread, intensity, tail, reserved
        var rayFront = SIMD4<Float>.zero
        var rayEdges = SIMD4<UInt32>.zero
        var approach = SIMD2<Float>.zero  // remaining offsets on the two tracks
        var approachCount: UInt32 = 0
        var contactWake: UInt32 = 0
        var crossing = SIMD4<Float>.zero // entry range, back and front in view points

        init() {}

        init(_ scene: RenderScene, _ spaces: [SpaceTransform], _ effect: CRTScreenEffect,
             presentation: Presentation, frame: ParticleAttraction.Frame?, active: Bool) {
            guard active, !effect.reduceMotion, let flow = scene.particleAttraction, let frame,
                  flow.strength.isFinite, flow.strength > 0, flow.protectedRadius.isFinite,
                  Int(flow.scrollGroup) < spaces.count, flow.clipRect.contains(flow.center) else { return }
            let space = spaces[Int(flow.scrollGroup)]
            let center = space.toView(flow.center)
            let size = scene.viewport
            let bounds = Rect2D(x: 0, y: 0, width: size.width, height: size.height)
            guard bounds.contains(center), space.clip.contains(space.toFlat(flow.center)),
                  (space.projection?.opacity ?? 1) > 0.001 else { return }
            if let rect = flow.region {
                let area = rect.intersected(with: bounds)
                guard area.width > 0, area.height > 0, area.contains(center) else { return }
                region = SIMD4(area.x, area.y, area.maxX, area.maxY)
            }
            func bounded(_ value: Float, _ range: ClosedRange<Float>, _ fallback: Float = 0) -> Float {
                value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
            }
            let look = flow.style
            style = SIMD4(bounded(look.size, 0.1...8, 1), bounded(look.opacity, 0...1, 1),
                          bounded(look.stretch, 0...4, 1), bounded(look.brightness, 0...4, 1))
            let color = look.tint
            tint = SIMD4(bounded(color.r, 0...1), bounded(color.g, 0...1),
                         bounded(color.b, 0...1), bounded(color.a, 0...1))
            let motion = flow.animation
            path = SIMD4(bounded(motion.drift.x, -4096...4096), bounded(motion.drift.y, -4096...4096),
                         bounded(motion.waveAmplitude, -4096...4096), bounded(motion.scatter, 0...4096))
            options = SIMD4(bounded(motion.waveCycles, -64...64), bounded(motion.spin, -64...64),
                            Float(look.shape.rawValue), Float((look.seed ^ (look.seed >> 16)) & 0xffff))
            let keepRect = flow.protectedRegion
            limits.x = size.height - max(0, flow.protectedBottomInset)
            keep = SIMD4(keepRect.x, keepRect.y, keepRect.maxX, keepRect.maxY)
            field = SIMD4(center.x, center.y, max(1, flow.protectedRadius * space.scale), min(1, flow.strength))
            segment = flow.protectedSegment * space.scale
            if let v = flow.vortex, v.inclination.isFinite, v.roll.isFinite, v.turns.isFinite {
                disk = SIMD4(cos(v.roll), sin(v.roll), v.inclination, max(-8, min(8, v.turns))*2*Float.pi)
            }
            let repeats = flow.playback == .repeating
            if repeats { pointer = presentation.glassPointer }
            if repeats, let node = presentation.focus, Int(node.scrollGroup) < spaces.count {
                let rect = spaces[Int(node.scrollGroup)].visible(node.frame)
                if rect.width > 0 && rect.height > 0 {
                    focus = SIMD4(rect.x - 7, rect.y - 7, rect.maxX + 7, rect.maxY + 7)
                }
            }
            // Round to backing pixels, so no glyph column is lost at the seam.
            let density = bounded(look.density, 0.01...4, 1)
            let pitch = max(2, sqrt(size.width * size.height / 60_000))
            let step = ceil(pitch / sqrt(density) * scene.scale) / scene.scale
            var phase = frame.phase
            switch flow.playback {
            case .orbit:
                func ramp(_ t: Double) -> Float {
                    let x = Float(max(0, min(1, t)))
                    return x * x * (3 - 2 * x)
                }
                let push = ramp(frame.compression)
                phase += (Self.duration - phase) * Double(push)
                let delta = frame.release
                // Keep the projected seats fixed while incoming fragments land.
                let assembling = flow.foregroundMeshID != nil
                let growth: Float = assembling ? 1 : ramp(phase / 20)
                let exit = ramp((delta + 1.4) / 1.6)
                // A resolved glyph is one device pixel. Keep it at native scale
                // until launch and apply the resting magnification to the focus only.
                let zoom: Float = 1 + (assembling ? 0 : 0.38 * growth) + 0.22 * push + 1.35 * exit
                let diameter = flow.focalDiameter > 0 ? flow.focalDiameter * space.scale : field.z
                let magnification: Float = 1 + (assembling ? 1.04 : 0.48) * growth + 0.14 * push + 0.28 * exit
                lens = SIMD4(diameter, magnification, 1 + 0.85 * growth + 0.40 * push + exit, 0)
                if assembling && flow.plasmaFormation && phase < Self.duration {
                    // Phase is on the reference absorption clock even for custom durations.
                    formation = SIMD4(max(2 / scene.scale, min(12, diameter * 0.34)), 16.9, 18.4, 21.65)
                }
                let radius = min(0.39 * min(size.width, size.height), 1.5 * diameter * zoom * magnification)
                orbit = SIMD4(zoom, GPUMotionClock.wrapped(frame.orbitTime) / Float(GPUMotionClock.wrapPeriod), Float(delta), radius)
                if assembling, case .orbit(commit: nil, release: nil) = flow.playback,
                   let cluster = flow.convergence, let moment = cluster.event(at: frame.orbitTime),
                   style.y > 0 {
                    let height = min(size.height, cluster.length * space.scale)
                    let radius = min(64 / scene.scale, cluster.radius * space.scale)
                    let location = SIMD2(center.x, center.y) + moment.offset * space.scale
                    if radius > 0, height > 0, location.x >= 0, location.x < size.width,
                       location.y >= 0, location.y < size.height {
                        let y = min(size.height - height/2, max(height/2, location.y))
                        convergence = SIMD4(location.x, y, radius, height/2)
                        event = SIMD4(moment.age, moment.spin, 0, 2 * ceil(radius * scene.scale) + 2)
                    }
                }
                if assembling, case .orbit(commit: nil, release: nil) = flow.playback,
                   style.y > 0, event.w == 0, let glow = flow.afterglow,
                   let sample = glow.sample(at: frame.orbitTime) {
                    let p = SIMD2(center.x, center.y) + sample.offset * space.scale
                    let span = min(size.height, glow.length * space.scale)
                    if span > 0, p.x >= 0, p.x < size.width, p.y >= 0, p.y < size.height {
                        afterglow = SIMD4(p.x, p.y, span / 2, sample.age)
                    }
                }
            case .burst:
                if frame.finished { field.w = 0; return }
                orbit = SIMD4(-1, 0, Float(frame.burst), 0)
                if let source = flow.burstSource, source.emitterCount > 0, source.scale.isFinite, source.scale > 0 {
                    lens = SIMD4(Float(source.emitterCount), source.scale * space.scale, 0,
                                 ceil(size.width / step) * ceil(size.height / step))
                }
            default: break
            }
            if (orbit.x > 0 && flow.foregroundMeshID != nil) || (orbit.x < 0 && flow.prismTransition != nil),
               let light = flow.orbitLight {
                func rgba(_ c: ColorRGBA) -> SIMD4<Float> {
                    SIMD4(bounded(c.r, 0...1), bounded(c.g, 0...1), bounded(c.b, 0...1), bounded(c.a, 0...1))
                }
                ambient = rgba(light.ambient)
                emission = rgba(light.emission)
                if let glass = light.prism, glass.side.isFinite, glass.side > 0,
                   glass.focalDistance.isFinite, glass.focalDistance > glass.side,
                   glass.rate.isFinite, abs(glass.rate) < 100,
                   simd_length_squared(glass.axis).isNormal,
                   simd_length_squared(glass.orientation).isNormal {
                    let lift = glass.liftAbove ?? 0
                    prism = SIMD4(glass.side * space.scale / 2, glass.focalDistance * space.scale,
                                  lift.isFinite && lift > 0 ? lift * space.scale : 0, emission.w * style.y)
                    rotor = SIMD4(simd_normalize(glass.axis), GPUMotionClock.quantize(rate: glass.rate))
                    orientation = simd_normalize(glass.orientation)
                }
            }
            if let transition = flow.prismTransition, transition.extent.isFinite, transition.extent > 0,
               transition.contacts == transition.contacts.clamped(lowerBound: .init(repeating: -16384), upperBound: .init(repeating: 16384)),
               prism.x.isFinite, prism.x > 0, prism.y.isFinite {
                fold = SIMD4(min(16384, transition.extent * space.scale), Float(phase / Self.duration),
                             orbit.x < 0 ? 1 : bounded(Float(frame.compression), 0...1), 0)
                // The receiver has no hover target. Its fourth component selects the pen.
                if orbit.x < 0, let pen = transition.drawing { fold.w = Float(pen.rawValue) }
                contacts = transition.contacts * space.scale
                if orbit.x > 0, let window = transition.validatedDepthCrossing {
                    let back = window.z * space.scale, front = window.w * space.scale
                    if back.isFinite, front.isFinite, (front-back).isFinite, front > back {
                        crossing = SIMD4(window.x, window.y, back, front)
                    }
                }
                contactWake = crossing.y == 0 && transition.contactWake ? 1 : 0
                if orbit.x > 0, let window = transition.approachWindow,
                   window.x >= 0, window.x < window.y, window.y <= 1,
                   window.z >= 0, window.z < window.w, window.w <= 1 {
                    // Zero velocity and acceleration at each end, including
                    // when an assembly milestone holds the pose indefinitely.
                    let progress = fold.y
                    func remaining(_ lo: Float, _ hi: Float) -> Float {
                        let t = min(1, max(0, (hi - progress) / (hi - lo)))
                        return t*t*t * (10 + t * (6*t - 15))
                    }
                    approach = [remaining(window.x, window.y), remaining(window.z, window.w)]
                    approachCount = .max // replaced with the bound prefix on each draw
                }
                formation = .zero
            }
            limits.w = size.height
            limits.y = repeats ? Float(Self.duration) : 0
            // A single distance scale in every direction, even off center or in a scrolled view.
            let dx = max(center.x, size.width - center.x)
            let dy = max(center.y, limits.x - center.y)
            limits.z = max(1, hypot(dx, dy) - field.z)
            grid = SIMD4(step, ceil(size.width / step), Float(phase),
                         effect.enabled ? effect.curvature : 0)
        }
    }

    private func encode(_ scene: RenderScene, streams: [UInt32: GPURingStream],
                        numericStreams: [UInt32: GPUNumericStream] = [:],
                        target: MTLTexture, drawable: CAMetalDrawable? = nil,
                        serial: UInt64? = nil, crtEnvelope: CRTEnvelope = .identity,
                        presentation: Presentation = Presentation(),
                        screenEffect: CRTScreenEffect = .off, animationClock: Double = 0,
                        drawableWaitMS: Double = 0, slotPreacquired: Bool = false,
                        animatedCount: Int, schedulingDelay: Double = 0,
                        preview: PreviewFrameTap? = nil,
                        surfacePreview: PreviewSurfaceTap? = nil) throws -> Pending {
        if !slotPreacquired { flights.wait() }
        let index = free.withLock { $0.removeLast() }
        let frame = frames[index]
        var committed = false
        defer { if !committed { releaseSlot(index) } }
        let encodeSignpost = SwiftalSignpost.begin("Encode")
        let start = CACurrentMediaTime()
        let isGPUOnly = serial != nil && serial == lastEncodedSerial
        let needsSlot = serial != nil && serial != frame.serial
        let movable = scene.scrollOverflow > 0 || !scene.scrollRegions.isEmpty || !scene.transformRegions.isEmpty
            || scene.has3D
        let peer = needsSlot && movable ? frames.first { $0.serial == serial } : nil
        let (rebuilt, page) = try frame.prepare(scene, serial: serial, context: context,
                                                owner: ObjectIdentifier(self), sharing: peer)
        var presentation = presentation
        if let transition = presentation.transition, transition.kind != .powerOff,
           animationClock >= transition.timeline.end {
            presentation.transition = nil
        }
        let glitch = presentation.transition?.kind == .glitch
        // Impact is a pure envelope flash: no black clear, no emission pass, no post-process.
        let impact = presentation.transition?.kind == .impact
        let power = presentation.transition != nil && !glitch && !impact
        let spaces = scene.hasCoordinateSpaces ? presentation.spaces(for: scene, at: animationClock) : Self.identityTransforms
        // A transition must not expose an already vacated screen.
        let canEmit = !power && !impact
        let particleFrame = scene.particleAttraction?.frame(at: animationClock)
        var particles = ParticleControls(scene, spaces, screenEffect, presentation: presentation,
                                         frame: particleFrame, active: canEmit || scene.particleAttraction?.playback != .repeating)
        if particles.fold.x > 0, particles.fold.y >= 1, particles.fold.z == 0,
           let id = scene.particleAttraction?.prismTransition?.focusLayerID {
            let pose = presentation.spatial.transform(id: id, declared: Transform3D(), at: animationClock)
            particles.fold.w = min(1, max(0, (pose.scale.x - 1) / 0.30))
            particles.pointer = presentation.glassPointer
            if let node = presentation.focus, Int(node.scrollGroup) < spaces.count,
               spaces[Int(node.scrollGroup)].visible(node.frame).contains(.init(x: particles.field.x, y: particles.field.y)) {
                particles.fold.w = 1
            }
        }
        let hasField = particles.field.w > 0
        let inFlight = canEmit && hasField && particleFrame?.finished == false
            && !(particles.fold.x > 0 && particles.orbit.x < 0)
        let attractionPipeline = inFlight ? try shaders.attraction.get() : nil
        let rayField = hasField && particles.orbit.x < 0 && particles.fold.x > 0
            ? scene.particleAttraction?.prismTransition?.rayField?.validated : nil
        let duration = Float(ParticleAttraction.burstDuration)
        let tilePipeline: MTLRenderPipelineState? = try rayField.flatMap { field in
            let clock = particles.orbit.z / duration
            guard clock >= field.firstArrival - field.flightDuration, clock < field.lastArrival,
                  field.intensity > 0 else { return nil }
            return try shaders.tileRays.get()
        }
        let postProcess = screenEffect.enabled || glitch || hasField
        // With a CRT post pass the whole raster is deflected there. Keep the
        // geometry envelope for standalone transitions without a screen effect.
        let tube = power && screenEffect.enabled && !screenEffect.reduceMotion
        if !postProcess && !frame.hasGlass { dropIntermediateTextures() }
        let hadBackdrop = frame.backdrop
        let foregroundID = particles.orbit.x > 0 ? scene.particleAttraction?.foregroundMeshID : nil
        if !frame.hasGlass && foregroundID == nil { frame.dropBackdrop() }
        var foreground: MTLTexture?
        let hadIntermediate = frame.intermediate
        let hadDepth = frame.depth
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        let intermediate = (postProcess || frame.hasGlass) ? try frame.sceneTexture(for: target) : nil
        let tapped = preview?.reserve(target) { try shaders.copyScene.get() }
        let tappedSurface = tapped == nil ? surfacePreview?.reserve(target) { try shaders.copyScene.get() } : nil
        defer {
            if !committed {
                if tapped != nil { preview?.finish() }
                if tappedSurface != nil { surfacePreview?.finish() }
            }
        }
        let output = tapped?.texture ?? tappedSurface?.texture ?? target
        attachment.texture = intermediate ?? output
        // 3D: one depth attachment for Pass 1 (opaque meshes, depth write) and Pass 2 (layers, glyphs, VFX and
        // 3D lines, depth-tested without writes). 2D scenes keep the depth-free v0.7 pass and pipelines.
        let spatialScene = scene.has3D
        let meshes = spatialScene ? presentation.spatial.meshes(for: scene, spaces: spaces, at: animationClock) : []
        let depthModes = spatialScene ? scene.viewports3D.map(\.depthBuffer).filter { $0 != .off } : []
        func isOverlay(_ mesh: ResolvedMesh3D) -> Bool {
            !mesh.debugDepth && mesh.reliefInk?.glyphOverlay == true
        }
        let useDepth = !depthModes.isEmpty || meshes.contains(where: isOverlay)
        let spatial = useDepth ? try shaders.spatial.get() : nil
        let flatSpatial = spatialScene && !useDepth && !meshes.isEmpty ? try shaders.flatSpatial.get() : nil
        if useDepth {
            let memoryless = !frame.hasGlass && supportsMemorylessDepth && !depthModes.contains(.enabled)
            let depth = pass.depthAttachment!
            depth.texture = try frame.depthTexture(for: intermediate ?? target, memoryless: memoryless)
            depth.loadAction = .clear
            depth.clearDepth = 1
            depth.storeAction = frame.hasGlass ? .store : .dontCare
        } else if frame.depth != nil {
            frame.dropDepth()
        }
        attachment.loadAction = .clear
        attachment.storeAction = .store
        let c = scene.clearColor
        attachment.clearColor = power && !tube ? MTLClearColorMake(0, 0, 0, 0)
            : MTLClearColorMake(Double(c.r*c.a), Double(c.g*c.a), Double(c.b*c.a), Double(c.a))
        guard let command = context.commands.makeCommandBuffer(),
              var encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else {
            SwiftalSignpost.end("Encode", encodeSignpost)
            throw MetalRenderError.allocation
        }
        var stats = RenderMetrics()
        stats.primitiveCount = scene.primitives.count
        stats.animatedPrimitiveCount = animatedCount
        stats.drawableWaitMS = drawableWaitMS
        var uniforms = Uniforms(
            viewport: SIMD2(scene.viewport.width, scene.viewport.height),
            pixel: 1 / scene.scale, flash: crtEnvelope.flash,
            scale: SIMD2(crtEnvelope.scaleX, crtEnvelope.scaleY),
            brightness: crtEnvelope.brightness, alpha: crtEnvelope.alpha,
            clock: GPUMotionClock.wrapped(animationClock),
            flatDepth: useDepth ? 1 : 0
        )
        if let fx = crtEnvelope.phosphor {
            uniforms.beam = SIMD4(fx.beamWidthFraction, fx.beamHeight, fx.beamOpacity, fx.dotOpacity)
            uniforms.raster = SIMD2(fx.scanlineOpacity, fx.bloomOpacity)
        }
        var animation = presentation.uniforms(at: animationClock, clockDriven: screenEffect.clockDriven)
        let postCRT = animation.crt
        if tube { animation.crt = .zero }
        do {
            var encoding = true
            defer { if encoding { encoder.endEncoding() } }
            // Scroll offsets, transform groups and 3D layers are resolved on the CPU once per frame into tiny tables.
            let spaceTable = scene.hasCoordinateSpaces ? spaces.map(SpaceGPU.init) : Self.identitySpaces
            let spaceBytes = spaceTable.count * MemoryLayout<SpaceGPU>.stride
            // Spatial layer table (buffer 5): inline for <= 51 layers, a per-frame buffer beyond.
            let layerTable = spatialScene ? SpatialLayerGPU.table(spaces, depthTested: useDepth) : []
            let shapeState = spatial?.shapes ?? shaders.shapes
            func bindScene() throws {
                encoder.setVertexBytes(&animation, length: MemoryLayout<PresentationUniforms>.stride, index: 3)
                encoder.setFragmentBytes(&animation, length: MemoryLayout<PresentationUniforms>.stride, index: 3)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
                // Vertices map content to view space; fragments of non-root spaces fold in the space clip.
                if spaceBytes <= 4096 {
                    spaceTable.withUnsafeBytes {
                        encoder.setVertexBytes($0.baseAddress!, length: spaceBytes, index: 4)
                        encoder.setFragmentBytes($0.baseAddress!, length: spaceBytes, index: 4)
                    }
                } else {
                    let table = try frame.spaces.upload(spaceTable, device: device)
                    encoder.setVertexBuffer(table, offset: 0, index: 4)
                    encoder.setFragmentBuffer(table, offset: 0, index: 4)
                }
                if layerTable.count > SpatialLayerGPU.inlineLimit {
                    let table = try frame.layers.upload(layerTable, device: device)
                    encoder.setVertexBuffer(table, offset: 0, index: 5)
                    encoder.setFragmentBuffer(table, offset: 0, index: 5)
                } else if layerTable.isEmpty {
                    var zero = SpatialLayerGPU.zero
                    encoder.setVertexBytes(&zero, length: MemoryLayout<SpatialLayerGPU>.stride, index: 5)
                    encoder.setFragmentBytes(&zero, length: MemoryLayout<SpatialLayerGPU>.stride, index: 5)
                } else {
                    if frame.layers.storage != nil { frame.layers.release() }
                    layerTable.withUnsafeBytes {
                        encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 5)
                        encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 5)
                    }
                }
                if let spatial { encoder.setDepthStencilState(spatial.translucent) }
            }
            try bindScene()
            func captureBackdrop(_ sceneTexture: MTLTexture, mipmapped: Bool) throws {
                // A glass band above an isolated overlay needs a separate read target.
                if let foreground, foreground === frame.backdrop { frame.dropBackdrop() }
                let snapshot = try frame.backdropTexture(for: sceneTexture)
                encoder.endEncoding()
                encoding = false
                guard let blit = command.makeBlitCommandEncoder() else { throw MetalRenderError.allocation }
                blit.copy(from: sceneTexture, sourceSlice: 0, sourceLevel: 0,
                          to: snapshot, destinationSlice: 0, destinationLevel: 0, sliceCount: 1, levelCount: 1)
                if mipmapped && snapshot.mipmapLevelCount > 1 { blit.generateMipmaps(for: snapshot) }
                blit.endEncoding()
                attachment.loadAction = .load
                if useDepth { pass.depthAttachment.loadAction = .load }
                guard let next = command.makeRenderCommandEncoder(descriptor: pass) else {
                    throw MetalRenderError.allocation
                }
                encoder = next
                encoding = true
                try bindScene()
                encoder.setFragmentTexture(snapshot, index: 0)
            }
            // Scissor of a viewport rect (view points) in device pixels, following the CRT envelope squash.
            func scissor(_ rect: Rect2D) -> MTLScissorRect? {
                let px = Float((intermediate ?? target).width) / max(scene.viewport.width, 1e-3)
                let cx = scene.viewport.width * 0.5, cy = scene.viewport.height * 0.5
                let sx = abs(uniforms.scale.x), sy = abs(uniforms.scale.y)
                let lo = SIMD2(cx + (rect.minX - cx) * sx, cy + (rect.minY - cy) * sy) * px
                let hi = SIMD2(cx + (rect.maxX - cx) * sx, cy + (rect.maxY - cy) * sy) * px
                let w = Float((intermediate ?? target).width), h = Float((intermediate ?? target).height)
                let x0 = max(0, min(w, lo.x.rounded(.down))), y0 = max(0, min(h, lo.y.rounded(.down)))
                let x1 = max(0, min(w, hi.x.rounded(.up))), y1 = max(0, min(h, hi.y.rounded(.up)))
                guard x1 > x0, y1 > y0 else { return nil }
                return MTLScissorRect(x: Int(x0), y: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0))
            }
            let fullScissor = MTLScissorRect(x: 0, y: 0, width: (intermediate ?? target).width,
                                             height: (intermediate ?? target).height)
            let draws = Dictionary(frame.meshDraws.map { ($0.instance, $0) }, uniquingKeysWith: { a, _ in a })
            func drawMeshes(_ meshes: [ResolvedMesh3D], lines: Bool, overlayDepth: MTLRenderPipelineState? = nil,
                            surface: MTLRenderPipelineState? = nil) {
                guard !meshes.isEmpty, let state = lines ? (spatial?.line ?? flatSpatial?.line)
                    : (surface ?? spatial?.mesh ?? flatSpatial?.mesh),
                      let geometry = (lines ? frame.meshLines : frame.meshVertices).storage else { return }
                let indices = frame.meshIndices.storage
                if !lines && indices == nil { return }
                var bound = false
                for mesh in meshes {
                    if !lines && isOverlay(mesh) != (overlayDepth != nil) { continue }
                    guard let draw = draws[mesh.index], lines ? draw.segmentCount > 0 : draw.indexCount > 0,
                          let rect = scissor(mesh.scissor) else { continue }
                    if !bound {
                        encoder.setRenderPipelineState(state)
                        if let spatial, !lines { encoder.setDepthStencilState(spatial.opaque) }
                        bound = true
                    }
                    encoder.setScissorRect(rect)
                    if !lines {
                        var lighting = scene.meshes3D[mesh.index].id == foregroundID ? particles : ParticleControls()
                        lighting.approachCount = min(lighting.approachCount, UInt32(clamping: draw.approachCount))
                        let offset = lighting.approachCount > 0 ? draw.approachOffset : draw.vertexOffset
                        encoder.setVertexBuffer(geometry, offset: offset, index: 9)
                        encoder.setVertexBytes(&lighting, length: MemoryLayout<ParticleControls>.stride, index: 8)
                        encoder.setFragmentBytes(&lighting, length: MemoryLayout<ParticleControls>.stride, index: 8)
                    }
                    var values = MeshUniforms(mesh, reduceMotion: screenEffect.reduceMotion)
                    encoder.setVertexBytes(&values, length: MemoryLayout<MeshUniforms>.stride, index: 6)
                    encoder.setFragmentBytes(&values, length: MemoryLayout<MeshUniforms>.stride, index: 6)
                    if lines {
                        encoder.setVertexBuffer(geometry, offset: draw.lineOffset, index: 0)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                               instanceCount: draw.segmentCount)
                    } else if let indices {
                        encoder.setVertexBuffer(geometry, offset: draw.vertexOffset, index: 0)
                        if let overlayDepth {
                            // Resolve every front surface before any glyph discards a fragment.
                            // A hole then reveals the earlier bands, never a deeper triangle.
                            encoder.setRenderPipelineState(overlayDepth)
                            encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.indexCount, indexType: .uint32,
                                                          indexBuffer: indices, indexBufferOffset: draw.indexOffset)
                            stats.drawCallCount += 1
                            encoder.setRenderPipelineState(state)
                        }
                        encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.indexCount, indexType: .uint32,
                                                      indexBuffer: indices, indexBufferOffset: draw.indexOffset)
                    }
                    stats.drawCallCount += 1
                }
                guard bound else { return }
                encoder.setScissorRect(fullScissor)
                if let spatial { encoder.setDepthStencilState(spatial.translucent) }
            }
            func drawOverlay(_ primitive: RenderPrimitive) {
                var instance = Instance(primitive)
                encoder.setRenderPipelineState(shapeState)
                encoder.setVertexBytes(&instance, length: MemoryLayout<Instance>.stride, index: 0)
                encoder.setFragmentBytes(&instance, length: MemoryLayout<Instance>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                stats.drawCallCount += 1
            }
            if power && c.a > 0 {
                drawOverlay(RenderPrimitive(frame: Rect2D(origin: .zero, size: scene.viewport), kind: .roundedRect, fill: c))
            }
            // Pass 1: opaque meshes write depth before any translucent content.
            drawMeshes(meshes, lines: false)
            // Pass 2 links: glowing 3D lines, depth-tested against the meshes without writing depth, painted at
            // their declaration position among the bands (a link declared between two strata sits between them).
            let resolvedByIndex = Dictionary(meshes.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
            var linesDrawn = 0
            func drawOrderedMeshes(upTo end: Int) throws {
                guard end > linesDrawn else { return }
                for index in frame.lineOrder[linesDrawn..<end] {
                    guard let mesh = resolvedByIndex[index] else { continue }
                    if isOverlay(mesh) {
                        // Earlier color survives, but its depth must not cut holes in the overlay.
                        encoder.endEncoding()
                        encoding = false
                        pass.depthAttachment.loadAction = .clear
                        attachment.loadAction = .load
                        if let foregroundID, foreground == nil, scene.meshes3D[index].id == foregroundID,
                           let intermediate {
                            // The last glass snapshot is dead. Reuse its slot for the orbit
                            // foreground, leaving the original screen intact for flying fragments.
                            foreground = try frame.backdropTexture(for: intermediate)
                            attachment.texture = foreground
                            attachment.loadAction = .clear
                            attachment.clearColor = MTLClearColorMake(0, 0, 0, 0)
                            // A pulsing lens would move the marks under the emitter.
                            if mesh.reliefInk?.anchoredParameters != nil {
                                particles.lens.w = 2
                                // The last presentation component clocks spinning points
                                // only in this foreground pass. Post-processing restores it.
                                animation.crt.w = particles.orbit.y
                            } else {
                                particles.lens.w = 1
                            }
                        }
                        guard let next = command.makeRenderCommandEncoder(descriptor: pass) else {
                            throw MetalRenderError.allocation
                        }
                        encoder = next
                        encoding = true
                        try bindScene()
                        if mesh.reliefInk?.isEnabled == true {
                            let surface = mesh.reliefInk?.surfaceOpacity != nil ? try shaders.glyphSurface.get() : nil
                            drawMeshes([mesh], lines: false, overlayDepth: try shaders.glyphDepth.get(), surface: surface)
                        }
                    }
                    if draws[index]?.segmentCount ?? 0 > 0 { drawMeshes([mesh], lines: true) }
                    if isOverlay(mesh) { encoder.setDepthStencilState(nil) }
                }
                linesDrawn = end
            }
            if !frame.sparkSlots.isEmpty {
                try frame.spark.update(frame.sparkSlots, streams: streams, device: device)
            }
            if !frame.numericSlots.isEmpty {
                try frame.numeric.update(frame.numericSlots, tables: frame.numericTables,
                                         streams: numericStreams, device: device)
            }
            let textures = frame.imageCount > 0
                ? context.textures.textures(for: Set(frame.imageTextures)) : [:]
            stats.glyphCount = frame.glyphCount + frame.numeric.activeQuadCount
            // Z bands: each band paints shapes, images, sparklines, then glyphs. One band = v0.6 draw calls.
            for (b, band) in frame.bands.enumerated() {
                if !meshes.isEmpty, b < frame.linesBefore.count { try drawOrderedMeshes(upTo: frame.linesBefore[b]) }
                // The focal controls above the glyph mesh must not appear on the
                // original screen. Keep the mesh pass active for depth and separation.
                // A plasma release samples these bands as landing sites before
                // the hold. They stay isolated until the matching chips arrive.
                if foreground != nil && particles.formation.x == 0 && particles.fold.x == 0 &&
                    particles.grid.z < Float(ParticleAttraction.absorptionDuration) { continue }
                if !band.shapes.isEmpty, let shapes = frame.shapes.storage {
                    var state = shapeState
                    if band.backdrop != .none, let intermediate {
                        state = try (useDepth ? shaders.glassDepth : shaders.glass).get()
                        try captureBackdrop(foreground ?? intermediate, mipmapped: band.backdrop == .pyramid)
                        let contours = frame.glassContours[band.shapes.lowerBound] ?? []
                        var controls = presentation.glassPointer
                        // xy in view points, z = inactive / hover / pressed, w = contour count.
                        if controls.w == 0 { controls.z = -1 }
                        controls.w = Float(contours.count / 2)
                        encoder.setFragmentBytes(&controls, length: 16, index: 6)
                        if contours.isEmpty {
                            encoder.setFragmentBytes(&controls, length: 16, index: 7)
                        } else {
                            try contours.withUnsafeBytes { bytes in
                                if bytes.count <= 4096 {
                                    encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 7)
                                } else {
                                    guard let buffer = device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count)
                                    else { throw MetalRenderError.allocation }
                                    encoder.setFragmentBuffer(buffer, offset: 0, index: 7)
                                }
                            }
                        }
                    }
                    encoder.drawBatch(state, shapes, from: band.shapes.lowerBound, count: band.shapes.count)
                    stats.drawCallCount += 1
                }
                if !band.images.isEmpty, let images = frame.images.storage {
                    let pipeline = try spatial?.image ?? shaders.image.get()
                    var k = band.images.lowerBound
                    while k < band.images.upperBound {
                        let id = frame.imageTextures[k]
                        var end = k + 1
                        while end < band.images.upperBound && frame.imageTextures[end] == id { end += 1 }
                        if let texture = textures[id] {
                            encoder.setFragmentTexture(texture, index: 0)
                            encoder.drawBatch(pipeline, images, from: k, count: end - k)
                            stats.drawCallCount += 1
                        }
                        k = end
                    }
                }
                if let index = band.morph, let buffer = frame.morphs[index].buffer {
                    let marker = frame.morphs[index].marker
                    let effect = scene.particleMorphs[Int(marker.streamID)]
                    var controls = MorphUniforms(effect, marker, animationClock, reduced: screenEffect.reduceMotion)
                    encoder.setRenderPipelineState(try (useDepth ? shaders.morphDepth : shaders.morph).get())
                    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                    encoder.setVertexBytes(&controls, length: MemoryLayout<MorphUniforms>.stride, index: 6)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: effect.count)
                    stats.drawCallCount += 1
                }
                if !band.sparks.isEmpty {
                    stats.drawCallCount += frame.spark.draw(band.sparks, encoder: encoder, state: spatial?.spark ?? shaders.spark)
                }
                let glyphRange = frame.glyphRange(band.runs)
                if !glyphRange.isEmpty, let glyphs = frame.glyphs.storage {
                    encoder.setFragmentTexture(page?.texture, index: 0)
                    encoder.drawBatch(spatial?.text ?? shaders.text, glyphs, from: glyphRange.lowerBound, count: glyphRange.count,
                                      stride: MemoryLayout<GlyphQuad>.stride)
                    stats.drawCallCount += 1
                }
                if !band.numeric.isEmpty {
                    stats.drawCallCount += frame.numeric.draw(band.numeric, encoder: encoder,
                                                              state: spatial?.text ?? shaders.text,
                                                              texture: page?.texture)
                }
            }
            if !meshes.isEmpty { try drawOrderedMeshes(upTo: frame.lineOrder.count) }
            if let focus = presentation.focus {
                drawOverlay(RenderPrimitive(frame: focus.frame, kind: .roundedRect, borderColor: .cyan,
                    borderWidth: 2, cornerRadius: 4, clipRect: focus.clipRect, scrollGroup: focus.scrollGroup))
            }
            if (power && !tube) || crtEnvelope.phosphor != nil {
                encoder.setRenderPipelineState(spatial?.emission ?? shaders.emission)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                stats.drawCallCount += 1
            }
        }
        if let intermediate {
            let finalState = try postProcess ? shaders.crt : shaders.copyScene.get()
            pass.depthAttachment.texture = nil
            attachment.texture = output
            attachment.loadAction = .dontCare
            guard let post = command.makeRenderCommandEncoder(descriptor: pass)
            else {
                SwiftalSignpost.end("Encode", encodeSignpost)
                throw MetalRenderError.allocation
            }
            post.setRenderPipelineState(finalState)
            post.setFragmentTexture(intermediate, index: 0)
            if postProcess { post.setFragmentTexture(foreground ?? intermediate, index: 1) }
            post.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
            animation.crt = postCRT
            post.setFragmentBytes(&animation, length: MemoryLayout<PresentationUniforms>.stride, index: 3)
            var controls = CRTControls(screenEffect)
            post.setFragmentBytes(&controls, length: MemoryLayout<CRTControls>.stride, index: 0)
            let gridCount = particles.grid.x > 0
                ? Int(particles.grid.y) * Int(ceil(scene.viewport.height / particles.grid.x)) : 0
            if particles.event.w > 0, particles.lens.w == 2, particles.orbit.x > 0 {
                particles.event.z = Float(gridCount)
            } else {
                particles.event = .zero
            }
            var raysInFlight = 0
            if let field = rayField {
                let grid = field.grid(width: output.width, height: output.height)
                let total = grid.x * grid.y
                let fraction = min(1, field.flightDuration / (field.lastArrival - field.firstArrival))
                // The shader enumerates just the window between the current
                // landing and the furthest possible departure. Include both ends.
                raysInFlight = min(total, Int(ceil(Float(total) * fraction)) + 2)
                particles.rayGrid = SIMD4(UInt32(grid.x), UInt32(grid.y), UInt32(field.tilePixels), field.seed)
                particles.rayTime = SIMD4(field.firstArrival, field.lastArrival, field.flightDuration, 1) * duration
                particles.rayStyle = SIMD4(field.spread, field.intensity, field.tail, 0)
                particles.rayFront = field.front
                particles.rayEdges = field.edges
            }
            post.setFragmentBytes(&particles, length: MemoryLayout<ParticleControls>.stride, index: 1)
            post.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            if let tilePipeline {
                post.setRenderPipelineState(tilePipeline)
                var raster = SIMD2(Float(output.width), Float(output.height))
                post.setVertexBytes(&raster, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                post.setVertexBytes(&particles, length: MemoryLayout<ParticleControls>.stride, index: 1)
                post.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
                post.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                    instanceCount: raysInFlight)
                stats.drawCallCount += 1
            }
            if let attractionPipeline {
                post.setRenderPipelineState(attractionPipeline)
                post.setVertexTexture(foreground ?? intermediate, index: 0)
                var vertices = gridCount + Int(particles.event.w * particles.event.w)
                if particles.orbit.x < 0, let buffer = frame.burstPoints {
                    post.setVertexBuffer(buffer, offset: 0, index: 0)
                    if particles.orbit.z < 1 { vertices += scene.particleAttraction?.burstSource?.points.count ?? 0 }
                } else {
                    // Bind an unused slot for fields with no source geometry.
                    post.setVertexBytes(&particles, length: MemoryLayout<ParticleControls>.stride, index: 0)
                }
                post.setVertexBytes(&particles, length: MemoryLayout<ParticleControls>.stride, index: 1)
                post.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
                post.drawPrimitives(type: .point, vertexStart: 0, vertexCount: vertices)
                stats.drawCallCount += 1
            }
            post.endEncoding()
            stats.drawCallCount += 1
        }
        if let tapped {
            try tapped.present(to: target, on: command)
            preview?.deliver(after: command)
            stats.drawCallCount += 1
        } else if let tappedSurface {
            try tappedSurface.present(to: target, on: command)
            surfacePreview?.deliver(frame: tappedSurface, after: command, timestamp: CACurrentMediaTime())
            stats.drawCallCount += 1
        }
        if let drawable {
            #if !targetEnvironment(simulator)
            drawable.addPresentedHandler { [weak self] presented in
                self?.presented(at: presented.presentedTime, clock: animationClock)
            }
            #endif
            command.present(drawable)
        }
        let uploaded = (frame.sparkSlots.isEmpty ? 0 : frame.spark.uploadBytes)
            + (frame.numericSlots.isEmpty ? 0 : frame.numeric.uploadBytes)
        if tapped != nil || rebuilt || needsSlot || intermediate !== hadIntermediate || frame.backdrop !== hadBackdrop || frame.depth !== hadDepth || uploaded > 0
            || frame.layers.storage != nil {
            publishResources()
        }
        stats.textBatchReuses = frames.reduce(0) { $0 &+ $1.batchReuseCount }
        stats.shapedLineHits = frames.reduce(0) { $0 &+ $1.shapedHitCount }
        stats.shapedLineMisses = frames.reduce(0) { $0 &+ $1.shapeMissCount }
        stats.glyphRasterMisses = frames.reduce(0) { $0 &+ $1.glyphRasterMissCount }
        let gpuSignpost = SwiftalSignpost.begin("GPU")
        command.addCompletedHandler { [self, stats, isGPUOnly, rebuilt, gpuSignpost, page] completed in
            SwiftalSignpost.end("GPU", gpuSignpost)
            withExtendedLifetime(page) {}
            defer { releaseSlot(index) }
            guard completed.status == .completed else {
                Logger(subsystem: "Swiftal", category: "Metal").error("GPU failure: \(String(describing: completed.error))")
                return
            }
            let duration = (completed.gpuEndTime - completed.gpuStartTime) * 1000
            timing.withLock {
                $0.sample.gpuUS = duration * 1000
                context.record($0.sample)
            }
            telemetry.withLock { latest in
                latest.drawableWaitMS = stats.drawableWaitMS
                latest.gpuMS = duration
                latest.primitiveCount = stats.primitiveCount
                latest.glyphCount = stats.glyphCount
                latest.animatedPrimitiveCount = stats.animatedPrimitiveCount
                latest.drawCallCount = stats.drawCallCount
                latest.frameCounter &+= 1
                if isGPUOnly { latest.gpuOnlyFrames &+= 1 } else { latest.layoutDrivenFrames &+= 1 }
                if rebuilt { latest.slotRebuilds &+= 1 }
                latest.textBatchReuses = max(latest.textBatchReuses, stats.textBatchReuses)
                latest.shapedLineHits = max(latest.shapedLineHits, stats.shapedLineHits)
                latest.shapedLineMisses = max(latest.shapedLineMisses, stats.shapedLineMisses)
                latest.glyphRasterMisses = max(latest.glyphRasterMisses, stats.glyphRasterMisses)
            }
        }
        lastEncodedSerial = serial
        committed = true
        let beforeCommit = CACurrentMediaTime()
        command.commit()
        let end = CACurrentMediaTime()
        SwiftalSignpost.end("Encode", encodeSignpost)
        stats.cpuEncodeMS = (end - start) * 1000
        telemetry.withLock { [stats] in $0.cpuEncodeMS = stats.cpuEncodeMS }
        let missed = drawable != nil && GPUMotionClock.displayTime(end) > animationClock
        timing.withLock {
            $0.sample.schedulingDelayUS = schedulingDelay
            $0.sample.drawableWaitUS = drawableWaitMS * 1000
            $0.sample.encodeUS = (beforeCommit - start) * 1e6
            $0.sample.commitUS = (end - beforeCommit) * 1e6
            $0.sample.streamUploadBytes = uploaded
            if !isGPUOnly { $0.sample.sceneRebuilds &+= 1 }
            if missed { $0.sample.missedDeadlines &+= 1 }
            context.record($0.sample)
        }
        return Pending(command: command, cpu: stats)
    }

    private static let identitySpaces = [SpaceGPU(.identity)]
    private static let identityTransforms = [SpaceTransform.identity]

    private func presented(at time: Double, clock: Double) {
        timing.withLock { state in
            guard time > state.lastPresentation else { return }
            if state.lastPresentation > 0 {
                state.sample.presentationIntervalUS = (time - state.lastPresentation) * 1e6
                context.record(state.sample)
            }
            state.lastPresentation = time
            state.lastPresentedClock = clock
        }
    }

    private func releaseSlot(_ index: Int) {
        free.withLock { $0.append(index) }
        flights.signal()
    }
}

extension MetalBackgroundRenderer {
    // DispatchQueue.sync can execute inline on the main thread. Always dispatch
    // asynchronously, even for the two blocking headless entry points.
    private func offscreen<T: Sendable>(_ work: @escaping @Sendable () throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        renderQueue.async {
            let value = Result { try work() }
            result.withLock { $0 = value }
            done.signal()
        }
        done.wait()
        return try result.withLock { $0! }.get()
    }

    private func target(_ scene: RenderScene) throws -> MTLTexture {
        let w = ceil(scene.viewport.width * scene.scale), h = ceil(scene.viewport.height * scene.scale)
        guard scene.scale > 0, w > 0, h > 0, w <= 16384, h <= 16384 else {
            throw MetalRenderError.invalidDimensions
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(w),
                                                           height: Int(h), mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        return texture
    }

    public func renderOffscreen(scene: RenderScene, streams: [GPURingStream] = [],
                                numericStreams: [GPUNumericStream] = [],
                                crtEnvelope: CRTEnvelope = .identity,
                                screenEffect: CRTScreenEffect = .off,
                                envelope: CRTEnvelope? = nil,
                                transition: CRTTransition? = nil,
                                scrollTransition: ScrollTransition? = nil,
                                scrollOffsetY: Float = 0,
                                focusedID: String? = nil,
                                animationClock: Double = 0,
                                scrollOffsets: [String: Point2D] = [:],
                                transforms: [String: GroupTransform] = [:],
                                cameras: [String: Camera3D] = [:],
                                spatialTransforms: [String: Transform3D] = [:],
                                cameraTransitions: [CameraTransition] = [],
                                spatialTransitions: [SpatialTransition] = [],
                                debugDepthViewports: Set<String> = [],
                                glassPointer: Point2D? = nil, glassPressed: Bool = false) throws -> CGImage {
        try offscreen { [self] in
            var (sources, numericSources) = input.withLock { ($0.streams, $0.numericStreams) }
            for stream in streams { sources[stream.id] = stream }
            for stream in numericStreams { numericSources[stream.id] = stream }
            let texture = try target(scene)
            let limit = scene.scrollOverflow
            let scroll = scrollTransition?.clamped(to: limit)
            let focus = focusedID.flatMap { id in scene.accessibilityNodes.first { $0.focusID == id && $0.isEnabled } }
            var presentation = Presentation(offset: min(limit, max(0, scrollOffsetY)), scroll: scroll,
                                            transition: transition, focus: focus)
            presentation.glassPointer = Self.pointerValue(glassPointer, glassPressed)
            presentation.transforms = transforms.mapValues { TransformOverride(value: $0, declared: nil) }
            for (id, camera) in cameras { presentation.spatial.setCamera(camera, id: id, declared: nil) }
            for (id, value) in spatialTransforms { presentation.spatial.setTransform(value, id: id, declared: nil) }
            for flight in cameraTransitions { presentation.spatial.play(flight, declared: nil) }
            for flight in spatialTransitions { presentation.spatial.play(flight, declared: nil) }
            for id in debugDepthViewports { presentation.spatial.debugDepth[id] = true }
            for region in scene.effectiveScrollRegions {
                guard let offset = scrollOffsets[region.id] else { continue }
                let clamped = region.clamp(offset)
                presentation.offsets[region.id] = clamped
                if region.id == scene.primaryScrollRegion?.id && scrollOffsets[region.id] != nil {
                    presentation.offset = clamped.y
                }
            }
            _ = try encode(scene, streams: sources, numericStreams: numericSources,
                           target: texture, crtEnvelope: envelope ?? crtEnvelope,
                           presentation: presentation,
                           screenEffect: screenEffect, animationClock: animationClock,
                           animatedCount: scene.animatedPrimitiveCount).finish()
            let w = texture.width, h = texture.height
            var data = Data(count: w * h * 4)
            data.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
            guard let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw MetalRenderError.allocation }
            return image
        }
    }

    /// Measure one submitted frame, including live scene-serial reuse on envelope-only or GPU-motion updates.
    /// Blocks until completion. Target allocation and synchronization are outside the encode interval.
    public func measureSubmittedFrame(screenEffect: CRTScreenEffect? = nil,
                                      animationClock: Double = 0) throws -> RenderMetrics {
        try offscreen { [self] in
            let snapshot = input.withLock { $0 }
            guard let scene = snapshot.scene else { throw MetalRenderError.noScene }
            return try encode(scene, streams: snapshot.streams, numericStreams: snapshot.numericStreams,
                              target: target(scene),
                              serial: snapshot.serial, crtEnvelope: snapshot.envelope,
                               presentation: snapshot.presentation,
                              screenEffect: screenEffect ?? snapshot.screenEffect,
                              animationClock: animationClock, animatedCount: snapshot.animatedPrimitiveCount).finish()
        }
    }

    /// Excludes allocation, warmup, readback and slot waits. GPU intervals use Metal timestamps.
    /// Set `reuseScene: true` to benchmark steady-state GPU-only frames where the scene serial stays constant.
    public func benchmarkOffscreen(scene: RenderScene, iterations: Int = 30,
                                   reuseScene: Bool = false,
                                   animated: Bool = false) throws -> OffscreenBenchmark {
        guard iterations > 0 else { throw MetalRenderError.invalidIterations }
        return try offscreen { [self] in
            let (sources, numericSources) = input.withLock { ($0.streams, $0.numericStreams) }
            let targets = try (0..<3).map { _ in try target(scene) }
            // Zero is reserved for benchmarks. Never overwrite a live submission's serial.
            let serial: UInt64? = reuseScene ? 0 : nil
            if reuseScene {
                lastEncodedSerial = nil
                for frame in frames where frame.serial == 0 { frame.serial = nil }
            }
            let animatedCount = scene.animatedPrimitiveCount
            var pending = [Pending]()
            for texture in targets {
                pending.append(try encode(scene, streams: sources, numericStreams: numericSources,
                                          target: texture, serial: serial,
                                          animatedCount: animatedCount))
            }
            for frame in pending { _ = try frame.finish() }
            pending.removeAll()
            var results = [RenderMetrics]()
            let start = CACurrentMediaTime()
            for i in 0..<iterations {
                if pending.count == 3 { results.append(try pending.removeFirst().finish()) }
                let clock = animated ? Double(i + 1) / 60.0 : 0
                pending.append(try encode(scene, streams: sources, numericStreams: numericSources,
                                          target: targets[i % 3],
                                          serial: serial, animationClock: clock, animatedCount: animatedCount))
            }
            for frame in pending { results.append(try frame.finish()) }
            return OffscreenBenchmark(results, elapsed: CACurrentMediaTime() - start)
        }
    }
}

private extension RenderScene {
    /// False for flat scenes: every primitive maps 1:1 to the view (the v0.6 fast path).
    var hasCoordinateSpaces: Bool {
        !scrollRegions.isEmpty || !transformRegions.isEmpty || scrollViewport.height > 0 || scrollContentHeight > 0
            || has3D
    }

    var animatedPrimitiveCount: Int {
        let now = GPUMotionClock.now()
        let batches = particleMorphs.count { $0.isAnimating(at: now) }
        return primitives.reduce(batches) { $0 + ($1.motion.isAnimated || ($1.effect?.needsAnimationFrames ?? false) ? 1 : 0) }
    }
}
