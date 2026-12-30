#if os(Windows)
import func WinSDK.GetCurrentThreadId
#else
import Darwin
#endif
import Foundation
#if canImport(os)
import os
#endif
import SwiftalCore

/// Background layout, diff and interaction engine.
///
/// Every pass — `body` evaluation, `measure` → `place` → `emit`, zIndex sort — runs on one dedicated
/// serial `userInteractive` queue (`swiftal.layout`), never on the main thread. Invalidations are
/// single-flight / latest-wins: however many arrive while a pass is running, at most one follow-up pass runs.
///
/// The root view is placed at the viewport's top-leading corner at its measured size
/// (use `.frame(maxWidth: .infinity, maxHeight: .infinity)` on the root to fill the viewport).
public final class SwiftalEngine: @unchecked Sendable {
    public static let layoutQueueLabel = "swiftal.layout"

    private enum Phase: Sendable {
        case idle, scheduled, running, runningDirty
    }

    private struct Hovered: Sendable {
        let nodeID: UInt64
        let handler: @Sendable (Bool) -> Void
    }

    private struct Shared: Sendable {
        var phase: Phase = .idle
        var batchDepth = 0
        var deferredInvalidation = false
        var viewport: Size2D
        var scale: Float
        var clearColor: ColorRGBA
        var consumer: (any SwiftalSceneConsumer)?
        var scene: RenderScene?
        var handlers: [UInt64: InteractionHandlers] = [:]
        var hovered: Hovered?
        /// Persistent per-region offsets keyed by `ScrollRegionInfo.id`.
        var scrollOffsets: [String: Point2D] = [:]
        /// GPU-interpolated transition of the primary region (legacy vertical API).
        var scroll: ScrollTransition?
        var transforms: [String: TransformState] = [:]
        var touchRouter = TouchRouter()
        var capture: Capture?
        var magnify: MagnifyCapture?
        var richEditors: [RichTextPlacement] = []
        var editingTextInputID: String?
        var textInputs: [String: TextInputSpec] = [:]
        var focusedID: String?
        var onScrollChange: (@Sendable (Float) -> Void)?
        var onScrollRegionChange: (@Sendable (String, Point2D) -> Void)?
        var onTransformChange: (@Sendable (String, GroupTransform) -> Void)?
        var onPresentMenu: (@Sendable (MenuRequest) -> Void)?
        var onBeginTextEditing: (@Sendable (TextInputRegion) -> Void)?
        var onEndTextEditing: (@Sendable (String) -> Void)?
        var onScenePublished: (@Sendable (RenderScene) -> Void)?
        /// Host-internal: scene, scroll offsets or transforms changed (repositions native overlays).
        var onGeometryChange: (@Sendable () -> Void)?
        var passCount = 0
        /// Runtime cameras / 3D placements and their flights (mirrors the renderer for hit-testing).
        var spatial = SpatialPresentation()
        var spatialGenerations: [String: UInt64] = [:]

        func offset(of region: ScrollRegionInfo, primary: UInt16?, at time: Double) -> Point2D {
            var value = scrollOffsets[region.id] ?? .zero
            if region.groupId == primary, let scroll { value.y = scroll.offset(at: time) }
            return region.clamp(value)
        }

        func spaces(at time: Double = GPUMotionClock.now()) -> [SpaceTransform] {
            guard let scene else { return [.identity] }
            let primary = scene.primaryScrollRegion?.groupId
            return spatial.spaces(for: scene, at: time, scrollOffset: { offset(of: $0, primary: primary, at: time) },
                                  transform: { transforms[$0.id]?.current ?? $0.declared })
        }

        var currentOffset: Float {
            guard let region = scene?.primaryScrollRegion else { return 0 }
            return offset(of: region, primary: region.groupId, at: GPUMotionClock.now()).y
        }
    }

    struct TransformState: Sendable {
        var current: GroupTransform
        var declared: GroupTransform
    }

    struct Capture: Sendable {
        let nodeID: UInt64
        let button: PointerButton
        let frame: Rect2D
        let space: UInt32
        let handler: (@Sendable (PointerEvent) -> Void)?
        let panZoom: PanZoomSpec?
        let clickCount: Int
        var last: Point2D
    }

    struct MagnifyCapture: Sendable {
        let nodeID: UInt64
        let handler: (@Sendable (MagnifyEvent) -> Void)?
        let panZoom: PanZoomSpec?
    }

    private struct Subscription {
        let source: any InvalidationSource
        let token: UInt64
    }

    private struct PassOutput {
        let scene: RenderScene
        let handlers: [UInt64: InteractionHandlers]
        let streams: [GPURingStream]
        let numericStreams: [GPUNumericStream]
        let richEditors: [RichTextPlacement]
        let textInputs: [String: TextInputSpec]
    }

    /// Serial layout thread with a 4 MB stack so deeply nested Swiftal view trees
    /// (including unoptimized Debug preview bundles) do not overflow GCD's 512 KB worker stack.
    private final class LayoutWorker: @unchecked Sendable {
        private let label: String
        private let lock = NSCondition()
        private var queue: [@Sendable () -> Void] = []
        private var stopped = false
        private var thread: Thread?
        private let activeThreadID = OSAllocatedUnfairLock<UInt64>(initialState: 0)

        init(label: String) {
            self.label = label
        }

        private static func currentThreadID() -> UInt64 {
            #if os(Windows)
            return UInt64(GetCurrentThreadId())
            #else
            var tid: UInt64 = 0
            pthread_threadid_np(nil, &tid)
            return tid
            #endif
        }

        var isCurrent: Bool {
            let id = activeThreadID.withLock { $0 }
            return id != 0 && id == Self.currentThreadID()
        }

        func async(_ work: @escaping @Sendable () -> Void) {
            lock.lock()
            guard !stopped else {
                lock.unlock()
                return
            }
            queue.append(work)
            if thread == nil {
                let workerThread = Thread { [weak self] in
                    self?.runLoop()
                }
                workerThread.name = label
                workerThread.qualityOfService = .userInteractive
                workerThread.stackSize = 4 * 1024 * 1024
                thread = workerThread
                workerThread.start()
            }
            lock.signal()
            lock.unlock()
        }

        func stop() {
            lock.lock()
            stopped = true
            lock.broadcast()
            lock.unlock()
        }

