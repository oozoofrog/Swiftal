import CoreGraphics
import Foundation
import Metal
import QuartzCore
import SwiftalCore
import os
import simd

/// Draws one view. All its state belongs to the thread of the view, so `encode` needs no lock and no `await`.
actor RenderCore {
    nonisolated let thread = RunLoopExecutor(name: "swiftal.render")
    nonisolated var unownedExecutor: UnownedSerialExecutor { thread.asUnownedSerialExecutor() }

    /// Runs the parts of a task that belong to no actor on the thread too.
    nonisolated let taskExecutor: RenderTaskExecutor

    /// One committed frame. It keeps its slot until `reap()` sees the end of the GPU work.
    private struct Flight {
        let command: MTLCommandBuffer
        let done: AsyncStream<Never>
        let stats: RenderMetrics
        let isGPUOnly, rebuilt: Bool
        let sequence: UInt64
    }

    let context: SwiftalMetalContext
    private let device: MTLDevice
    private let shaders: SwiftalShaders
    private let extras: SwiftalShaders.Extras
    /// Apple GPUs keep a memoryless depth attachment in tile memory (0 bytes of RAM).
    private let supportsMemorylessDepth: Bool

    private(set) var frames = (0..<3).map { _ in FrameBuffers() }
    /// The picture behind glass that is the first item of the scene, while there is such glass.
    private(set) var emptyPixel: (color: SIMD4<UInt8>, texture: MTLTexture)?
    var free = [0, 1, 2]
    private var flights = [Flight?](repeating: nil, count: 3)
    private var sequence: UInt64 = 0
    /// Newest frame in `metrics`. Slots do not end in the order of their numbers.
    private var reaped: UInt64 = 0
    private var lastEncodedSerial: UInt64?
    private var metrics = RenderMetrics()
    private var timing = FrameTimingSnapshot()
    private var lastFrame = 0.0
    private var lastPresentation = 0.0
    private var lastPresentedClock = 0.0
    private(set) lazy var quietPost = thread.makeQuietPost()

    private(set) var input = RenderInput()
    /// A scene that the main actor did not submit yet. `input` contains it, or gets it with the next value from main.
    private var early: ReadyScene?
    /// A scene up to this serial waits for the main actor.
    private var heldSerial: UInt64 = 0
    private(set) var atlas = GlyphAtlas()
    /// Until the first frame, a release or the end, this view can take the texts of others.
    private var takesTexts = true
    private var frameTap: PreviewFrameTap?
    private var surfaceTap: PreviewSurfaceTap?
    /// Waits until a preview client can get the last frame that it missed.
    private var previewRetry: Task<Void, Never>?
    /// Rings when a stream changes while this view rests.
    nonisolated let bell = ViewBell.take()
    private var isClosed = false
    /// The streams of `input`. While they change, each tick looks at them and no write wakes this thread.
    private var live = [any LiveStream]()
    /// All changes of `live` that a frame shows or will show.
    private var seenChanges: UInt64 = 0
    /// Ticks without a change of a stream.
    private var quietTicks = 0
    private var isResting = false
    /// Something changed that no frame shows yet.
    private var dirty = false
    /// Draw the settled end of an animation once before the link pauses.
    private var wasAnimating = false
    private var currentFPS = 0
    private var pacer = FramePacer()
    /// The size that this thread gave the layer.
    private var layerSize = CGSize.zero
    /// Nothing was drawn since the view gave its memory back.
    private var isTrimmed = false
    /// Waits until the view has rested long enough to give memory back.
    private var trim: Task<Void, Never>?
    /// Ticks draw nothing while `releaseResources` waits for the GPU.
    private var releases = 0
    /// Offscreen work and releases run one after the other, so waiting requests hold no targets and never share a slot.
    private var isOffscreenBusy = false
    private var offscreenQueue = [CheckedContinuation<Void, Never>]()

    init(context: SwiftalMetalContext) {
        self.context = context
        taskExecutor = RenderTaskExecutor(thread)
        device = context.device
        shaders = context.shaders
        extras = SwiftalShaders.Extras(context.shaders)
        supportsMemorylessDepth = context.device.supportsFamily(.apple4)
    }

    // MARK: Input

    /// Ends when the renderer goes away. The loops call functions that are not inlined: whatever a loop holds itself
    /// stays in the memory of its task for the life of the view.
    func follow(_ inputs: AsyncStream<SentInput>) async {
        for await next in inputs { receive(next) }
        close()
    }

    func follow(_ scenes: AsyncStream<EarlyScene>) async {
        for await next in scenes { receive(next) }
    }

    func followBell() async {
        for await _ in bell.rings {
            if isClosed { break }
            wake()
        }
        bell.giveBack()
    }

    @inline(never) private func receive(_ next: SentInput) { receive(next.value) }

    @inline(never) private func wake() {
        rise()
        // A ring can also come late, or for another view that shares its place in a stream.
        if changesOfStreams() != seenChanges { dirty = true }
        reconcile()
    }

    @inline(never) private func close() {
        input.surface?.link.invalidate()
        input = RenderInput()
        early = nil
        followStreams()
        frameTap = nil
        surfaceTap = nil
        previewRetry?.cancel()
        trim?.cancel()
        isClosed = true
        takesTexts = false
        bell.ring()
        atlas = GlyphAtlas()
    }

    private func receive(_ next: RenderInput) {
        guard next.revision > input.revision else { return }
        // The early scene knows only the streams of its pass, so look at them when it comes and when it goes.
        let hadEarly = early != nil
        if let early, early.serial > next.serial {
            var next = next
            if next.revision >= early.revision { next.show(early, serial: early.serial) }
            use(next, lookAtStreams: true)
        } else {
            early = nil
            use(next, lookAtStreams: hadEarly)
        }
    }

    /// Shows a scene of the layout while the main actor is busy. Main submits it later with everything that belongs to it.
    @inline(never) private func receive(_ next: EarlyScene) {
        switch next {
        case .hold(let serial):
            heldSerial = max(heldSerial, serial)
            // A scene that a frame can show already stays, as if main had submitted it just before.
            if let early, early.serial <= serial, early.serial != input.serial { self.early = nil }
        case .show(let next):
            guard next.serial > max(input.serial, heldSerial), !isClosed else { return }
            early = next
            // What main sent before the pass is still on its way and brings the scene along.
            guard input.revision >= next.revision else { return }
            var latest = input
            latest.show(next, serial: next.serial)
            use(latest, lookAtStreams: true)
        }
    }

    private func use(_ next: RenderInput, lookAtStreams: Bool) {
        let old = input
        input = next
        if old.drawRevision != next.drawRevision || old.serial != next.serial { dirty = true }
        if old.surface?.link !== next.surface?.link {
            if let old = old.surface {
                old.link.invalidate()
                if old.layer !== next.surface?.layer { giveBack(old.layer) }
            }
            trim?.cancel()
            trim = nil
            next.surface?.attach()
            layerSize = .zero
            currentFPS = 0
            pacer = FramePacer()
        }
        if old.effectEnds != next.effectEnds { dropIntermediates() }
        if old.streamRevision != next.streamRevision
            || (lookAtStreams && (old.streams.keys != next.streams.keys || old.numericStreams.keys != next.numericStreams.keys)) {
            followStreams()
        }
        if old.preview !== next.preview || old.surfacePreview !== next.surfacePreview {
            previewRetry?.cancel()
            previewRetry = nil
        }
        if old.preview !== next.preview { frameTap = next.preview.map(PreviewFrameTap.init) }
        if old.surfacePreview !== next.surfacePreview { surfaceTap = next.surfacePreview.map(PreviewSurfaceTap.init) }
        if old.visible != next.visible { rise() }
        reconcile()
    }

    // MARK: Streams

    private func followStreams() {
        rise()
        let next: [any LiveStream] = Array(input.streams.values) + Array(input.numericStreams.values)
        for stream in live where !next.contains(where: { $0 === stream }) { stream.removeViewer(bell) }
        live = next
    }

    /// Each stream only counts up, so the sum changes with every change.
    private func changesOfStreams() -> UInt64 { live.reduce(0) { $0 &+ $1.generation } }

    private func rise() {
        bell.rise()
        isResting = false
        quietTicks = 0
    }

    /// Stops the looks at each tick. The next write wakes this thread.
    private func rest() {
        isResting = true
        bell.rest()
        for stream in live { stream.addViewer(bell) }
        // A write that came before the bell was ready did not ring it.
        if changesOfStreams() != seenChanges { wake() }
    }

    // MARK: Clock

    private func reconcile() {
        guard let link = input.surface?.link else { return }
        let animates = wasAnimating || input.isAnimating(at: GPUMotionClock.now())
        let looks = !live.isEmpty && !isResting
        let fps = dirty ? 120 : (animates && input.fps > 0 ? input.fps : (looks ? 120 : 0))
        let active = input.visible && fps > 0
        if active && currentFPS != fps {
            currentFPS = fps
            // One rate, not a range from 15: with two such ranges in an app, iOS gives both views a rate between, such as 40.
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(fps), maximum: Float(fps), preferred: Float(fps))
        }
        guard link.isPaused == active else { return }
        link.isPaused = !active
        if !active { trimLater() }
    }

    // MARK: Rest

    /// One second after its last frame a view gives back the drawables that are not on the screen and its offscreen textures.
    /// One task per view sleeps at a time, also when frames come and go.
    private func trimLater(after wait: Double = 1) {
        guard trim == nil, !isTrimmed, !isClosed, input.surface?.link.isPaused == true else { return }
        trim = Task(executorPreference: taskExecutor) { [weak self] in
            guard (try? await Task.sleep(for: .seconds(wait), tolerance: .milliseconds(100))) != nil else { return }
            await self?.trimAtRest()
        }
    }

    private func trimAtRest() {
        // The view that started a cancelled task is gone.
        guard !Task.isCancelled else { return }
        trim = nil
        guard let surface = input.surface, surface.link.isPaused else { return }
        let wait = lastFrame + 1 - CACurrentMediaTime()
        guard wait <= 0 else { return trimLater(after: wait) }
        giveBack(surface.layer)
        isTrimmed = true
    }

    private func giveBack(_ layer: CAMetalLayer) {
        // The layer keeps the drawable on the screen and frees the others when its size changes.
        resize(layer, to: CGSize(width: 1, height: 1))
        // Commands that the GPU still runs hold their textures.
        for frame in frames {
            frame.dropIntermediate()
            frame.dropDepth()
        }
        emptyPixel = nil
    }

    private func resize(_ layer: CAMetalLayer, to size: CGSize) {
        layerSize = size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if layer.drawableSize != size { layer.drawableSize = size }
        CATransaction.commit()
    }

    func tick(due: CFTimeInterval, target: CFTimeInterval) {
        guard let surface = input.surface else { return }
        guard pacer.accepts(due: due, target: target) else {
            metrics.skippedTicks &+= 1
            return
        }
        let changes = changesOfStreams()
        if changes != seenChanges {
            seenChanges = changes
            dirty = true
            quietTicks = 0
        } else {
            quietTicks += 1
        }
        let continuous = input.isAnimating(at: GPUMotionClock.now())
        let finalFrame = wasAnimating && !continuous
        wasAnimating = continuous
        if input.visible, releases == 0, finalFrame || dirty || (continuous && input.fps > 0) {
            SwiftalSignpost.event("VsyncTick")
            let start = CACurrentMediaTime()
            timing.schedulingDelayUS = max(0, start - due) * 1e6
            dirty = !render(to: surface.layer, at: GPUMotionClock.displayTime(target))
            pacer.drew(due: due, target: target, start: start, end: CACurrentMediaTime())
            retryPreviews()
        }
        // An animation with a frame limit ticks less often than its streams can change, so there each write counts.
        if !live.isEmpty, !isResting, input.visible, quietTicks > 2 || (continuous && input.fps > 0 && input.fps < 120) { rest() }
        reconcile()
    }

    /// False means that the next refresh should try again.
    private func render(to layer: CAMetalLayer, at timestamp: CFTimeInterval) -> Bool {
        guard let scene = input.scene, scene.viewport.width > 0, scene.viewport.height > 0, scene.scale > 0 else {
            return true
        }
        // A view without a size shows nothing. A size comes with the next input.
        if layer === input.surface?.layer, input.drawableSize.width <= 0 || input.drawableSize.height <= 0 { return true }
        guard let slot = takeSlot() else {
            metrics.skippedTicks &+= 1
            return false
        }
        return autoreleasepool {
            if layer === input.surface?.layer, layerSize != input.drawableSize { resize(layer, to: input.drawableSize) }
            let drawSignpost = SwiftalSignpost.begin("NextDrawable")
            let drawStart = CACurrentMediaTime()
            let drawable = layer.nextDrawable()
            let drawableWaitMS = (CACurrentMediaTime() - drawStart) * 1000
            SwiftalSignpost.end("NextDrawable", drawSignpost)
            guard let drawable else {
                free.append(slot)
                metrics.drawableMisses &+= 1
                return false
            }
            do {
                _ = try encode(scene, textures: input.textures, streams: input.streams, numericStreams: input.numericStreams,
                               target: drawable.texture, drawable: drawable, serial: input.serial,
                               crtEnvelope: input.envelope, presentation: input.presentation,
                               screenEffect: input.screenEffect, animationClock: timestamp,
                               drawableWaitMS: drawableWaitMS, slot: slot, animatedCount: input.animatedPrimitiveCount)
            } catch {
                Logger(subsystem: "Swiftal", category: "Metal").error("Encoding failed: \(String(describing: error))")
            }
            return true
        }
    }

    func render(to surface: RenderLayer, latest: RenderInput, at timestamp: CFTimeInterval) -> Bool {
        receive(latest)
        defer {
            retryPreviews()
            trimLater()
        }
        return releases == 0 && render(to: surface.layer, at: timestamp)
    }

    // MARK: Previews

    /// The client has its image, so the next frame can use the buffer again.
    func takeBack(_ frame: PreviewFrameTap.Frame) {
        frameTap?.takeBack(frame)
        retryPreviews()
    }

    /// Draws once more for a client that missed a frame, so it also sees the last change of a scene that then rests.
    private func retryPreviews() {
        guard frameTap != nil || surfaceTap != nil, previewRetry == nil, !isClosed else { return }
        let now = CACurrentMediaTime()
        guard let wait = [frameTap?.retry(at: now), surfaceTap?.retry(at: now)].compactMap(\.self).min() else { return }
        guard wait > 0 else {
            dirty = true
            reconcile()
            return
        }
        previewRetry = Task(executorPreference: taskExecutor) { [weak self] in
            guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
            await self?.endPreviewRetry()
        }
    }

    private func endPreviewRetry() {
        previewRetry = nil
        retryPreviews()
    }

    // MARK: Slots

    /// Frees the slots whose GPU work ended and records their times.
    private func reap() {
        for index in flights.indices {
            guard let flight = flights[index] else { continue }
            let command = flight.command
            guard command.status == .completed || command.status == .error else { continue }
            flights[index] = nil
            free.append(index)
            guard command.status == .completed else { continue }
            let stats = flight.stats
            if flight.sequence > reaped {
                reaped = flight.sequence
                metrics.gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1000
                metrics.drawableWaitMS = stats.drawableWaitMS
                metrics.primitiveCount = stats.primitiveCount
                metrics.glyphCount = stats.glyphCount
                metrics.animatedPrimitiveCount = stats.animatedPrimitiveCount
                metrics.drawCallCount = stats.drawCallCount
                timing.gpuUS = metrics.gpuMS * 1000
            }
            metrics.frameCounter &+= 1
            if flight.isGPUOnly { metrics.gpuOnlyFrames &+= 1 } else { metrics.layoutDrivenFrames &+= 1 }
            if flight.rebuilt { metrics.slotRebuilds &+= 1 }
            metrics.textBatchReuses = max(metrics.textBatchReuses, stats.textBatchReuses)
            metrics.shapedLineHits = max(metrics.shapedLineHits, stats.shapedLineHits)
            metrics.shapedLineMisses = max(metrics.shapedLineMisses, stats.shapedLineMisses)
            metrics.glyphRasterMisses = max(metrics.glyphRasterMisses, stats.glyphRasterMisses)
        }
    }

    private func takeSlot() -> Int? {
        reap()
        return free.popLast()
    }

    /// Waits for the end of the GPU work. A live tick never waits.
    private func finish(_ flight: Flight) async throws -> RenderMetrics {
        // A task of its own: the wait ends on this thread when the shared pool is full, and it lasts when the caller is cancelled.
        let done = flight.done
        await Task.detached(executorPreference: taskExecutor) { for await _ in done {} }.value
        guard flight.command.status == .completed else { throw flight.command.error ?? MetalRenderError.commandFailed }
        var result = flight.stats
        result.gpuMS = (flight.command.gpuEndTime - flight.command.gpuStartTime) * 1000
        return result
    }

    /// For offscreen work only: a live tick never waits for a slot.
    private func waitForSlot() async -> Int {
        while true {
            if let slot = takeSlot() { return slot }
            if let flight = flights.compactMap({ $0 }).first { _ = try? await finish(flight) }
        }
    }

    /// A drawable that never came to the display has the time 0.
    func presented(at time: Double, clock: Double) {
        guard time > lastPresentation else { return }
        if lastPresentation > 0 { timing.presentationIntervalUS = (time - lastPresentation) * 1e6 }
        lastPresentation = time
        lastPresentedClock = clock
    }

    // MARK: State for the main actor

    func currentMetrics() -> RenderMetrics { reap(); return metrics }
    func metrics<T: Sendable>(with body: @Sendable () -> T) -> (RenderMetrics, T) { (currentMetrics(), body()) }
    func currentTiming() -> FrameTimingSnapshot { reap(); return timing }
    /// The time of the last frame and its sample. Nil after the view closed.
    func lastSample() -> (time: Double, timing: FrameTimingSnapshot)? { isClosed ? nil : (lastFrame, currentTiming()) }
    func presentedClock() -> Double { lastPresentedClock }
    /// Scene serial of every flight slot (nil = not prepared). Camera and layer updates never change them.
    func frameSerials(_ latest: RenderInput) -> [UInt64?] { receive(latest); return frames.map(\.serial) }

    /// For a view that opens now. Nil without texts.
    func sharedTexts() -> SharedTexts? { atlas.share() }
    func adopt(_ texts: SharedTexts) { if takesTexts { atlas.adopt(texts) } }

    func resources() -> MetalResourceSnapshot? { resourcesAndPages()?.resources }

    /// Nil after the view closed. Views can share a page.
    func resourcesAndPages() -> (resources: MetalResourceSnapshot, pages: [GlyphPage.Lease])? {
        guard !isClosed else { return nil }
        var resources = MetalResourceSnapshot()
        resources.activeRendererCount = 1
        resources.usedPrecompiledLibrary = shaders.usedPrecompiledLibrary
        resources.pipelineCount = SwiftalShaders.sharedPipelineCount + extras.count
        let pages = atlas.livePages
        resources.atlasPageCount = pages.count
        resources.atlasBytes = pages.reduce(0) { $0 + $1.bytes }
        var counted = Set<ObjectIdentifier>()
        for frame in frames { frame.addResources(to: &resources, counted: &counted) }
        resources.intermediateTextureBytes += frameTap?.bytes ?? 0
        resources.intermediateTextureBytes += emptyPixel?.texture.allocatedSize ?? 0
        return (resources, pages)
    }

    private func beginOffscreen() async {
        if isOffscreenBusy {
            await withCheckedContinuation { offscreenQueue.append($0) }
        } else {
            isOffscreenBusy = true
        }
    }

    private func endOffscreen() {
        trimLater()
        if offscreenQueue.isEmpty { isOffscreenBusy = false } else { offscreenQueue.removeFirst().resume() }
    }

    func releaseResources(_ policy: ResourceReleasePolicy, latest: RenderInput) async {
        await beginOffscreen()
        receive(latest)
        releases += 1
        takesTexts = false
        defer { releases -= 1; reconcile(); endOffscreen() }
        while let flight = flights.compactMap({ $0 }).first {
            _ = try? await finish(flight)
            reap()
        }
        frames = frames.map { _ in FrameBuffers() }
        emptyPixel = nil
        if policy == .allRecreatable { atlas = GlyphAtlas() } else { atlas.release() }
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
    }

    /// One pixel with the clear color, rounded as in a pass that clears a texture.
    private func emptyPicture(_ color: ColorRGBA) throws -> MTLTexture {
        var values = SIMD4(color.b * color.a, color.g * color.a, color.r * color.a, color.a)
        values.replace(with: 0, where: values .!= values)
        let pixel = SIMD4<UInt8>((values.clamped(lowerBound: .zero, upperBound: .one) * 255).rounded(.toNearestOrEven))
        if let emptyPixel, emptyPixel.color == pixel { return emptyPixel.texture }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        withUnsafeBytes(of: pixel) {
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 4)
        }
        emptyPixel = (pixel, texture)
        return texture
    }

    /// Per-frame: releases CRT intermediates once the post-process is off (3D resources stay).
    private func dropIntermediateTextures() {
        guard frames.contains(where: { $0.intermediate != nil }) else { return }
        for frame in frames { frame.dropIntermediate() }
    }

    // MARK: Encoding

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
             presentation: RenderPresentation, frame: ParticleAttraction.Frame?, active: Bool) {
            guard active, !effect.reduceMotion, let flow = scene.particleAttraction, let frame,
                  flow.strength.isFinite, flow.strength > 0, flow.protectedRadius.isFinite,
                  flow.clipRect.contains(flow.center) else { return }
            let space = spaces.space(flow.scrollGroup)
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
            if repeats, let node = presentation.focus {
                let rect = spaces.space(node.scrollGroup).visible(node.frame)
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

    private func encode(_ scene: RenderScene, textures: TextureTable, streams: [UInt32: GPURingStream],
                        numericStreams: [UInt32: GPUNumericStream] = [:],
                        target: MTLTexture, drawable: CAMetalDrawable? = nil,
                        serial: UInt64? = nil, crtEnvelope: CRTEnvelope = .identity,
                        presentation: RenderPresentation = RenderPresentation(),
                        screenEffect: CRTScreenEffect = .off, animationClock: Double = 0,
                        drawableWaitMS: Double = 0, slot index: Int, animatedCount: Int) throws -> Flight {
        let frame = frames[index]
        isTrimmed = false
        var committed = false
        defer { if !committed { free.append(index) } }
        let encodeSignpost = SwiftalSignpost.begin("Encode")
        let start = CACurrentMediaTime()
        let isGPUOnly = serial != nil && serial == lastEncodedSerial
        let needsSlot = serial != nil && serial != frame.serial
        let movable = scene.scrollOverflow > 0 || !scene.scrollRegions.isEmpty || !scene.transformRegions.isEmpty
            || scene.has3D
        let peer = needsSlot && movable ? frames.first { $0.serial == serial } : nil
        takesTexts = false
        atlas.frame = sequence
        let spaces = scene.hasCoordinateSpaces ? presentation.spaces(for: scene, at: animationClock) : Self.identityTransforms
        let (rebuilt, page) = try frame.prepare(scene, serial: serial, spaceCount: spaces.count, device: device, atlas: atlas, sharing: peer)
        var presentation = presentation
        if let transition = presentation.transition, transition.kind != .powerOff,
           animationClock >= transition.timeline.end {
            presentation.transition = nil
        }
        let glitch = presentation.transition?.kind == .glitch
        // Impact is a pure envelope flash: no black clear, no emission pass, no post-process.
        let impact = presentation.transition?.kind == .impact
        let power = presentation.transition != nil && !glitch && !impact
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
            if let node = presentation.focus,
               spaces.space(node.scrollGroup).visible(node.frame).contains(.init(x: particles.field.x, y: particles.field.y)) {
                particles.fold.w = 1
            }
        }
        let hasField = particles.field.w > 0
        let inFlight = canEmit && hasField && particleFrame?.finished == false
            && !(particles.fold.x > 0 && particles.orbit.x < 0)
        let attractionPipeline = inFlight ? try extras.attraction.get() : nil
        let rayField = hasField && particles.orbit.x < 0 && particles.fold.x > 0
            ? scene.particleAttraction?.prismTransition?.rayField?.validated : nil
        let duration = Float(ParticleAttraction.burstDuration)
        let tilePipeline: MTLRenderPipelineState? = try rayField.flatMap { field in
            let clock = particles.orbit.z / duration
            guard clock >= field.firstArrival - field.flightDuration, clock < field.lastArrival,
                  field.intensity > 0 else { return nil }
            return try extras.tileRays.get()
        }
        let postProcess = screenEffect.enabled || glitch || hasField
        // With a CRT post pass the whole raster is deflected there. Keep the
        // geometry envelope for standalone transitions without a screen effect.
        let tube = power && screenEffect.enabled && !screenEffect.reduceMotion
        // 3D: one depth attachment for Pass 1 (opaque meshes, depth write) and Pass 2 (layers, glyphs, VFX and
        // 3D lines, depth-tested without writes). 2D scenes keep the depth-free v0.7 pass and pipelines.
        let spatialScene = scene.has3D
        let meshes = spatialScene ? presentation.spatial.meshes(for: scene, spaces: spaces, at: animationClock) : []
        // Behind glass that is the first item there is only the clear color. One pixel holds that picture, and no pass has to end.
        let empty = !power && meshes.isEmpty && frame.glassBands.first == 0 && frame.linesBefore.first == 0
            ? try emptyPicture(scene.clearColor) : nil
        if empty == nil { emptyPixel = nil }
        /// The number of times that glass reads what this frame has drawn so far.
        let captures = frame.glassBands.count - (empty == nil ? 0 : 1)
        if !postProcess && captures == 0 { dropIntermediateTextures() }
        let foregroundID = particles.orbit.x > 0 ? scene.particleAttraction?.foregroundMeshID : nil
        // In all slots, because some rest for long. Commands that the GPU still runs hold their textures.
        if captures == 0 && foregroundID == nil { for frame in frames { frame.dropBackdrop() } }
        if !postProcess, captures == 1 { for frame in frames { frame.setBackdrop(nil) } }
        var foreground: MTLTexture?
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        var intermediate = (postProcess || captures > 0) ? try frame.sceneTexture(for: target) : nil
        // A preview shows only what the display shows.
        let tapped = drawable == nil ? nil : frameTap?.reserve(target) { try extras.copyScene.get() }
        let tappedSurface = drawable == nil || tapped != nil ? nil : surfaceTap?.reserve(target) { try extras.copyScene.get() }
        let output = tapped?.texture ?? tappedSurface?.texture ?? target
        attachment.texture = intermediate ?? output
        let depthModes = spatialScene ? scene.viewports3D.map(\.depthBuffer).filter { $0 != .off } : []
        func isOverlay(_ mesh: ResolvedMesh3D) -> Bool {
            !mesh.debugDepth && mesh.reliefInk?.glyphOverlay == true
        }
        let useDepth = !depthModes.isEmpty || meshes.contains(where: isOverlay)
        let spatial = useDepth ? try extras.spatial.get() : nil
        let flatSpatial = spatialScene && !useDepth && !meshes.isEmpty ? try extras.flatSpatial.get() : nil
        if useDepth {
            let memoryless = captures == 0 && supportsMemorylessDepth && !depthModes.contains(.enabled)
            let depth = pass.depthAttachment!
            depth.texture = try frame.depthTexture(for: intermediate ?? target, memoryless: memoryless)
            depth.loadAction = .clear
            depth.clearDepth = 1
            depth.storeAction = captures > 0 ? .store : .dontCare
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
            /// The copies that the glass of this frame reads.
            var copyKinds = GlassCopies.Kinds()
            /// Ends the pass and goes on in another texture, so that glass can read the picture so far.
            /// Returns the pipeline for the glass.
            func captureBackdrop(_ picture: MTLTexture, for band: Int) throws -> MTLRenderPipelineState {
                // After the last glass panel nothing reads the picture again, unless an effect covers the screen.
                let isLast = band == frame.glassBands.last && !postProcess
                // Glass above an isolated overlay needs a third texture.
                if let foreground, foreground === frame.backdrop { frame.setBackdrop(nil) }
                let next = isLast ? output : try frame.backdropTexture(for: picture)
                let shaders = extras.glass(depth: useDepth), copy = try shaders.copy.get()
                encoder.endEncoding()
                encoding = false
                var copies: GlassCopies?
                if case .pyramid(let blur) = frame.bands[band].backdrop {
                    copies = try frame.drawCopies(of: picture, for: blur, in: spaces[blur.space],
                                                  viewport: scene.viewport, viewScale: scene.scale, squash: uniforms.scale,
                                                  isMoving: power && !tube, command: command, shaders: shaders)
                }
                stats.drawCallCount += copies?.drawCount ?? 0
                copyKinds.formUnion(copies?.kinds ?? [])
                let glass = try (copies?.kinds.contains(.patch) == true ? shaders.patch : shaders.whole).get()
                if isLast {
                    intermediate = nil
                    if useDepth { pass.depthAttachment.storeAction = .dontCare }
                } else if foreground != nil {
                    frame.setBackdrop(picture)
                    foreground = next
                } else {
                    frame.setBackdrop(picture, scene: next)
                    intermediate = next
                }
                attachment.texture = next
                attachment.loadAction = .dontCare
                if useDepth { pass.depthAttachment.loadAction = .load }
                guard let resumed = command.makeRenderCommandEncoder(descriptor: pass) else {
                    throw MetalRenderError.allocation
                }
                encoder = resumed
                encoding = true
                encoder.setRenderPipelineState(copy)
                encoder.setFragmentTexture(picture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                stats.drawCallCount += 1
                try bindScene()
                bindBackdrop(picture, copies: copies)
                return glass
            }
            func bindBackdrop(_ picture: MTLTexture, copies: GlassCopies?) {
                encoder.setFragmentTexture(picture, index: 0)
                encoder.setFragmentTexture(copies?.texture ?? picture, index: 1)
                let table = copies?.table ?? [.zero]
                encoder.setFragmentBytes(table, length: table.count * MemoryLayout<SIMD4<Float>>.stride, index: 8)
            }
            // Follows the CRT envelope squash.
            func scissor(_ rect: Rect2D) -> MTLScissorRect? {
                let size = intermediate ?? target
                return MTLScissorRect(rect, of: scene.viewport, squash: SIMD2(uniforms.scale.x, uniforms.scale.y), in: SIMD2(size.width, size.height))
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
                            let surface = mesh.reliefInk?.surfaceOpacity != nil ? try extras.glyphSurface.get() : nil
                            drawMeshes([mesh], lines: false, overlayDepth: try extras.glyphDepth.get(), surface: surface)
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
            let shown = frame.imageCount > 0
                ? textures.textures(for: Set(frame.imageTextures)) : [:]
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
                    if band.backdrop != .none, let picture = (b == 0 ? empty : nil) ?? foreground ?? intermediate {
                        if picture === empty {
                            state = try extras.glass(depth: useDepth).whole.get()
                            bindBackdrop(picture, copies: nil)
                        } else {
                            state = try captureBackdrop(picture, for: b)
                        }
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
                    let pipeline = try spatial?.image ?? extras.image.get()
                    var k = band.images.lowerBound
                    while k < band.images.upperBound {
                        let reference = frame.imageTextures[k]
                        var end = k + 1
                        while end < band.images.upperBound && frame.imageTextures[end] == reference { end += 1 }
                        if let texture = shown[reference] {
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
                    encoder.setRenderPipelineState(try (useDepth ? extras.morphDepth : extras.morph).get())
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
            for frame in frames { frame.keepCopies(copyKinds) }
            if !meshes.isEmpty { try drawOrderedMeshes(upTo: frame.lineOrder.count) }
            if let focus = presentation.focus {
                drawOverlay(RenderPrimitive(frame: focus.frame, kind: .roundedRect, borderColor: .cyan,
                    borderWidth: 2, cornerRadius: 4, clipRect: focus.clipRect,
                    scrollGroup: Int(focus.scrollGroup) < spaces.count ? focus.scrollGroup : 0))
            }
            if (power && !tube) || crtEnvelope.phosphor != nil {
                encoder.setRenderPipelineState(spatial?.emission ?? shaders.emission)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                stats.drawCallCount += 1
            }
        }
        if let intermediate {
            let finalState = try postProcess ? shaders.crt : extras.copyScene.get()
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
            frameTap?.deliver(tapped, after: command)
            stats.drawCallCount += 1
        } else if let tappedSurface {
            try tappedSurface.present(to: target, on: command)
            surfaceTap?.deliver(tappedSurface, after: command, timestamp: CACurrentMediaTime())
            stats.drawCallCount += 1
        }
        if let drawable {
            #if !targetEnvironment(simulator)
            drawable.addPresentedHandler { [weak self, quietPost] in
                let time = $0.presentedTime
                quietPost { [weak self] in self?.assumeIsolated { $0.presented(at: time, clock: animationClock) } }
            }
            #endif
            command.present(drawable)
        }
        let uploaded = (frame.sparkSlots.isEmpty ? 0 : frame.spark.uploadBytes)
            + (frame.numericSlots.isEmpty ? 0 : frame.numeric.uploadBytes)
        stats.textBatchReuses = atlas.batchReuseCount
        stats.shapedLineHits = atlas.shapedHitCount
        stats.shapedLineMisses = atlas.shapeMissCount
        stats.glyphRasterMisses = atlas.glyphRasterMissCount
        let gpuSignpost = SwiftalSignpost.begin("GPU")
        // Nobody waits for `done` during live rendering, so the end of a frame does not wake the thread of the view.
        let (done, end) = AsyncStream<Never>.makeStream()
        command.addCompletedHandler { [lease = page?.lease] command in
            // The atlas can drop this page meanwhile.
            withExtendedLifetime(lease) {}
            if command.status != .completed {
                Logger(subsystem: "Swiftal", category: "Metal").error("GPU failure: \(String(describing: command.error))")
            }
            SwiftalSignpost.end("GPU", gpuSignpost)
            end.finish()
        }
        lastEncodedSerial = serial
        sequence &+= 1
        committed = true
        let beforeCommit = CACurrentMediaTime()
        command.commit()
        let afterCommit = CACurrentMediaTime()
        SwiftalSignpost.end("Encode", encodeSignpost)
        stats.cpuEncodeMS = (afterCommit - start) * 1000
        metrics.cpuEncodeMS = stats.cpuEncodeMS
        timing.drawableWaitUS = drawableWaitMS * 1000
        timing.encodeUS = (beforeCommit - start) * 1e6
        timing.commitUS = (afterCommit - beforeCommit) * 1e6
        timing.streamUploadBytes = uploaded
        if !isGPUOnly { timing.sceneRebuilds &+= 1 }
        if drawable != nil && GPUMotionClock.displayTime(afterCommit) > animationClock { timing.missedDeadlines &+= 1 }
        lastFrame = afterCommit
        let flight = Flight(command: command, done: done, stats: stats, isGPUOnly: isGPUOnly, rebuilt: rebuilt,
                            sequence: sequence)
        flights[index] = flight
        return flight
    }

    private static let identitySpaces = [SpaceGPU(.identity)]
    static let identityTransforms = [SpaceTransform.identity]

    // MARK: Offscreen

    struct OffscreenRequest: Sendable {
        var scene: RenderScene
        var textures: TextureTable
        var streams = [UInt32: GPURingStream]()
        var numericStreams = [UInt32: GPUNumericStream]()
        var envelope = CRTEnvelope.identity
        var presentation = RenderPresentation()
        var screenEffect = CRTScreenEffect.off
        var animationClock = 0.0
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

    func image(_ request: OffscreenRequest) async throws -> CGImage {
        await beginOffscreen()
        defer { endOffscreen() }
        let texture = try target(request.scene)
        let flight = try await encode(request.scene, textures: request.textures, streams: request.streams, numericStreams: request.numericStreams,
                             target: texture, crtEnvelope: request.envelope, presentation: request.presentation,
                             screenEffect: request.screenEffect, animationClock: request.animationClock,
                             slot: waitForSlot(), animatedCount: request.scene.animatedPrimitiveCount)
        _ = try await finish(flight)
        reap()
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

    func measure(_ latest: RenderInput, screenEffect: CRTScreenEffect?, animationClock: Double) async throws -> RenderMetrics {
        await beginOffscreen()
        defer { endOffscreen() }
        receive(latest)
        let slot = await waitForSlot()
        var isUsed = false
        defer { if !isUsed { free.append(slot) } }
        // A newer state can arrive during each of the two waits.
        let latest = input
        guard let scene = latest.scene else { throw MetalRenderError.noScene }
        let texture = try target(scene)
        isUsed = true
        let flight = try encode(scene, textures: latest.textures, streams: latest.streams, numericStreams: latest.numericStreams,
                                target: texture, serial: latest.serial, crtEnvelope: latest.envelope,
                                presentation: latest.presentation, screenEffect: screenEffect ?? latest.screenEffect,
                                animationClock: animationClock, slot: slot, animatedCount: latest.animatedPrimitiveCount)
        let result = try await finish(flight)
        reap()
        return result
    }

    func benchmark(_ request: OffscreenRequest, iterations: Int, reuseScene: Bool, animated: Bool) async throws -> OffscreenBenchmark {
        await beginOffscreen()
        defer { endOffscreen() }
        let scene = request.scene
        let targets = try (0..<3).map { _ in try target(scene) }
        // Zero is reserved for benchmarks. Never overwrite a live submission's serial.
        let serial: UInt64? = reuseScene ? 0 : nil
        if reuseScene {
            lastEncodedSerial = nil
            for frame in frames where frame.serial == 0 { frame.serial = nil }
        }
        let animatedCount = scene.animatedPrimitiveCount
        func next(_ i: Int, clock: Double) async throws -> Flight {
            try encode(scene, textures: request.textures, streams: request.streams, numericStreams: request.numericStreams,
                       target: targets[i % 3], serial: serial, animationClock: clock, slot: await waitForSlot(), animatedCount: animatedCount)
        }
        var pending = [Flight]()
        for i in 0..<3 { pending.append(try await next(i, clock: 0)) }
        for flight in pending { _ = try await finish(flight) }
        pending.removeAll()
        var results = [RenderMetrics]()
        let start = CACurrentMediaTime()
        for i in 0..<iterations {
            if pending.count == 3 { results.append(try await finish(pending.removeFirst())) }
            pending.append(try await next(i, clock: animated ? Double(i + 1) / 60.0 : 0))
        }
        for flight in pending { results.append(try await finish(flight)) }
        reap()
        return OffscreenBenchmark(results, elapsed: CACurrentMediaTime() - start)
    }
}

/// Draws at most one frame per refresh of the display. The link and the encoder share a thread, so a tick waits while a
/// slow frame is encoded. A frame for each waiting tick would leave one more frame in the queue of the display, and every
/// later frame would show one refresh later.
struct FramePacer {
    private var due = 0.0, target = 0.0, start = 0.0, end = 0.0
    /// The last frame started late and took the place of the refresh after it.
    private var isLate = false

    func accepts(due next: Double, target nextTarget: Double) -> Bool {
        // After one missed refresh the link still reports the time of that refresh.
        let missed = next > start && next < end
        // The interval can change between two calls. A shorter one brings a new refresh sooner.
        let taken = isLate && next - due < 0.9 * min(target - due, nextTarget - next)
        return !missed && !taken
    }

    mutating func drew(due: Double, target: Double, start: Double, end: Double) {
        // After more missed refreshes the link calls at once, reports the time of the call and counts on from there.
        isLate = self.end > self.target && due < self.end + 0.0005
        (self.due, self.target, self.start, self.end) = (due, target, start, end)
    }
}

/// Hands a layer to the render thread, which only takes drawables from it.
struct RenderLayer: @unchecked Sendable { let layer: CAMetalLayer }

extension MTLScissorRect {
    /// The pixels of `rect` in a target of `size` pixels that shows the whole viewport. Nil without any.
    /// The target can have other proportions than the view while a window changes its size.
    init?(_ rect: Rect2D, of viewport: Size2D, squash: SIMD2<Float>, in size: SIMD2<Int>) {
        let limit = SIMD2<Float>(size), view = SIMD2(viewport.width, viewport.height), center = view * 0.5
        let scale = SIMD2(abs(squash.x), abs(squash.y)), pixels = limit / simd_max(view, SIMD2(repeating: 1e-3))
        let low = (center + (SIMD2(rect.minX, rect.minY) - center) * scale) * pixels
        let high = (center + (SIMD2(rect.maxX, rect.maxY) - center) * scale) * pixels
        let from = simd_clamp(low.rounded(.down), .zero, limit), to = simd_clamp(high.rounded(.up), .zero, limit)
        guard to.x > from.x, to.y > from.y else { return nil }
        self.init(x: Int(from.x), y: Int(from.y), width: Int(to.x - from.x), height: Int(to.y - from.y))
    }
}

private extension [SpaceTransform] {
    /// The space of an item. An item in a space that the scene does not declare is on the view.
    func space(_ group: UInt32) -> SpaceTransform { Int(group) < count ? self[Int(group)] : .identity }
}

extension RenderScene {
    /// False for flat scenes: every primitive maps 1:1 to the view (the v0.6 fast path).
    var hasCoordinateSpaces: Bool {
        !scrollRegions.isEmpty || !transformRegions.isEmpty || scrollViewport.height > 0 || scrollContentHeight > 0
            || has3D
    }

    /// Items in a space that the scene does not declare are on the view, as they are for `hitRegion(at:spaces:)`.
    func movingToView(spacesFrom count: UInt32) -> RenderScene {
        guard primitives.contains(where: { $0.scrollGroup >= count }) || textRuns.contains(where: { $0.scrollGroup >= count })
            || numericTextSlots.contains(where: { $0.scrollGroup >= count }) else { return self }
        var scene = self
        for i in primitives.indices where primitives[i].scrollGroup >= count { scene.primitives[i].scrollGroup = 0 }
        for i in textRuns.indices where textRuns[i].scrollGroup >= count { scene.textRuns[i].scrollGroup = 0 }
        for i in numericTextSlots.indices where numericTextSlots[i].scrollGroup >= count { scene.numericTextSlots[i].scrollGroup = 0 }
        return scene
    }

    var animatedPrimitiveCount: Int {
        let now = GPUMotionClock.now()
        let batches = particleMorphs.count { $0.isAnimating(at: now) }
        return primitives.reduce(batches) { $0 + ($1.motion.isAnimated || ($1.effect?.needsAnimationFrames ?? false) ? 1 : 0) }
    }
}
