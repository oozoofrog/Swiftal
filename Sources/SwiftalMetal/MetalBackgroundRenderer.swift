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
    public internal(set) var cpuEncodeMS: Double = 0
    public internal(set) var drawableWaitMS: Double = 0
    public internal(set) var gpuMS: Double = 0
    public internal(set) var primitiveCount = 0
    public internal(set) var glyphCount = 0
    public internal(set) var animatedPrimitiveCount = 0
    public internal(set) var drawCallCount = 0
    public internal(set) var frameCounter: UInt64 = 0
    public internal(set) var layoutDrivenFrames: UInt64 = 0
    public internal(set) var gpuOnlyFrames: UInt64 = 0
    public internal(set) var slotRebuilds: UInt64 = 0
    public internal(set) var drawableMisses: UInt64 = 0
    public internal(set) var skippedTicks: UInt64 = 0
    public internal(set) var textBatchReuses: UInt64 = 0
    public internal(set) var shapedLineHits: UInt64 = 0
    public internal(set) var shapedLineMisses: UInt64 = 0
    public internal(set) var glyphRasterMisses: UInt64 = 0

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

    init(_ frames: [RenderMetrics], elapsed: Double) {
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

/// Owns the state of one view on the main actor and answers every question about it there. After each change it sends the
/// whole state to a `RenderCore`, which draws on the thread of the view and never waits for the main actor.
@MainActor
public final class MetalBackgroundRenderer: SwiftalSceneConsumer {
    typealias CRTControls = RenderCore.CRTControls
    typealias Uniforms = RenderCore.Uniforms

    nonisolated public let device: MTLDevice
    nonisolated public let context: SwiftalMetalContext
    nonisolated let core: RenderCore
    private let inputs: AsyncStream<SentInput>.Continuation
    private let wakes: AsyncStream<Void>.Continuation
    private var input = RenderInput()
    private var updates = 0, changed = false
    private var tracksGlass = false
    /// A newer CRT transition or envelope cancels the completion of the older one.
    private var generation: UInt64 = 0
    /// Bumped per camera / layer id so a newer request cancels an older flight's completion.
    private var spatialGenerations = [String: UInt64]()
    private var subscriptions = [UInt32: UUID]()
    private var numericSubscriptions = [UInt32: UUID]()
    private let textureToken: UUID

    /// Statistics of the frames that the GPU finished.
    nonisolated public var metrics: RenderMetrics { get async { await core.currentMetrics() } }
    /// The statistics and the result of `body` belong to one moment, also while the main actor is busy.
    nonisolated package func metrics<T: Sendable>(with body: @Sendable () -> T) async -> (RenderMetrics, T) {
        await core.metrics(with: body)
    }
    /// Time actually sampled by the last displayed drawable. A queued frame
    /// can reach the display well after the time it represents.
    nonisolated public var lastPresentedClock: Double { get async { await core.presentedClock() } }
    public var isAnimating: Bool { input.isAnimating(at: GPUMotionClock.now()) }

    public convenience init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        try self.init(context: .shared(for: device))
    }

    public init(context: SwiftalMetalContext) throws {
        self.context = context
        device = context.device
        let core = RenderCore(context: context)
        self.core = core
        // Each value replaces an older one that the render thread did not read yet.
        let (inputs, inputSink) = AsyncStream<SentInput>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (wakes, wakeSink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.inputs = inputSink
        self.wakes = wakeSink
        textureToken = context.textures.addObserver { wakeSink.yield() }
        // Detached: a plain task would start on the main actor and wait for it.
        Task.detached(executorPreference: core.taskExecutor, priority: .high) { await core.follow(inputs) }
        Task.detached(executorPreference: core.taskExecutor, priority: .high) { await core.follow(wakes) }
    }

    deinit {
        for (id, token) in subscriptions { input.streams[id]?.removeObserver(token) }
        for (id, token) in numericSubscriptions { input.numericStreams[id]?.removeObserver(token) }
        context.textures.removeObserver(textureToken)
        inputs.finish()
        wakes.finish()
    }

    // MARK: Changes

    /// One frame shows everything that changes before `endUpdate()`.
    public func beginUpdate() { updates += 1 }

    public func endUpdate() {
        updates -= 1
        if updates == 0, changed { send() }
    }

    private func change(needsFrame: Bool = true, _ body: (inout RenderInput) -> Void) {
        body(&input)
        if needsFrame { input.drawRevision &+= 1 }
        if updates == 0 { send() } else { changed = true }
    }

    private func send() {
        changed = false
        input.revision &+= 1
        inputs.yield(SentInput(input))
    }

    /// The newest view shows this renderer. The display link of an older view ends.
    func attach(_ surface: RenderSurface) { change { $0.surface = surface } }

    /// An older view can go away after a newer one took over.
    func detach(_ surface: RenderSurface) {
        guard input.surface == surface else { return }
        change { $0.surface = nil }
    }

    func setPolicy(visible: Bool, fps: Int, for surface: RenderSurface) {
        guard input.surface == surface else { return }
        change {
            $0.visible = visible
            $0.fps = fps
        }
    }

    // MARK: 3D runtime controls (zero layout passes, scene serial unchanged)

    /// Current camera of `Viewport3D(id:)` (runtime override, running flight, or the declared camera).
    public func camera(forViewport id: String) -> Camera3D? {
        if let vp = input.scene?.viewports3D.first(where: { $0.id == id }) {
            return input.presentation.spatial.camera(id: id, declared: vp.camera, at: GPUMotionClock.now())
        }
        return input.presentation.spatial.cameras[id]?.value
    }

    /// Current placement of `Surface3D(id:)` / `Scene3D(id:)`.
    public func spatialTransform(forLayer id: String) -> Transform3D? {
        guard let declared = input.scene.flatMap({ $0.declaredTransform3D(id: id) }) else {
            return input.presentation.spatial.transforms[id]?.value
        }
        return input.presentation.spatial.transform(id: id, declared: declared, at: GPUMotionClock.now())
    }

    private func newSpatialGeneration(_ key: String) -> UInt64 {
        spatialGenerations[key, default: 0] &+= 1
        return spatialGenerations[key] ?? 0
    }

    public func setCamera3D(_ camera: Camera3D, forViewport id: String) {
        _ = newSpatialGeneration("camera:" + id)
        change { state in
            let declared = state.scene?.viewports3D.first { $0.id == id }?.camera
            state.presentation.spatial.setCamera(camera, id: id, declared: declared)
        }
    }

    public func playCameraTransition(_ transition: CameraTransition,
                                     completion: (@MainActor @Sendable () -> Void)? = nil) {
        let key = "camera:" + transition.viewportID
        let generation = newSpatialGeneration(key)
        change { state in
            let declared = state.scene?.viewports3D.first { $0.id == transition.viewportID }?.camera
            state.presentation.spatial.play(transition, declared: declared)
        }
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self] in
            self?.spatialGenerations[key] == generation
        }
    }

    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {
        _ = newSpatialGeneration("layer:" + id)
        change { state in
            let declared = state.scene?.declaredTransform3D(id: id)
            state.presentation.spatial.setTransform(transform, id: id, declared: declared)
        }
    }

    public func playSpatialTransition(_ transition: SpatialTransition,
                                      completion: (@MainActor @Sendable () -> Void)? = nil) {
        let key = "layer:" + transition.id
        let generation = newSpatialGeneration(key)
        change { state in
            let declared = state.scene?.declaredTransform3D(id: transition.id)
            state.presentation.spatial.play(transition, declared: declared)
        }
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self] in
            self?.spatialGenerations[key] == generation
        }
    }

    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {
        change { $0.presentation.spatial.debugDepth[id] = enabled }
    }

    /// Scene serial of every flight slot (nil = not prepared). Camera and layer updates never change them.
    func frameSerials() async -> [UInt64?] { await core.frameSerials(input) }

    /// Serial of the latest `submit(scene:)`.
    var submittedSerial: UInt64 { input.serial }
    /// Number of states that went to the render thread.
    var sentRevision: UInt64 { input.revision }

    package var submittedScene: RenderScene? { input.scene }

    // MARK: Scrolling, transforms and focus

    public var scrollOffsetY: Float {
        input.presentation.scroll?.offset(at: GPUMotionClock.now()) ?? input.presentation.offset
    }

    public func setScrollOffsetY(_ offset: Float) {
        change { state in
            state.presentation.scroll = nil
            state.presentation.offset = min(state.scene?.scrollOverflow ?? 0, max(0, offset))
        }
    }

    public func scrollBy(deltaY: Float) { setScrollOffsetY(scrollOffsetY + deltaY) }

    public func playScrollTransition(_ transition: ScrollTransition) {
        change { $0.presentation.scroll = transition.clamped(to: $0.scene?.scrollOverflow ?? 0) }
    }

    /// Offset of the scroll region `id` (the primary region includes a running `playScrollTransition`).
    public func scrollOffset(forRegion id: String) -> Point2D {
        guard let region = input.scene?.effectiveScrollRegions.first(where: { $0.id == id }) else {
            return input.presentation.offsets[id] ?? .zero
        }
        return input.presentation.offset(of: region, primary: input.scene?.primaryScrollRegion?.id, at: GPUMotionClock.now())
    }

    /// Scrolls region `id` without a layout pass. Offsets are clamped to the region's content.
    public func setScrollOffset(_ offset: Point2D, forRegion id: String) {
        change { state in
            let region = state.scene?.effectiveScrollRegions.first { $0.id == id }
            let value = region?.clamp(offset) ?? Point2D(x: max(0, offset.x), y: max(0, offset.y))
            state.presentation.offsets[id] = value
            if let region, region.id == state.scene?.primaryScrollRegion?.id {
                state.presentation.scroll = nil
                state.presentation.offset = value.y
            }
        }
    }

    /// Current pan / zoom of transform group `id` (runtime override or the declared value).
    public func transform(forGroup id: String) -> GroupTransform {
        if let region = input.scene?.transformRegions.first(where: { $0.id == id }) {
            return input.presentation.transform(of: region)
        }
        return input.presentation.transforms[id]?.value ?? .identity
    }

    /// Pans / zooms transform group `id` on the GPU with zero layout passes.
    public func setTransform(_ transform: GroupTransform, forGroup id: String) {
        change { state in
            let declared = state.scene?.transformRegions.first { $0.id == id }?.declared
            state.presentation.transforms[id] = TransformOverride(value: transform, declared: declared)
        }
    }

    /// Resolved coordinate spaces of the submitted scene at the current time.
    public func currentSpaces() -> [SpaceTransform] {
        input.scene.map { input.presentation.spaces(for: $0, at: GPUMotionClock.now()) } ?? [.identity]
    }

    /// Topmost hit region under `point` (view coordinates) with every scroll / transform space applied.
    public func hitRegion(at point: Point2D) -> HitRegion? {
        input.scene?.hitRegion(at: point, spaces: currentSpaces())
    }

    public func setFocus(id: String?) {
        change { state in
            state.presentation.focus = id.flatMap { key in
                state.scene?.accessibilityNodes.first { $0.focusID == key && $0.isEnabled }
            }
        }
    }

    // MARK: CRT

    public func playCRTTransition(_ transition: CRTTransition,
                                  completion: (@MainActor @Sendable () -> Void)? = nil) {
        generation &+= 1
        change { $0.presentation.transition = transition }
        // Works even when the window is occluded. Validate on delivery,
        // so a reopen cancels an already queued close.
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self, generation] in
            self?.generation == generation
        }
    }

    public func stopCRTTransition() {
        generation &+= 1
        change { $0.presentation.transition = nil }
    }

    /// Shows the envelope without changing the scene serial or invalidating layout.
    public func setCRTEnvelope(_ envelope: CRTEnvelope) {
        generation &+= 1
        change { state in
            state.presentation.transition = nil
            state.envelope = envelope
        }
    }

    /// Map a top-left display point to the scene before hit testing, scrolling or
    /// unprojecting a 3D surface. AppKit and UIKit input already applies this once.
    /// Like crtPostProcess, sample the source raster at the displayed pixel.
    /// Leave points outside the raster unclamped so the transparent rim misses.
    public func scenePoint(fromDisplay point: Point2D) -> Point2D {
        let curvature = input.screenEffect.enabled ? input.screenEffect.curvature : 0
        guard curvature != 0, curvature.isFinite, let size = input.scene?.viewport, size.width > 0, size.height > 0 else {
            return point
        }
        let x = point.x * 2 / size.width - 1
        let y = point.y * 2 / size.height - 1
        let bend = curvature * (x * x + y * y)
        return Point2D(x: point.x + x * bend * size.width * 0.5,
                       y: point.y + y * bend * size.height * 0.5)
    }

    public func setScreenEffect(_ effect: CRTScreenEffect) {
        let isNew = input.screenEffect != effect
        guard isNew || !effect.enabled else { return }
        // An offscreen frame can leave textures behind when the effect is off already.
        change(needsFrame: isNew) {
            $0.screenEffect = effect
            if !effect.enabled { $0.effectEnds &+= 1 }
        }
    }

    /// View points, top-left origin. A nil location clears the highlight without rebuilding the scene.
    public func setGlassPointer(_ point: Point2D?, pressed: Bool = false) {
        let value = Self.pointerValue(point, pressed)
        guard input.presentation.glassPointer != value else { return }
        // A scene that does not show the pointer needs no frame. The next change takes the value along.
        if tracksGlass || input.scene?.particleAttraction != nil {
            change { $0.presentation.glassPointer = value }
        } else {
            input.presentation.glassPointer = value
        }
    }

    private static func pointerValue(_ point: Point2D?, _ pressed: Bool) -> SIMD4<Float> {
        guard let point, point.x.isFinite, point.y.isFinite else { return .zero }
        return SIMD4(point.x, point.y, pressed ? 1 : 0, 1)
    }

    // MARK: Scene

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
        self.tracksGlass = tracksGlass
        change { state in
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
            state.scene = scene
            state.serial &+= 1
            state.animatedPrimitiveCount = animated
        }
    }

    // MARK: Streams and textures

    /// Texture registry shared by every renderer on `context`.
    nonisolated public var textures: SwiftalTextureRegistry { context.textures }

    public func registerStream(_ stream: GPURingStream) {
        change { [wakes] state in
            guard subscriptions[stream.id] == nil else { return }
            state.streams[stream.id] = stream
            subscriptions[stream.id] = stream.addObserver { _, _ in wakes.yield() }
        }
    }

    public func unregisterStream(_ stream: GPURingStream) {
        change { state in
            guard let token = subscriptions.removeValue(forKey: stream.id) else { return }
            state.streams.removeValue(forKey: stream.id)?.removeObserver(token)
        }
    }

    public func registerNumericStream(_ stream: GPUNumericStream) {
        change { [wakes] state in
            guard numericSubscriptions[stream.id] == nil else { return }
            state.numericStreams[stream.id] = stream
            numericSubscriptions[stream.id] = stream.addObserver { _, _ in wakes.yield() }
        }
    }

    public func unregisterNumericStream(_ stream: GPUNumericStream) {
        change { state in
            guard let token = numericSubscriptions.removeValue(forKey: stream.id) else { return }
            state.numericStreams.removeValue(forKey: stream.id)?.removeObserver(token)
        }
    }

    // MARK: Previews

    /// Delivers pixels from this renderer's live drawable path only, including
    /// post-processing. The callback runs on a private serial queue at up to
    /// 15 fps. Passing nil or releasing the surface ends delivery.
    public func setPreviewFrameHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        let old = input.preview
        guard handler != nil || old != nil else { return }
        change { [wakes] in $0.preview = handler.map { PreviewFrameTap(handler: $0) { wakes.yield() } } }
        old?.cancel()
    }

    /// Delivers zero-copy IOSurface-backed `CVPixelBuffer` frames from this renderer's live
    /// drawable path for hardware video encoders (e.g. VideoToolbox). No CPU pixel copy occurs.
    package func setPreviewPixelBufferHandler(maxFPS: Double = 60, inFlightLimit: Int = 2,
                                              _ handler: (@Sendable (SendablePixelBuffer) -> Void)?) {
        let old = input.surfacePreview
        guard handler != nil || old != nil else { return }
        change { [wakes] in
            $0.surfacePreview = handler.map {
                PreviewSurfaceTap(maxFPS: maxFPS, inFlightLimit: inFlightLimit, handler: $0) { wakes.yield() }
            }
        }
        old?.cancel()
    }

    // MARK: Resources and timing

    nonisolated public func resourceSnapshot() -> MetalResourceSnapshot { context.resources(for: core.owner) }
    nonisolated public func frameTimingSnapshot() async -> FrameTimingSnapshot { await core.currentTiming() }

    /// Call after hiding a surface. A later submission can rebuild from the retained scene.
    /// A hidden surface shows no frame after this returns.
    public func releaseResources(_ policy: ResourceReleasePolicy = .transient) async {
        setPreviewFrameHandler(nil)
        setPreviewPixelBufferHandler(nil)
        let latest = input
        await onRenderThread { [core] in await core.releaseResources(policy, latest: latest) }
    }

    /// Draws the current state once without a display link. False means that no drawable or slot was free.
    @discardableResult
    public func render(to layer: CAMetalLayer, at timestamp: CFTimeInterval = GPUMotionClock.now()) async -> Bool {
        await core.render(to: RenderLayer(layer: layer), latest: input, at: timestamp)
    }
}