        private func runLoop() {
            activeThreadID.withLock { $0 = Self.currentThreadID() }
            defer { activeThreadID.withLock { $0 = 0 } }
            while true {
                lock.lock()
                while queue.isEmpty && !stopped {
                    lock.wait()
                }
                if queue.isEmpty && stopped {
                    lock.unlock()
                    return
                }
                let work = queue.removeFirst()
                lock.unlock()
                #if canImport(ObjectiveC)
                autoreleasepool(invoking: work)
                #else
                work()
                #endif
            }
        }
    }

    private let worker: LayoutWorker
    private let root: AnySwiftalView
    private let measurer: any TextMeasurer
    private let shared: OSAllocatedUnfairLock<Shared>

    // Confined to `worker`.
    private var revision: UInt64 = 0
    private var registeredStreamIDs: Set<UInt32> = []
    private var registeredNumericStreamIDs: Set<UInt32> = []
    private var subscriptions: [ObjectIdentifier: Subscription] = [:]

    public init<Root: SwiftalView>(
        root: Root,
        consumer: (any SwiftalSceneConsumer)? = nil,
        measurer: any TextMeasurer = PlatformTextMeasurer.shared,
        viewport: Size2D = Size2D(width: 800, height: 600),
        scale: Float = 2,
        clearColor: ColorRGBA = .ground
    ) {
        self.root = AnySwiftalView(root)
        self.measurer = measurer
        self.worker = LayoutWorker(label: Self.layoutQueueLabel)
        self.shared = OSAllocatedUnfairLock(initialState: Shared(
            viewport: viewport, scale: scale, clearColor: clearColor, consumer: consumer
        ))
    }

    /// Root built by a `@Sendable` closure that is re-run (off the main thread) on every pass.
    public convenience init<Root: SwiftalView>(
        consumer: (any SwiftalSceneConsumer)? = nil,
        measurer: any TextMeasurer = PlatformTextMeasurer.shared,
        viewport: Size2D = Size2D(width: 800, height: 600),
        scale: Float = 2,
        clearColor: ColorRGBA = .ground,
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) {
        self.init(root: ClosureView(make: content), consumer: consumer, measurer: measurer,
                  viewport: viewport, scale: scale, clearColor: clearColor)
    }

    deinit {
        for subscription in subscriptions.values {
            subscription.source.removeInvalidationObserver(subscription.token)
        }
        worker.stop()
    }

    // MARK: - Observable state

    /// Most recently published scene (async or sync pass).
    public var latestScene: RenderScene? {
        shared.withLock { $0.scene }
    }

    /// Number of completed layout passes (async + sync).
    public var layoutPassCount: Int {
        shared.withLock { $0.passCount }
    }

    public var viewport: Size2D {
        shared.withLock { $0.viewport }
    }

    /// Node currently receiving hover, if any.
    public var hoveredNodeID: UInt64? {
        shared.withLock { $0.hovered?.nodeID }
    }

    // MARK: - Configuration

    /// Replaces the consumer; streams are re-registered with it on the next pass.
    public func attach(consumer: (any SwiftalSceneConsumer)?) {
        shared.withLock { $0.consumer = consumer }
        worker.async { [self] in
            registeredStreamIDs.removeAll()
            registeredNumericStreamIDs.removeAll()
        }
        invalidate()
    }

    /// Updates the viewport (and optionally scale) and schedules a background pass when changed.
    public func setViewport(_ size: Size2D, scale: Float? = nil) {
        let changed = shared.withLock { state -> Bool in
            let nextScale = scale ?? state.scale
            guard state.viewport != size || state.scale != nextScale else { return false }
            state.viewport = size
            state.scale = nextScale
            return true
        }
        if changed { invalidate() }
    }

    public func setClearColor(_ color: ColorRGBA) {
        updateClearColor(color)
    }

    public func updateClearColor(_ color: ColorRGBA) {
        let changed = shared.withLock { state -> Bool in
            guard state.clearColor != color else { return false }
            state.clearColor = color
            return true
        }
        if changed { invalidate() }
    }

    // MARK: - Scheduling

    /// Coalesce related invalidations (e.g. viewport + signal changes). A pass already
    /// in flight may still publish. The last concurrent or nested batch schedules the refresh.
    public func withBatchedUpdates<Result>(_ updates: () throws -> Result) rethrows -> Result {
        shared.withLock { $0.batchDepth += 1 }
        defer {
            let refresh = shared.withLock { state in
                state.batchDepth -= 1
                guard state.batchDepth == 0, state.deferredInvalidation else { return false }
                state.deferredInvalidation = false
                return true
            }
            if refresh { invalidate() }
        }
        return try updates()
    }

    /// Schedules a background pass. Thread-safe; never blocks; coalesces with any pending / running pass.
    public func invalidate() {
        let shouldDispatch = shared.withLock { state -> Bool in
            if state.batchDepth > 0 {
                state.deferredInvalidation = true
                return false
            }
            switch state.phase {
            case .idle:
                state.phase = .scheduled
                return true
            case .running:
                state.phase = .runningDirty
                return false
            case .scheduled, .runningDirty:
                return false
            }
        }
        if shouldDispatch {
            worker.async { [self] in drain() }
        }
    }

