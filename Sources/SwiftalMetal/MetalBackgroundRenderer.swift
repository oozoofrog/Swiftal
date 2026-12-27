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
public final class MetalBackgroundRenderer: SwiftalSceneConsumer, EarlySceneConsumer {
    typealias CRTControls = RenderCore.CRTControls
    typealias Uniforms = RenderCore.Uniforms

    nonisolated public let device: MTLDevice
    nonisolated public let context: SwiftalMetalContext
    nonisolated let core: RenderCore
    private let inputs: AsyncStream<SentInput>.Continuation
    /// Layout passes send their scenes here.
    private let earlyScenes: AsyncStream<EarlyScene>.Continuation
    private var input = RenderInput()
    private var updates = 0, changed = false
    private var tracksGlass = false
    private var lastSerial: UInt64 = 0
    /// `RenderCore` does not know the pointer, because the scene did not show it.
    private var isPointerNew = false
    /// A newer CRT transition or envelope cancels the completion of the older one.
    private var generation: UInt64 = 0
    /// Bumped per camera / layer id so a newer request cancels an older flight's completion.
    private var spatialGenerations = [String: UInt64]()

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
        self.inputs = inputSink
        let (scenes, sceneSink) = AsyncStream<EarlyScene>.makeStream(bufferingPolicy: .bufferingNewest(2))
        earlyScenes = sceneSink
        input.textures = context.textures.table
        let others = context.add(core)
        context.textures.add(self)
        // Detached: a plain task would start on the main actor and wait for it.
        Task.detached(executorPreference: core.taskExecutor, priority: .high) { await core.follow(inputs) }
        Task.detached(executorPreference: core.taskExecutor, priority: .high) { await core.follow(scenes) }
        Task.detached(executorPreference: core.taskExecutor, priority: .high) { await core.followBell() }
        // The texts of a new view are often on the screen already. The first frame does not wait for them. The threads of
        // the open views do the asking, so a busy one does not keep the thread of this view after it closes.
        for other in others {
            Task.detached(executorPreference: other.taskExecutor, priority: .high) { [weak core] in
                if let texts = await other.sharedTexts() { await core?.adopt(texts) }
            }
        }
    }

    deinit {
        inputs.finish()
        earlyScenes.finish()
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
    func attach(_ surface: RenderSurface, size: CGSize) {
        change {
            $0.surface = surface
            $0.drawableSize = size
        }
    }

    func resize(_ surface: RenderSurface, to size: CGSize) {
        guard input.surface == surface else { return }
        change { $0.drawableSize = size }
    }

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
        let value = min(input.scene?.scrollOverflow ?? 0, max(0, offset))
        // The engine sends the offsets, the focus and the transforms again with each scene. An equal value needs no frame.
        guard input.presentation.scroll != nil || input.presentation.offset != value else { return }
        change { state in
            state.presentation.scroll = nil
            state.presentation.offset = value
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
        let region = input.scene?.effectiveScrollRegions.first { $0.id == id }
        let value = region?.clamp(offset) ?? Point2D(x: max(0, offset.x), y: max(0, offset.y))
        let isPrimary = region != nil && region?.id == input.scene?.primaryScrollRegion?.id
        guard input.presentation.offsets[id] != value
            || (isPrimary && (input.presentation.scroll != nil || input.presentation.offset != value.y)) else { return }
        change { state in
            state.presentation.offsets[id] = value
            if isPrimary {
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
        let declared = input.scene?.transformRegions.first { $0.id == id }?.declared
        let value = TransformOverride(value: transform, declared: declared)
        guard input.presentation.transforms[id] != value else { return }
        change { $0.presentation.transforms[id] = value }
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
        let focus = id.flatMap { key in input.scene?.accessibilityNodes.first { $0.focusID == key && $0.isEnabled } }
        guard input.presentation.focus != focus else { return }
        change { $0.presentation.focus = focus }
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
        if input.scene.map(showsPointer) == true {
            change { $0.presentation.glassPointer = value }
        } else {
            input.presentation.glassPointer = value
            isPointerNew = true
        }
    }

    private func showsPointer(_ scene: RenderScene) -> Bool { tracksGlass || scene.particleAttraction != nil }

    private static func pointerValue(_ point: Point2D?, _ pressed: Bool) -> SIMD4<Float> {
        guard let point, point.x.isFinite, point.y.isFinite else { return .zero }
        return SIMD4(point.x, point.y, pressed ? 1 : 0, 1)
    }

    // MARK: Scene

    public func submit(scene: RenderScene) { submit(ReadyScene(scene, serial: nextSerial())) }

    package func submit(_ prepared: any Sendable, at place: ScenePlace) {
        if let next = prepared as? ReadyScene { submit(next) }
    }

    private func submit(_ next: ReadyScene) {
        SwiftalSignpost.event("SceneSubmit")
        tracksGlass = next.tracksGlass
        // Another scene can come between the start and the end of a pass. The last one that main submits stays.
        let serial = next.serial > input.serial ? next.serial : nextSerial()
        // `RenderCore` draws a frame for a new serial, so it needs none for a scene that it has already.
        change(needsFrame: isPointerNew && showsPointer(next.scene)) { $0.show(next, serial: serial) }
        isPointerNew = false
    }

    private func nextSerial() -> UInt64 {
        lastSerial &+= 1
        return lastSerial
    }

    package func reservePlace() -> ScenePlace {
        let serial = nextSerial(), revision = input.revision, isOpen = updates > 0
        return ScenePlace(serial: serial) { [earlyScenes] scene, streams, numericStreams, isEarly in
            let next = ReadyScene(scene, serial: serial, revision: revision, streams: streams, numericStreams: numericStreams)
            // A scene does not come before the end of an open group.
            if isEarly, !isOpen { earlyScenes.yield(.show(next)) }
            return next
        }
    }

    package func holdScene(at place: ScenePlace) { earlyScenes.yield(.hold(place.serial)) }

    // MARK: Streams and textures

    /// Texture registry shared by every renderer on `context`.
    nonisolated public var textures: SwiftalTextureRegistry { context.textures }

    func show(_ table: TextureTable) { change { $0.textures = table } }

    public func registerStream(_ stream: GPURingStream) {
        change { state in
            guard state.streams[stream.id] == nil else { return }
            state.streams[stream.id] = stream
            state.streamRevision &+= 1
        }
    }

    public func unregisterStream(_ stream: GPURingStream) {
        change { state in
            if state.streams.removeValue(forKey: stream.id) != nil { state.streamRevision &+= 1 }
        }
    }

    public func registerNumericStream(_ stream: GPUNumericStream) {
        change { state in
            guard state.numericStreams[stream.id] == nil else { return }
            state.numericStreams[stream.id] = stream
            state.streamRevision &+= 1
        }
    }

    public func unregisterNumericStream(_ stream: GPUNumericStream) {
        change { state in
            if state.numericStreams.removeValue(forKey: stream.id) != nil { state.streamRevision &+= 1 }
        }
    }

    // MARK: Previews

    /// Delivers pixels from this renderer's live drawable path only, including
    /// post-processing. The callback runs outside the main actor, one call at a
    /// time and at up to 15 fps. Passing nil or releasing the surface ends delivery;
    /// only a call that begins at that moment can still come. Do not block in it.
    public func setPreviewFrameHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        let old = input.preview
        guard handler != nil || old != nil else { return }
        change { $0.preview = handler.map { PreviewClient(core: core, $0) } }
        old?.cancel()
    }

    /// Delivers zero-copy IOSurface-backed `CVPixelBuffer` frames from this renderer's live
    /// drawable path for hardware video encoders (e.g. VideoToolbox). No CPU pixel copy occurs.
    /// The callback runs on a thread of Metal and must return at once. Frames that the GPU still draws come after nil too.
    /// While an image handler is set, it gets a frame first and this one only the frames that the image handler leaves.
    package func setPreviewPixelBufferHandler(maxFPS: Double = 60, inFlightLimit: Int = 2,
                                              _ handler: (@Sendable (SendablePixelBuffer) -> Void)?) {
        guard handler != nil || input.surfacePreview != nil else { return }
        change {
            $0.surfacePreview = handler.map {
                PreviewSurfaceClient(maxFPS: maxFPS, inFlightLimit: inFlightLimit, handler: $0)
            }
        }
    }

    // MARK: Resources and timing

    nonisolated public func resourceSnapshot() async -> MetalResourceSnapshot { await core.resources() ?? MetalResourceSnapshot() }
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
        .init(scene: scene, textures: input.textures, streams: input.streams, numericStreams: input.numericStreams)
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