extension MetalBackgroundRenderer {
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
                                glassPointer: Point2D? = nil, glassPressed: Bool = false) async throws -> CGImage {
        let limit = scene.scrollOverflow
        let focus = focusedID.flatMap { id in scene.accessibilityNodes.first { $0.focusID == id && $0.isEnabled } }
        var presentation = RenderPresentation(offset: min(limit, max(0, scrollOffsetY)),
                                              scroll: scrollTransition?.clamped(to: limit),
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
            if region.id == scene.primaryScrollRegion?.id { presentation.offset = clamped.y }
        }
        var request = request(scene)
        for stream in streams { request.streams[stream.id] = stream }
        for stream in numericStreams { request.numericStreams[stream.id] = stream }
        request.envelope = envelope ?? crtEnvelope
        request.presentation = presentation
        request.screenEffect = screenEffect
        request.animationClock = animationClock
        return try await onRenderThread { [core, request] in try await core.image(request) }
    }

    /// Each wait inside `body` ends on the thread of the view, also while the shared pool is full.
    private func onRenderThread<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        try await withTaskExecutorPreference(core.taskExecutor, operation: body)
    }

    private func request(_ scene: RenderScene) -> RenderCore.OffscreenRequest {
        .init(scene: scene, streams: input.streams, numericStreams: input.numericStreams)
    }

    /// Measure one submitted frame, including live scene-serial reuse on envelope-only or GPU-motion updates.
    /// Returns after the GPU finished. Target allocation and synchronization are outside the encode interval.
    public func measureSubmittedFrame(screenEffect: CRTScreenEffect? = nil,
                                      animationClock: Double = 0) async throws -> RenderMetrics {
        let latest = input
        return try await onRenderThread { [core] in
            try await core.measure(latest, screenEffect: screenEffect, animationClock: animationClock)
        }
    }

    /// Excludes allocation, warmup, readback and slot waits. GPU intervals use Metal timestamps.
    /// Set `reuseScene: true` to benchmark steady-state GPU-only frames where the scene serial stays constant.
    public func benchmarkOffscreen(scene: RenderScene, iterations: Int = 30,
                                   reuseScene: Bool = false,
                                   animated: Bool = false) async throws -> OffscreenBenchmark {
        guard iterations > 0 else { throw MetalRenderError.invalidIterations }
        let request = request(scene)
        return try await onRenderThread { [core] in
            try await core.benchmark(request, iterations: iterations, reuseScene: reuseScene, animated: animated)
        }
    }
}