    /// Suspends until every pass scheduled so far (including coalesced follow-ups) has been published.
    public func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            worker.async { continuation.resume() }
        }
    }

    /// Runs one pass synchronously and returns its scene (also published to the consumer).
    ///
    /// The pass still executes on the layout queue — the caller blocks until it finishes — so `body`
    /// never runs on the main thread, and sync passes serialise with background ones.
    /// Non-`nil` arguments update the engine's configuration for subsequent passes.
    public func buildSceneSync(viewport: Size2D? = nil, scale: Float? = nil, clearColor: ColorRGBA? = nil) -> RenderScene {
        shared.withLock { state in
            if let viewport { state.viewport = viewport }
            if let scale { state.scale = scale }
            if let clearColor { state.clearColor = clearColor }
        }
        if worker.isCurrent {
            return passAndPublish()
        }
        let result = OSAllocatedUnfairLock<RenderScene?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        worker.async { [self] in
            let scene = passAndPublish()
            result.withLock { $0 = scene }
            done.signal()
        }
        done.wait()
        return result.withLock { $0! }
    }

    private func drain() {
        shared.withLock { $0.phase = .running }
        while true {
            _ = passAndPublish()
            let again = shared.withLock { state -> Bool in
                if state.phase == .runningDirty {
                    state.phase = .running
                    return true
                }
                state.phase = .idle
                return false
            }
            if !again { return }
        }
    }

    // MARK: - Pass (layout queue only)

    private func passAndPublish() -> RenderScene {
        precondition(worker.isCurrent, "SwiftalEngine pass must run on \(Self.layoutQueueLabel)")
        let (viewport, scale, clearColor, editing) = shared.withLock {
            ($0.viewport, $0.scale, $0.clearColor, $0.editingTextInputID)
        }
        let output = runPass(viewport: viewport, scale: scale, clearColor: clearColor, editing: editing)
        let scene = output.scene
        let publish = shared.withLock { state in
            let oldOffset = state.currentOffset
            state.scene = scene
            for region in scene.effectiveScrollRegions {
                if let value = state.scrollOffsets[region.id] { state.scrollOffsets[region.id] = region.clamp(value) }
            }
            state.scroll = state.scroll?.clamped(to: scene.scrollOverflow)
            var transforms = [(String, GroupTransform)]()
            for region in scene.transformRegions {
                if let existing = state.transforms[region.id], existing.declared == region.declared {
                    if existing.current != region.declared { transforms.append((region.id, existing.current)) }
                } else {
                    state.transforms[region.id] = TransformState(current: region.declared, declared: region.declared)
                }
            }
            let now = GPUMotionClock.now()
            var cameras = [(String, Camera3D)](), placements = [(String, Transform3D)]()
            if scene.has3D || !state.spatial.isEmpty {
                state.spatial.reconcile(with: scene, at: now)
                // Re-send settled overrides so a newly attached consumer starts from the same 3D state.
                for (id, o) in state.spatial.cameras where state.spatial.cameraTransitions[id] == nil {
                    cameras.append((id, o.value))
                }
                for (id, o) in state.spatial.transforms where state.spatial.transforms3DTransitions[id] == nil {
                    placements.append((id, o.value))
                }
            }
            if let id = state.focusedID, !scene.accessibilityNodes.contains(where: { $0.focusID == id && $0.isEnabled }) {
                state.focusedID = nil
            }
            if let id = state.editingTextInputID, !scene.textInputRegions.contains(where: { $0.id == id }) {
                state.editingTextInputID = nil
            }
            state.touchRouter.detachMissing(from: output.handlers)
            state.handlers = output.handlers
            state.textInputs = output.textInputs
            state.richEditors = output.richEditors
            state.passCount += 1
            let primary = scene.primaryScrollRegion
            let offsets = scene.effectiveScrollRegions.compactMap { region -> (ScrollRegionInfo, Point2D)? in
                guard region.groupId != primary?.groupId || state.scroll == nil,
                      let value = state.scrollOffsets[region.id], value != .zero else { return nil }
                return (region, value)
            }
            let newOffset = state.currentOffset
            return (consumer: state.consumer, callback: oldOffset == newOffset ? nil : state.onScrollChange,
                    offset: newOffset, offsets: offsets, transforms: transforms, transition: state.scroll,
                    focus: state.focusedID, observer: state.onScenePublished, geometry: state.onGeometryChange,
                    cameras: cameras, placements: placements)
        }
        if let consumer = publish.consumer {
            for stream in output.streams where registeredStreamIDs.insert(stream.id).inserted {
                consumer.registerStream(stream)
            }
            for stream in output.numericStreams where registeredNumericStreamIDs.insert(stream.id).inserted {
                consumer.registerNumericStream(stream)
            }
            consumer.submit(scene: scene)
            if let focus = publish.focus { consumer.setFocus(id: focus) }
            if let transition = publish.transition { consumer.playScrollTransition(transition) }
            for (region, value) in publish.offsets {
                consumer.setScrollOffset(value, forRegion: region.id)
                if region.groupId == scene.primaryScrollRegion?.groupId { consumer.setScrollOffsetY(value.y) }
            }
            for (id, transform) in publish.transforms { consumer.setTransform(transform, forGroup: id) }
            for (id, camera) in publish.cameras { consumer.setCamera3D(camera, forViewport: id) }
            for (id, placement) in publish.placements { consumer.setSpatialTransform(placement, forLayer: id) }
        }
        publish.callback?(publish.offset)
        publish.observer?(scene)
        publish.geometry?()
        return scene
    }

    private func runPass(viewport: Size2D, scale: Float, clearColor: ColorRGBA, editing: String?) -> PassOutput {
        let signpost = SwiftalSignpost.begin("Layout")
        defer { SwiftalSignpost.end("Layout", signpost) }
        let start = DispatchTime.now().uptimeNanoseconds
        let emitter = Emitter()
        emitter.editingTextInputID = editing
        let recorder = DependencyRecorder { [unowned self] source in subscribe(source) }

        DependencyTracking.$recorder.withValue(recorder) {
            var nodes: [LayoutNode] = []
            resolveView(root, ResolveContext(measurer: measurer), into: &nodes)
            let rootNode: LayoutNode? = switch nodes.count {
            case 0: nil
            case 1: nodes[0]
            default: ZStackNode(id: Identity.mix(Identity.root, NodeTag.implicitGroup.rawValue), alignment: .topLeading, children: nodes)
            }
            guard let rootNode else { return }
            var size = rootNode.measure(ProposedSize(viewport))
            if !size.width.isFinite { size.width = viewport.width }
            if !size.height.isFinite { size.height = viewport.height }
            rootNode.place(in: Rect2D(origin: .zero, size: size))
            rootNode.emit(emitter)
        }
        emitter.finalizeZOrder()
        pruneSubscriptions(keeping: recorder.sources)
        // Menus and text inputs need the host; route their AX press / Return activation through the engine.
        var textInputs = [String: TextInputSpec]()
        for handlers in emitter.handlers.values {
            if let spec = handlers.textInput { textInputs[spec.id] = spec }
        }
        for index in emitter.accessibilityNodes.indices {
            let nodeID = emitter.accessibilityNodes[index].id
            guard let handlers = emitter.handlers[nodeID], handlers.menu != nil || handlers.textInput != nil else { continue }
            emitter.accessibilityNodes[index].pressAction = { [weak self] in _ = self?.activate(nodeID: nodeID) }
        }

        revision &+= 1
        let elapsedUs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
        var scene = RenderScene(
            viewport: viewport,
            scale: scale,
            clearColor: clearColor,
            primitives: emitter.primitives,
            textRuns: emitter.textRuns,
            hitRegions: emitter.hitRegions,
            revision: revision,
            layoutDurationUs: elapsedUs,
            accessibilityNodes: emitter.accessibilityNodes,
            scrollViewport: emitter.scrollViewport,
            scrollContentHeight: emitter.scrollContentHeight,
            scrollRegions: emitter.scrollRegions,
            transformRegions: emitter.transformRegions,
            textInputRegions: emitter.textInputRegions,
            viewports3D: emitter.viewports3D,
            spatialLayers: emitter.spatialLayers,
            meshes3D: emitter.meshes3D,
            particleAttraction: emitter.particleAttraction,
            numericTextSlots: emitter.numericTextSlots
        )
        scene.particleMorphs = emitter.particleMorphs
        return PassOutput(scene: scene, handlers: emitter.handlers, streams: emitter.streams,
                          numericStreams: emitter.numericStreams,
                          richEditors: emitter.richEditors, textInputs: textInputs)
    }

    /// Subscribes on first read, so a write racing the rest of the pass still marks it dirty.
    private func subscribe(_ source: any InvalidationSource) {
        let key = ObjectIdentifier(source)
        guard subscriptions[key] == nil else { return }
        let token = source.addInvalidationObserver { [weak self] in self?.invalidate() }
        subscriptions[key] = Subscription(source: source, token: token)
    }

    private func pruneSubscriptions(keeping live: [ObjectIdentifier: any InvalidationSource]) {
        for (key, subscription) in subscriptions where live[key] == nil {
            subscription.source.removeInvalidationObserver(subscription.token)
            subscriptions[key] = nil
        }
    }

    // MARK: - Scrolling
    //
    // Interaction entry points are thread-safe and invoke view callbacks synchronously on the calling
    // thread. `SwiftalHostView` / `SwiftalMetalView` call them from AppKit event handlers, so every tap,
    // pointer, drag, scroll, magnify, key, slider, toggle, picker and text callback runs on the main thread.

    /// Primary-region vertical offset (legacy single-ScrollView API).
    public var scrollOffsetY: Float { shared.withLock { $0.currentOffset } }
    public var scrollContentHeight: Float { latestScene?.scrollContentHeight ?? 0 }
    public var scrollViewportHeight: Float { latestScene?.scrollViewport.height ?? 0 }
    public var scrollOverflow: Float { latestScene?.scrollOverflow ?? 0 }
    /// Primary-region vertical offset changes (legacy).
    public var onScrollChange: (@Sendable (Float) -> Void)? {
        get { shared.withLock { $0.onScrollChange } }
        set { shared.withLock { $0.onScrollChange = newValue } }
    }
    /// Any region's offset change `(region id, offset)`.
    public var onScrollRegionChange: (@Sendable (String, Point2D) -> Void)? {
        get { shared.withLock { $0.onScrollRegionChange } }
        set { shared.withLock { $0.onScrollRegionChange = newValue } }
    }
    /// Runtime transform changes `(group id, transform)` (pan / zoom, programmatic or interactive).
    public var onTransformChange: (@Sendable (String, GroupTransform) -> Void)? {
        get { shared.withLock { $0.onTransformChange } }
        set { shared.withLock { $0.onTransformChange = newValue } }
    }
    /// Called on the layout queue after every published scene.
    /// Host-internal geometry observer (`SwiftalHostView` keeps its native text editor aligned).
    package var richEditors: [RichTextPlacement] { shared.withLock { $0.richEditors } }

    package var onGeometryChange: (@Sendable () -> Void)? {
        get { shared.withLock { $0.onGeometryChange } }
        set { shared.withLock { $0.onGeometryChange = newValue } }
    }

    public var onScenePublished: (@Sendable (RenderScene) -> Void)? {
        get { shared.withLock { $0.onScenePublished } }
        set { shared.withLock { $0.onScenePublished = newValue } }
    }

    public var scrollRegions: [ScrollRegionInfo] { latestScene?.scrollRegions ?? [] }

    public func scrollOffset(forRegion id: String) -> Point2D {
        shared.withLock { state in
            guard let scene = state.scene, let region = scene.effectiveScrollRegions.first(where: { $0.id == id }) else {
                return state.scrollOffsets[id] ?? .zero
            }
            return state.offset(of: region, primary: scene.primaryScrollRegion?.groupId, at: GPUMotionClock.now())
        }
    }

    #if os(Windows)
    // Keep camera, mesh, scroll and projection state on the same revision and clock tick.
    package func windowsFrame() -> (RenderScene, [SpaceTransform], [ResolvedMesh3D])? {
        shared.withLock { state in
            guard let scene = state.scene else { return nil }
            let time = GPUMotionClock.now()
            let spaces = state.spaces(at: time)
            return (scene, spaces, state.spatial.meshes(for: scene, spaces: spaces, at: time))
        }
    }
    #endif

    /// Current content → view mapping of every coordinate space (index = group id).
    public func currentSpaces() -> [SpaceTransform] { shared.withLock { $0.spaces() } }

    /// View-space rect of `frame` (content coordinates of `group`), clipped by its space.
    public func viewRect(for frame: Rect2D, group: UInt32) -> Rect2D {
        let spaces = currentSpaces()
        return (Int(group) < spaces.count ? spaces[Int(group)] : .identity).visible(frame)
    }

    public func playScrollTransition(_ transition: ScrollTransition) {
        let (consumer, bounded) = shared.withLock { state in
            let bounded = transition.clamped(to: state.scene?.scrollOverflow ?? 0)
            state.scroll = bounded
            if let id = state.scene?.primaryScrollRegion?.id { state.scrollOffsets[id, default: .zero].y = bounded.to }
            return (state.consumer, bounded)
        }
        consumer?.playScrollTransition(bounded)
    }

    public func scrollBy(deltaY: Float) {
        guard let id = primaryRegionID else { return }
        updateScroll(id) { Point2D(x: $0.x, y: $0.y + deltaY) }
    }

    public func setScrollOffsetY(_ offset: Float) {
        guard let id = primaryRegionID else { return }
        updateScroll(id) { Point2D(x: $0.x, y: offset) }
    }

    /// Sets a region's offset (clamped). Zero layout passes.
    public func setScrollOffset(_ offset: Point2D, forRegion id: String) { updateScroll(id) { _ in offset } }

    public func scrollBy(deltaX: Float = 0, deltaY: Float = 0, forRegion id: String) {
        updateScroll(id) { Point2D(x: $0.x + deltaX, y: $0.y + deltaY) }
    }

    private var primaryRegionID: String? { shared.withLock { $0.scene?.primaryScrollRegion?.id } }

    @discardableResult
    private func updateScroll(_ id: String, _ update: (Point2D) -> Point2D) -> Bool {
        let result = shared.withLockUnchecked { state -> (consumer: (any SwiftalSceneConsumer)?, legacy: (@Sendable (Float) -> Void)?,
                                                 region: (@Sendable (String, Point2D) -> Void)?, value: Point2D,
                                                 primary: Bool, changed: Bool,
                                                 geometry: (@Sendable () -> Void)?) in
            let scene = state.scene
            let primary = scene?.primaryScrollRegion
            guard let region = scene?.effectiveScrollRegions.first(where: { $0.id == id }) else {
                // Unknown (not yet laid out) region: remember the request; it is clamped on the next pass.
                state.scrollOffsets[id] = update(state.scrollOffsets[id] ?? .zero)
                return (nil, nil, nil, .zero, false, false, nil)
            }
            let current = state.offset(of: region, primary: primary?.groupId, at: GPUMotionClock.now())
            let value = region.clamp(update(current))
            let isPrimary = region.groupId == primary?.groupId
            if isPrimary { state.scroll = nil }
            state.scrollOffsets[id] = value
            let changed = value != current
            return (state.consumer, changed && isPrimary && value.y != current.y ? state.onScrollChange : nil,
                    changed ? state.onScrollRegionChange : nil, value, isPrimary, changed,
                    changed ? state.onGeometryChange : nil)
        }
        result.consumer?.setScrollOffset(result.value, forRegion: id)
        if result.primary { result.consumer?.setScrollOffsetY(result.value.y) }
        result.legacy?(result.value.y)
        result.region?(id, result.value)
        result.geometry?()
        return result.changed
    }

    // MARK: - Transforms

    public func transform(forGroup id: String) -> GroupTransform? {
        shared.withLock { state in
            state.transforms[id]?.current ?? state.scene?.transformRegions.first { $0.id == id }?.declared
        }
    }

    /// Pans / zooms a `TransformGroup` (or `PrimitiveEmitter.transformed` scope) on the GPU. Zero layout passes.
    public func setTransform(_ transform: GroupTransform, forGroup id: String) {
        let (consumer, callback, changed) = shared.withLock { state in
            let declared = state.transforms[id]?.declared
                ?? state.scene?.transformRegions.first { $0.id == id }?.declared ?? .identity
            let changed = state.transforms[id]?.current != transform
            state.transforms[id] = TransformState(current: transform, declared: declared)
            return (state.consumer, state.onTransformChange, changed ? state.onGeometryChange : nil)
        }
        consumer?.setTransform(transform, forGroup: id)
        if let geometry = changed {
            callback?(id, transform)
            geometry()
        }
    }

    private func panZoom(_ spec: PanZoomSpec, pan delta: Point2D = .zero, zoom magnification: Float = 0,
                         around location: Point2D = .zero) {
        let next: GroupTransform? = shared.withLock { state in
            guard let scene = state.scene, let region = scene.transformRegions.first(where: { $0.id == spec.id }) else {
                return nil
            }
            let spaces = state.spaces()
            let parent = Int(region.parentGroup) < spaces.count ? spaces[Int(region.parentGroup)] : .identity
            var t = state.transforms[spec.id]?.current ?? region.declared
            t.offset.x += delta.x / parent.scale
            t.offset.y += delta.y / parent.scale
            if magnification != 0 {
                let k = t.scale
                let k2 = min(spec.maxScale, max(spec.minScale, k * (1 + magnification)))
                let o = region.frame.origin
                let p = parent.toContent(location)
                let b = Point2D(x: o.x * (1 - k) + t.offset.x, y: o.y * (1 - k) + t.offset.y)
                let c = Point2D(x: (p.x - b.x) / k, y: (p.y - b.y) / k)
                t.scale = k2
                t.offset = Point2D(x: p.x - c.x * k2 - o.x * (1 - k2), y: p.y - c.y * k2 - o.y * (1 - k2))
            }
            return t
        }
        if let next { setTransform(next, forGroup: spec.id) }
    }

    // MARK: - 3D cameras & surfaces
    //
    // Every call below updates the engine's hit-testing state and forwards to the consumer. None of them runs
    // a layout pass or submits a scene: the renderer re-projects the retained geometry on the GPU.

    /// Current camera of `Viewport3D(id:)` (runtime override, running flight, or the declared camera).
    public func camera(forViewport id: String) -> Camera3D? {
        let time = GPUMotionClock.now()
        return shared.withLock { state in
            if let vp = state.scene?.viewports3D.first(where: { $0.id == id }) {
                return state.spatial.camera(id: id, declared: vp.camera, at: time)
            }
            return state.spatial.cameras[id]?.value
        }
    }

    /// Current placement of `Surface3D(id:)` / `Scene3D(id:)`.
    public func spatialTransform(forLayer id: String) -> Transform3D? {
        let time = GPUMotionClock.now()
        return shared.withLock { state in
            guard let declared = state.scene?.declaredTransform3D(id: id) else { return state.spatial.transforms[id]?.value }
            return state.spatial.transform(id: id, declared: declared, at: time)
        }
    }

    /// Replaces the camera of `Viewport3D(id:)`. Zero layout passes.
    public func setCamera3D(_ camera: Camera3D, forViewport id: String) {
        let (consumer, geometry) = shared.withLock { state in
            let declared = state.scene?.viewports3D.first { $0.id == id }?.camera
            state.spatial.setCamera(camera, id: id, declared: declared)
            state.spatialGenerations["camera:" + id, default: 0] &+= 1
            return (state.consumer, state.onGeometryChange)
        }
        consumer?.setCamera3D(camera, forViewport: id)
        geometry?()
    }

    /// Flies a viewport camera on the GPU timeline; `completion` runs on the main actor at the end unless a
    /// newer camera request for the same viewport supersedes it. Zero layout passes.
    public func playCameraTransition(_ transition: CameraTransition,
                                     completion: (@MainActor @Sendable () -> Void)? = nil) {
        let key = "camera:" + transition.viewportID
        let (consumer, geometry, generation) = shared.withLock { state in
            let declared = state.scene?.viewports3D.first { $0.id == transition.viewportID }?.camera
            state.spatial.play(transition, declared: declared)
            state.spatialGenerations[key, default: 0] &+= 1
            return (state.consumer, state.onGeometryChange, state.spatialGenerations[key] ?? 0)
        }
        consumer?.playCameraTransition(transition, completion: nil)
        geometry?()
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self] in
            self?.shared.withLock { $0.spatialGenerations[key] == generation } == true
        }
    }

    /// Places `Surface3D(id:)` / `Scene3D(id:)`. Zero layout passes.
    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {
        let (consumer, geometry) = shared.withLock { state in
            let declared = state.scene?.declaredTransform3D(id: id)
            state.spatial.setTransform(transform, id: id, declared: declared)
            state.spatialGenerations["layer:" + id, default: 0] &+= 1
            return (state.consumer, state.onGeometryChange)
        }
        consumer?.setSpatialTransform(transform, forLayer: id)
        geometry?()
    }

    /// Flies `Surface3D(id:)` / `Scene3D(id:)` on the GPU timeline. Zero layout passes.
    public func playSpatialTransition(_ transition: SpatialTransition,
                                      completion: (@MainActor @Sendable () -> Void)? = nil) {
        let key = "layer:" + transition.id
        let (consumer, geometry, generation) = shared.withLock { state in
            let declared = state.scene?.declaredTransform3D(id: transition.id)
            state.spatial.play(transition, declared: declared)
            state.spatialGenerations[key, default: 0] &+= 1
            return (state.consumer, state.onGeometryChange, state.spatialGenerations[key] ?? 0)
        }
        consumer?.playSpatialTransition(transition, completion: nil)
        geometry?()
        scheduleSpatialCompletion(completion, end: transition.timeline.end) { [weak self] in
            self?.shared.withLock { $0.spatialGenerations[key] == generation } == true
        }
    }

    /// Shades the meshes of `Viewport3D(id:)` by depth (rendering only).
    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {
        let consumer = shared.withLock { state in
            state.spatial.debugDepth[id] = enabled
            return state.consumer
        }
        consumer?.setDebugDepthBuffer(enabled, forViewport: id)
    }

    /// World ray under a view point for `Viewport3D(id:)` (nil when the viewport is unknown).
    public func ray(at point: Point2D, inViewport id: String) -> Ray3D? {
        let time = GPUMotionClock.now()
        return shared.withLock { state -> Ray3D? in
            guard let scene = state.scene, let vp = scene.viewports3D.first(where: { $0.id == id }) else { return nil }
            let spaces = state.spaces(at: time)
            let base = Int(vp.parentGroup) < spaces.count ? spaces[Int(vp.parentGroup)] : .identity
            let frame = base.toFlat(vp.frame)
            let camera = state.spatial.camera(id: id, declared: vp.camera, at: time)
            return camera.unprojectRay(screenPoint: Point2D(x: point.x - frame.x, y: point.y - frame.y),
                                       viewport: frame.size)
        }
    }

    // MARK: - Focus

    public var focusedID: String? { shared.withLock { $0.focusedID } }

    private var focusedNode: AccessibilityNode? {
        shared.withLock { state in
            guard let id = state.focusedID else { return nil }
            return state.scene?.accessibilityNodes.first { $0.focusID == id && $0.isEnabled }
        }
    }

    public func setFocus(id: String?) {
        let (consumer, scene) = shared.withLock { state in
            state.focusedID = id.flatMap { key in
                state.scene?.accessibilityNodes.contains { $0.focusID == key && $0.isEnabled } == true ? key : nil
            }
            return (state.consumer, state.scene)
        }
        if let node = focusedNode, node.scrollGroup > 0, let scene,
           let region = scene.effectiveScrollRegions.first(where: { UInt32($0.groupId) == node.scrollGroup }) {
            // Scroll the innermost region just enough to reveal the node.
            let visible = region.viewport.intersected(with: region.clipRect)
            let current = scrollOffset(forRegion: region.id)
            func reveal(_ minEdge: Float, _ maxEdge: Float, _ vMin: Float, _ vMax: Float, _ value: Float) -> Float {
                min(minEdge - vMin, max(maxEdge - vMax, value))
            }
            let target = Point2D(
                x: region.axes.contains(.horizontal)
                    ? reveal(node.frame.minX, node.frame.maxX, visible.minX, visible.maxX, current.x) : current.x,
                y: region.axes.contains(.vertical)
                    ? reveal(node.frame.minY, node.frame.maxY, visible.minY, visible.maxY, current.y) : current.y)
            setScrollOffset(target, forRegion: region.id)
        }
        consumer?.setFocus(id: focusedID)
    }

    @discardableResult
    public func moveFocus(backwards: Bool = false) -> Bool {
        guard let ids = latestScene?.accessibilityNodes.compactMap({ $0.isEnabled ? $0.focusID : nil }),
              !ids.isEmpty else { return false }
        let current = focusedID.flatMap { ids.firstIndex(of: $0) } ?? (backwards ? 0 : -1)
        setFocus(id: ids[(current + (backwards ? -1 : 1) + ids.count) % ids.count])
        return true
    }

    public func activateFocus() -> Bool {
        guard let press = focusedNode?.pressAction else { return false }
        press()
        return true
    }

    public func adjustFocus(_ delta: Int) -> Bool {
        guard let adjust = focusedNode?.adjustAction else { return false }
        adjust(delta)
        return true
    }

    // MARK: - Hit testing

    private struct Snapshot {
        let scene: RenderScene
        let handlers: [UInt64: InteractionHandlers]
        let spaces: [SpaceTransform]
    }

    private func snapshot() -> Snapshot? {
        shared.withLock { state in
            state.scene.map { Snapshot(scene: $0, handlers: state.handlers, spaces: state.spaces()) }
        }
    }

    /// Topmost hit region under `point` (view coordinates) with every scroll / transform group applied.
    public func hitRegion(at point: Point2D) -> HitRegion? {
        guard let snap = snapshot() else { return nil }
        return snap.scene.hitRegion(at: point, spaces: snap.spaces)
    }

    /// Routes a tap through the topmost hit region (zIndex, paint order, clip, scroll / transform groups)
    /// to its tap handler, `PickerButton` menu, or `TextField` editor. Returns `false` when nothing
    /// actionable is hit. Thread-safe; handlers run synchronously on the calling thread.
    @discardableResult
    public func handleTap(at point: Point2D) -> Bool {
        guard let snap = snapshot(), let region = snap.scene.hitRegion(at: point, spaces: snap.spaces) else { return false }
        return activate(nodeID: region.nodeID)
    }

    /// Performs the primary action of `nodeID`: present its menu, begin text editing, or call its tap handler.
    @discardableResult
    public func activate(nodeID: UInt64) -> Bool {
        guard let snap = snapshot(), let handlers = snap.handlers[nodeID] else { return false }
        if let menu = handlers.menu {
            guard let present = shared.withLock({ $0.onPresentMenu }),
                  let region = snap.scene.hitRegions.first(where: { $0.nodeID == nodeID }) else { return false }
            let space = Int(region.scrollGroup) < snap.spaces.count ? snap.spaces[Int(region.scrollGroup)] : .identity
            present(MenuRequest(nodeID: nodeID, frame: space.toView(region.frame), options: menu.options,
                                selectedIndex: menu.selectedIndex, onSelect: menu.onSelect))
            return true
        }
        if let input = handlers.textInput { return beginTextEditing(id: input.id) }
        guard let tap = handlers.tap else { return false }
        tap()
        return true
    }

    /// Updates hover state for a pointer position (`nil` = pointer left). Only the topmost hit region
    /// is considered; enter / exit callbacks fire on the calling thread. Returns whether a hover target is active.
    @discardableResult
    public func handleHover(at point: Point2D?) -> Bool {
        let snap = snapshot()
        let target: Hovered? = if let point, let snap, let region = snap.scene.hitRegion(at: point, spaces: snap.spaces),
                                  let handler = snap.handlers[region.nodeID]?.hover {
            Hovered(nodeID: region.nodeID, handler: handler)
        } else {
            nil
        }
        let previous = shared.withLock { state -> Hovered?? in
            guard state.hovered?.nodeID != target?.nodeID else { return .none }
            let previous = state.hovered
            state.hovered = target
            return .some(previous)
        }
        if case .some(let exited) = previous {
            exited?.handler(false)
            target?.handler(true)
        }
        return target != nil
    }

    // MARK: - Multi-touch capture

    /// Routes one batch of changed contacts. Returns the IDs consumed by touch
    /// handlers so a host can send unclaimed input to its ordinary controls.
    /// Handlers run synchronously on the calling thread, outside the engine lock.
    @discardableResult
    public func handleTouches(_ events: [TouchEvent]) -> Set<UInt64> {
        guard !events.isEmpty else { return [] }
        while true {
            let (retired, batches) = shared.withLock { state -> (Bool, [UInt64: TouchRouter.Batch]) in
                let cancelled = state.touchRouter.takeCancellations()
                if !cancelled.isEmpty { return (true, cancelled) }
                guard let scene = state.scene else { return (false, [:]) }
                let spaces = state.spaces()
                return (false, state.touchRouter.route(events, scene: scene, spaces: spaces, handlers: state.handlers))
            }
            // Finish the old gesture before acquiring new contacts. A cancellation
            // callback can itself change the scene or call cancelTouches().
            for batch in batches.values { batch.handler(batch.events) }
            if !retired { return Set(batches.values.flatMap { $0.events.map(\.id) }) }
        }
    }

    /// End all active contacts, for example when a custom host leaves its window.
    public func cancelTouches() {
        cancelTouches(detachedOnly: false)
    }

    package func cancelTouches(detachedOnly: Bool) {
        let batches = shared.withLock { state in
            if !detachedOnly { state.touchRouter.detachMissing(from: [:]) }
            return state.touchRouter.takeCancellations()
        }
        for batch in batches.values { batch.handler(batch.events) }
    }

    // MARK: - Pointer capture

    /// Node currently capturing the pointer (between `.began` and `.ended`), if any.
    public var capturedNodeID: UInt64? { shared.withLock { $0.capture?.nodeID } }

    /// Cursor of the captured node (e.g. `.closedHand` while panning), if a press is captured.
    public var capturedCursor: PointerCursor? {
        shared.withLock { state in
            guard let capture = state.capture else { return nil }
            if capture.panZoom != nil { return .closedHand }
            return state.scene?.hitRegions.first { $0.nodeID == capture.nodeID }?.cursor
        }
    }

    /// Routes a raw pointer event (view coordinates). `.began` hit-tests the topmost pressable region and,
    /// when it has `.onPointer` / `.onDrag` (or is an interactive `TransformGroup`), captures it; later
    /// phases go to the captured node wherever the pointer is. Returns whether a captured node handled it.
    @discardableResult
    public func handlePointer(_ event: PointerEvent) -> Bool {
        if event.phase == .began {
            guard let snap = snapshot() else { return false }
            let region = snap.scene.hitRegion(at: event.location, spaces: snap.spaces) { region in
                guard let h = snap.handlers[region.nodeID] else { return false }
                return event.button == .left ? h.takesPress : (h.pointer != nil || h.rightClick != nil)
            }
            guard let region, let handlers = snap.handlers[region.nodeID],
                  handlers.pointer != nil || (handlers.panZoom != nil && event.button == .left) else {
                shared.withLock { $0.capture = nil }
                return false
            }
            shared.withLock { state in
                state.capture = Capture(nodeID: region.nodeID, button: event.button, frame: region.frame,
                                        space: region.scrollGroup, handler: handlers.pointer,
                                        panZoom: handlers.pointer == nil ? handlers.panZoom : nil,
                                        clickCount: event.clickCount, last: event.location)
            }
        }
        let routed = shared.withLock { state -> (Capture, Point2D, SpaceTransform)? in
            guard var capture = state.capture, capture.button == event.button || event.phase == .cancelled else {
                return nil
            }
            let delta = Point2D(x: event.location.x - capture.last.x, y: event.location.y - capture.last.y)
            capture.last = event.location
            state.capture = event.phase == .ended || event.phase == .cancelled ? nil : capture
            let spaces = state.spaces()
            let space = Int(capture.space) < spaces.count ? spaces[Int(capture.space)] : .identity
            return (capture, delta, space)
        }
        guard let (capture, delta, space) = routed else { return false }
        if let spec = capture.panZoom {
            if event.phase == .changed { panZoom(spec, pan: delta) }
            return true
        }
        let content = space.toContent(event.location)
        var routedEvent = event
        routedEvent.localLocation = Point2D(x: content.x - capture.frame.x, y: content.y - capture.frame.y)
        routedEvent.delta = event.phase == .began ? .zero : delta
        routedEvent.nodeSize = capture.frame.size
        routedEvent.clickCount = event.phase == .began ? event.clickCount : capture.clickCount
        capture.handler?(routedEvent)
        return true
    }

    /// Secondary click: the topmost pressable region's `.onRightClick` handler (view-space point).
    @discardableResult
    public func handleRightClick(at point: Point2D, modifiers: KeyModifiers = []) -> Bool {
        guard let snap = snapshot(), let region = snap.scene.hitRegion(at: point, spaces: snap.spaces, where: { region in
            guard let h = snap.handlers[region.nodeID] else { return false }
            return h.takesPress || h.rightClick != nil
        }), let handler = snap.handlers[region.nodeID]?.rightClick else { return false }
        handler(point, modifiers)
        return true
    }

    // MARK: - Wheel & magnify

    /// Routes a two-axis scroll: an `.onScroll` / interactive `TransformGroup` nested inside (or outside
    /// any) scroll region wins; otherwise the innermost `ScrollView` under the pointer that can still move
    /// in the scroll direction (scroll chaining to enclosing regions). Returns whether it was consumed.
    @discardableResult
    public func handleScroll(_ event: ScrollEvent) -> Bool {
        guard let snap = snapshot() else { return false }
        let point = event.location
        let containing = snap.scene.effectiveScrollRegions.filter { region in
            let id = Int(region.groupId)
            return id < snap.spaces.count && snap.spaces[id].clip.contains(point)
                && region.maxOffset != .zero
        }.sorted { ($0.zIndex, $0.groupId) > ($1.zIndex, $1.groupId) }
        let offsets = containing.map { scrollOffset(forRegion: $0.id) }
        var target: ScrollRegionInfo?
        var delta = Point2D.zero
        for (region, offset) in zip(containing, offsets) {
            var dx = -event.deltaX, dy = -event.deltaY
            if region.axes == .horizontal && abs(dx) < abs(dy) { (dx, dy) = (dy, 0) }
            let limit = region.maxOffset
            let canX = region.axes.contains(.horizontal) && ((dx > 0 && offset.x < limit.x) || (dx < 0 && offset.x > 0))
            let canY = region.axes.contains(.vertical) && ((dy > 0 && offset.y < limit.y) || (dy < 0 && offset.y > 0))
            if canX || canY {
                target = region
                delta = Point2D(x: canX ? dx : 0, y: canY ? dy : 0)
                break
            }
        }
        let innermost = target ?? containing.first
        let custom = snap.scene.hitRegion(at: point, spaces: snap.spaces) { region in
            guard let h = snap.handlers[region.nodeID], h.scroll != nil || h.panZoom != nil else { return false }
            guard let innermost else { return true }
            return snap.scene.spaceChain(region.scrollGroup).contains(innermost.groupId)
        }
        if let custom, let handlers = snap.handlers[custom.nodeID] {
            if let scroll = handlers.scroll {
                scroll(event)
            } else if let spec = handlers.panZoom {
                if event.modifiers.contains(.command) {
                    panZoom(spec, zoom: event.deltaY * 0.005, around: point)
                } else {
                    panZoom(spec, pan: Point2D(x: event.deltaX, y: event.deltaY))
                }
            }
            return true
        }
        guard let target else { return innermost != nil }
        updateScroll(target.id) { Point2D(x: $0.x + delta.x, y: $0.y + delta.y) }
        return true
    }

    /// Routes a pinch to the topmost `.onMagnify` / interactive `TransformGroup` (captured until `.ended`).
    @discardableResult
    public func handleMagnify(_ event: MagnifyEvent) -> Bool {
        var target = shared.withLock { $0.magnify }
        if event.phase == .began || target == nil {
            guard let snap = snapshot(), let region = snap.scene.hitRegion(at: event.location, spaces: snap.spaces, where: {
                snap.handlers[$0.nodeID]?.magnify != nil || snap.handlers[$0.nodeID]?.panZoom != nil
            }), let handlers = snap.handlers[region.nodeID] else { return false }
            target = MagnifyCapture(nodeID: region.nodeID, handler: handlers.magnify,
                                    panZoom: handlers.magnify == nil ? handlers.panZoom : nil)
        }
        guard let target else { return false }
        shared.withLock { $0.magnify = event.phase == .ended || event.phase == .cancelled ? nil : target }
        if let handler = target.handler {
            handler(event)
        } else if let spec = target.panZoom {
            panZoom(spec, zoom: event.magnification, around: event.location)
        }
        return true
    }

    // MARK: - Menus

    /// Presents `PickerButton` menus (host installs an `NSMenu` presenter). Called on the tapping thread.
    public var onPresentMenu: (@Sendable (MenuRequest) -> Void)? {
        get { shared.withLock { $0.onPresentMenu } }
        set { shared.withLock { $0.onPresentMenu = newValue } }
    }

    // MARK: - Text input portal

    /// `TextField` / `TextArea` currently edited through the host's native field editor.
    public var editingTextInputID: String? { shared.withLock { $0.editingTextInputID } }

    /// Host hook: show a native editor for the region (main thread when driven by the host).
    public var onBeginTextEditing: (@Sendable (TextInputRegion) -> Void)? {
        get { shared.withLock { $0.onBeginTextEditing } }
        set { shared.withLock { $0.onBeginTextEditing = newValue } }
    }

    /// Host hook: tear down the native editor for the region id.
    public var onEndTextEditing: (@Sendable (String) -> Void)? {
        get { shared.withLock { $0.onEndTextEditing } }
        set { shared.withLock { $0.onEndTextEditing = newValue } }
    }

    public func textInputRegion(id: String) -> TextInputRegion? {
        latestScene?.textInputRegions.first { $0.id == id }
    }

    /// Starts editing `id`: suppresses its GPU text (one layout pass) and asks the host for an editor.
    @discardableResult
    public func beginTextEditing(id: String) -> Bool {
        guard let region = textInputRegion(id: id) else { return false }
        let (previous, begin, end) = shared.withLock { state in
            let previous = state.editingTextInputID
            state.editingTextInputID = id
            return (previous, state.onBeginTextEditing, state.onEndTextEditing)
        }
        if let previous, previous != id { end?(previous) }
        if previous != id { invalidate() }
        begin?(region)
        return true
    }

    /// Forwards an edit from the native editor to the field's `onChange`.
    public func updateTextInput(id: String, text: String) {
        shared.withLock { $0.textInputs[id]?.onChange }?(text)
    }

    /// Forwards Return from the native editor to the field's `onCommit`.
    public func commitTextInput(id: String, text: String) {
        shared.withLock { $0.textInputs[id]?.onCommit }?(text)
    }

    /// Ends editing (blur, Escape, click outside); the GPU text reappears on the next pass.
    public func endTextEditing() {
        let (ended, callback) = shared.withLock { state in
            defer { state.editingTextInputID = nil }
            return (state.editingTextInputID, state.onEndTextEditing)
        }
        guard let ended else { return }
        invalidate()
        callback?(ended)
    }
}
