import Foundation
import SwiftalCore

/// Background layout, diff and interaction engine.
///
/// The engine lives on the main actor: input, focus, scroll and camera calls return at once, and every view
/// handler and callback runs there. A layout pass — `body` evaluation, `measure` → `place` → `emit`, zIndex
/// sort — runs on the engine's own actor, never on the main thread. A pass works on a snapshot of the signals
/// and the viewport, and the main actor publishes its result in one synchronous step.
///
/// Invalidations are single-flight / latest-wins: however many arrive while a pass is running, at most one
/// follow-up pass runs. An idle engine schedules nothing.
///
/// The root view is placed at the viewport's top-leading corner at its measured size
/// (use `.frame(maxWidth: .infinity, maxHeight: .infinity)` on the root to fill the viewport).
@MainActor
public final class SwiftalEngine {
    private struct Hovered {
        let nodeID: UInt64
        let handler: @MainActor @Sendable (Bool) -> Void
    }

    private struct TransformState {
        var current: GroupTransform
        var declared: GroupTransform
    }

    private struct Capture {
        let nodeID: UInt64
        let button: PointerButton
        let frame: Rect2D
        let space: UInt32
        let handler: (@MainActor @Sendable (PointerEvent) -> Void)?
        let panZoom: PanZoomSpec?
        let clickCount: Int
        var last: Point2D
    }

    private struct MagnifyCapture {
        let nodeID: UInt64
        let handler: (@MainActor @Sendable (MagnifyEvent) -> Void)?
        let panZoom: PanZoomSpec?
    }

    private struct UpdateArguments {
        var viewport: Size2D?
        var scale: Float?
        var clearColor: ColorRGBA?

        func apply(to configuration: inout PassConfiguration) {
            if let viewport { configuration.viewport = viewport }
            if let scale { configuration.scale = scale }
            if let clearColor { configuration.clearColor = clearColor }
        }
    }

    private struct UpdateRequest {
        let arguments: UpdateArguments
        let continuation: CheckedContinuation<PassOutput, Never>
    }

    private let domain = LayoutDomain()
    /// Texts that one engine measured, for all others. Clients often build an engine for a view that another one shows.
    private static var knownSizes = TextSizes()
    /// Number of text sizes that all engines hold, and that this one holds. All engines share `TextCaches.capacity`, so
    /// more engines do not keep more sizes than they show.
    package private(set) static var textSizeCount = 0
    private var textSizeCount = 0
    private let root: AnySwiftalView
    private let measurer: any TextMeasurer
    private let tracker = SignalTracker()

    private var configuration: PassConfiguration
    private var consumer: (any SwiftalSceneConsumer)?
    /// The consumer did not get a scene of this engine yet.
    private var isConsumerNew = true
    /// Where the consumer shows the scene of the running pass, and if a frame can show it before `publish`.
    private var place: ScenePlace?
    private var isEarly = false
    /// The host moves native views together with each scene.
    package var hostFollowsScenes = false { didSet { if hostFollowsScenes { holdScene() } } }
    private var registeredStreamIDs: Set<UInt32> = []
    private var registeredNumericStreamIDs: Set<UInt32> = []

    /// Runs the passes one after another and ends when no pass is due.
    private var loop: Task<Void, Never>?
    /// A pass that `startLayout()` started and `loop` has to publish.
    private var started: AsyncStream<PassOutput>?
    private var isPassRunning = false
    /// Number of invalidations so far, and how many of them the published scene contains.
    private var invalidations: UInt64 = 0
    private var publishedInvalidations: UInt64 = 0
    /// The published scene has another viewport, scale or clear color.
    private var isConfigurationStale = false
    private var batchDepth = 0
    /// An update holds publication until its `apply` returns.
    private var isUpdating = false
    private var updateQueue: [CheckedContinuation<Void, Never>] = []
    /// What `commit` still has to put into `configuration`.
    private var uncommitted = UpdateArguments()
    private var request: UpdateRequest?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    private var published: PassOutput?
    /// Revision of the result that the engine gave up last. The domain still owns it and has to release it.
    private var retired: UInt64?
    private var handlers: [UInt64: InteractionHandlers] { published?.handlers ?? [:] }
    private var hovered: Hovered?
    private var touchRouter = TouchRouter()
    private var capture: Capture?
    private var magnify: MagnifyCapture?
    /// Persistent per-region offsets keyed by `ScrollRegionInfo.id`.
    private var scrollOffsets: [String: Point2D] = [:]
    /// GPU-interpolated transition of the primary region (legacy vertical API).
    private var scroll: ScrollTransition?
    private var transforms: [String: TransformState] = [:]
    /// Runtime cameras / 3D placements and their flights (mirrors the renderer for hit-testing).
    private var spatial = SpatialPresentation()
    private var spatialGenerations: [String: UInt64] = [:]

    public init<Root: SwiftalView>(
        root: Root,
        consumer: (any SwiftalSceneConsumer)? = nil,
        measurer: any TextMeasurer = CoreTextMeasurer.shared,
        viewport: Size2D = Size2D(width: 800, height: 600),
        scale: Float = 2,
        clearColor: ColorRGBA = .ground
    ) {
        self.root = AnySwiftalView(root)
        self.measurer = measurer
        self.consumer = consumer
        configuration = PassConfiguration(viewport: viewport, scale: scale, clearColor: clearColor)
        requireMainActor()
        tracker.start { [weak self] in self?.invalidate() }
    }

    /// Root built by a `@Sendable` closure that is re-run (off the main thread) on every pass.
    public convenience init<Root: SwiftalView>(
        consumer: (any SwiftalSceneConsumer)? = nil,
        measurer: any TextMeasurer = CoreTextMeasurer.shared,
        viewport: Size2D = Size2D(width: 800, height: 600),
        scale: Float = 2,
        clearColor: ColorRGBA = .ground,
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) {
        self.init(root: ClosureView(make: content), consumer: consumer, measurer: measurer,
                  viewport: viewport, scale: scale, clearColor: clearColor)
    }

    isolated deinit {
        tracker.stop()
        countTexts(0)
    }

    /// The compiler only warns about a synchronous call from a Dispatch closure. Each such method calls this, or reads
    /// `latestScene`, before it changes anything.
    private func requireMainActor() {
        MainActor.preconditionIsolated("Use SwiftalEngine on the main actor")
    }

    // MARK: - Observable state

    /// Most recently published scene.
    public var latestScene: RenderScene? {
        requireMainActor()
        return published?.scene
    }

    /// Number of completed layout passes. It includes passes whose result an update replaced or did not commit.
    public private(set) var layoutPassCount = 0

    public var viewport: Size2D { configuration.viewport }

    /// Node currently receiving hover, if any.
    public var hoveredNodeID: UInt64? { hovered?.nodeID }

    // MARK: - Configuration

    /// Replaces the consumer; streams are re-registered with it on the next pass.
    public func attach(consumer: (any SwiftalSceneConsumer)?) {
        requireMainActor()
        holdScene()
        self.consumer = consumer
        isConsumerNew = true
        place = nil
        registeredStreamIDs.removeAll()
        registeredNumericStreamIDs.removeAll()
        invalidate()
    }

    /// Updates the viewport (and optionally scale) and schedules a background pass when changed.
    public func setViewport(_ size: Size2D, scale: Float? = nil) {
        var next = configuration
        next.viewport = size
        if let scale { next.scale = scale }
        configure(next)
    }

    public func setClearColor(_ color: ColorRGBA) {
        updateClearColor(color)
    }

    public func updateClearColor(_ color: ColorRGBA) {
        var next = configuration
        next.clearColor = color
        configure(next)
    }

    private func configure(_ next: PassConfiguration) {
        requireMainActor()
        guard next != configuration else { return }
        // A change that the client makes during an update is newer than the arguments of the update.
        if !next.viewport.isSame(as: configuration.viewport) { uncommitted.viewport = nil }
        if !next.scale.isSame(as: configuration.scale) { uncommitted.scale = nil }
        if !next.clearColor.isSame(as: configuration.clearColor) { uncommitted.clearColor = nil }
        configuration = next
        isConfigurationStale = true
        schedule()
    }

    // MARK: - Scheduling

    /// Coalesce related invalidations (e.g. viewport + signal changes). A pass already
    /// in flight may still publish. The outermost batch schedules the refresh.
    public func withBatchedUpdates<Result>(_ updates: () throws -> Result) rethrows -> Result {
        requireMainActor()
        batchDepth += 1
        defer {
            batchDepth -= 1
            schedule()
        }
        return try updates()
    }

    /// Schedules a background pass. Never blocks; coalesces with any pending / running pass.
    public func invalidate() {
        requireMainActor()
        invalidations &+= 1
        schedule()
    }

    /// Starts the layout now instead of at the end of the current turn of the main actor.
    ///
    /// Call it after the last write when more work follows in the same turn. The renderer then shows the new scene
    /// while the main actor still works. A later write needs one more pass. The call does nothing without a due pass,
    /// while a pass runs, in a batch and during an `update`. Do not call it inside `Signal.update(_:)`.
    public func startLayout() {
        requireMainActor()
        guard started == nil, !isPassRunning, request == nil, isPassDue else { return }
        // The pass needs the handle of its own task. A task that `body` starts can keep that handle for long, so the
        // handle does not hold the result.
        let (passes, pass) = AsyncStream<(PassInput, Task<Void, Never>)>.makeStream()
        let (outputs, result) = AsyncStream<PassOutput>.makeStream()
        let input = input(for: nil)
        let task = Task.detached(priority: .interactive) { [domain] () -> Void in
            result.yield(await Self.run(passes, on: domain))
        }
        pass.yield((input, task))
        started = outputs
    }

    /// Releases the input before the main actor gets the result. The main actor is then the last owner of the values that
    /// were replaced during the pass, as it is after a scheduled pass.
    private nonisolated static func run(_ passes: AsyncStream<(PassInput, Task<Void, Never>)>,
                                        on domain: LayoutDomain) async -> PassOutput {
        var iterator = passes.makeAsyncIterator()
        let (input, task) = await iterator.next()!  // `startLayout()` always sends one
        return await domain.run(input, in: task)
    }

    /// Suspends until every pass scheduled so far (including coalesced follow-ups) has been published and
    /// every running `update` has returned from `apply`.
    public func waitUntilIdle() async {
        guard loop != nil || !isSettled else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    /// Runs one pass and returns its scene, which is also published to the consumer.
    ///
    /// Non-`nil` arguments update the engine's configuration for this pass and the ones after it.
    @discardableResult
    public func buildScene(viewport: Size2D? = nil, scale: Float? = nil,
                           clearColor: ColorRGBA? = nil) async -> RenderScene {
        var scene: RenderScene?
        await update(viewport: viewport, scale: scale, clearColor: clearColor) { commit in scene = commit() }
        return scene!
    }

    /// Changes state and shows the result together with the client's own window or layer changes.
    ///
    ///     await engine.update(viewport: size) {
    ///         isExpanded.value = true
    ///     } apply: { commit in
    ///         window.setFrame(frame, display: false)
    ///         _ = commit()
    ///     }
    ///
    /// `changes` runs when all earlier updates are done. Then one pass runs with the new state, and `apply` receives
    /// `commit`, which publishes the scene and returns it. The engine publishes nothing else between `changes` and the
    /// end of `apply`. Input keeps working on the old scene until then.
    ///
    /// If `apply` does not call `commit`, the engine keeps its old scene, viewport, scale and clear color. Signals
    /// that `changes` wrote keep their new values and refresh the scene as usual.
    public func update(viewport: Size2D? = nil, scale: Float? = nil, clearColor: ColorRGBA? = nil,
                       _ changes: @MainActor () -> Void = {}, apply: @MainActor (_ commit: () -> RenderScene) -> Void) async {
        if isUpdating {
            await withCheckedContinuation { updateQueue.append($0) }
        } else {
            isUpdating = true
        }
        holdScene()
        changes()
        await runUpdate(UpdateArguments(viewport: viewport, scale: scale, clearColor: clearColor), apply: apply)
        if updateQueue.isEmpty {
            isUpdating = false
            schedule()
        } else {
            updateQueue.removeFirst().resume()
        }
    }

    private func runUpdate(_ arguments: UpdateArguments,
                           apply: @MainActor (_ commit: () -> RenderScene) -> Void) async {
        uncommitted = arguments
        let output = await withCheckedContinuation { continuation in
            request = UpdateRequest(arguments: arguments, continuation: continuation)
            schedule()
        }
        var committed: RenderScene?
        apply {
            if let committed { return committed }
            // First, because a callback of `publish` can call `commit` again.
            committed = output.scene
            uncommitted.apply(to: &configuration)
            uncommitted = UpdateArguments()
            publish(output)
            return output.scene
        }
        if committed == nil {
            uncommitted = UpdateArguments()
            drop(output)
        }
    }

    private var isStale: Bool { invalidations != publishedInvalidations || isConfigurationStale }
    private var isSettled: Bool { !isStale && !isUpdating }
    private var isPassDue: Bool { request != nil || (isStale && !isUpdating && batchDepth == 0) }

    private func schedule() {
        guard loop == nil else { return }
        if isPassDue {
            loop = Task(priority: .interactive) { await runPasses() }
            return
        }
        if let retired = takeRetired() {
            Task.detached(priority: .interactive) { [domain] in await domain.release(retired) }
        }
        if isSettled {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    private func runPasses() async {
        guard let task = loop else { return }
        while started != nil || isPassDue { await runPass(in: task) }
        loop = nil
        schedule()
    }

    private func countTexts(_ count: Int) {
        Self.textSizeCount += count - textSizeCount
        textSizeCount = count
        // The next view has to shape its texts anyway, and until then the glyphs would only take memory.
        if Self.textSizeCount == 0 { Self.knownSizes = TextSizes() }
    }

    private func runPass(in task: Task<Void, Never>) async {
        isPassRunning = true
        let update: UpdateRequest?, output: PassOutput
        if let started {
            update = nil
            var iterator = started.makeAsyncIterator()
            output = await iterator.next()!  // `loop` is never cancelled
            self.started = nil
        } else {
            update = request
            request = nil
            output = await domain.run(input(for: update), in: task)
        }
        layoutPassCount += 1
        countTexts(output.textSizeCount)
        // A small engine, such as a tooltip, does not replace the sizes of a panel.
        if let sizes = output.sizes, sizes.count >= 256 || 2 * sizes.bytes >= Self.knownSizes.bytes {
            Self.knownSizes = sizes
        }
        if let update {
            update.continuation.resume(returning: output)
        } else if isUpdating {
            drop(output)
        } else {
            publish(output)
        }
        // Only now: a callback or the end of a replaced value can call `startLayout()` while the engine publishes.
        isPassRunning = false
    }

    private func input(for update: UpdateRequest?) -> PassInput {
        var configuration = configuration
        update?.arguments.apply(to: &configuration)
        place = (consumer as? any EarlySceneConsumer)?.reservePlace()
        isEarly = canShowEarly(update)
        return PassInput(root: root, measurer: measurer, configuration: configuration, invalidations: invalidations,
                         editingTextInputID: editingTextInputID, signals: tracker.beginPass(),
                         knownSizes: Self.knownSizes,
                         textRoom: TextCaches.capacity - (Self.textSizeCount - textSizeCount), retired: takeRetired(),
                         place: place, isEarly: isEarly, activate: { [weak self] nodeID in _ = self?.activate(nodeID: nodeID) })
    }

    /// False when the scene has to come together with something that only the main actor can do: the window change of an
    /// update, the calls of `onScenePublished`, the native views of the host, or the state that a new consumer lacks.
    private func canShowEarly(_ update: UpdateRequest?) -> Bool {
        guard update == nil, !isUpdating, onScenePublished == nil, !hostFollowsScenes, editingTextInputID == nil,
              published?.richEditors.isEmpty ?? true else { return false }
        return !isConsumerNew || (focusedID == nil && scroll == nil && scrollOffsets.isEmpty && transforms.isEmpty
            && spatial.isEmpty)
    }

    /// The reason for `canShowEarly` can also come while the pass runs. Then its scene waits for `publish`.
    private func holdScene() {
        guard isEarly, let place, let consumer = consumer as? any EarlySceneConsumer else { return }
        isEarly = false
        consumer.holdScene(at: place)
    }

    // MARK: - Publishing

    /// One synchronous step: no other code on the main actor sees a mix of two scenes.
    private func publish(_ output: PassOutput) {
        let scene = output.scene
        publishedInvalidations = output.invalidations
        isConfigurationStale = configuration != output.configuration
        tracker.endPass(publishing: output.reads)

        let now = GPUMotionClock.now()
        let oldOffset = scrollOffsetY
        retired = published?.scene.revision
        published = output
        for region in scene.effectiveScrollRegions {
            if let value = scrollOffsets[region.id] { scrollOffsets[region.id] = region.clamp(value) }
        }
        scroll = scroll?.clamped(to: scene.scrollOverflow)
        var movedTransforms = [(String, GroupTransform)]()
        for region in scene.transformRegions {
            if let existing = transforms[region.id], existing.declared == region.declared {
                if existing.current != region.declared { movedTransforms.append((region.id, existing.current)) }
            } else {
                transforms[region.id] = TransformState(current: region.declared, declared: region.declared)
            }
        }
        if scene.has3D || !spatial.isEmpty { spatial.reconcile(with: scene, at: now) }
        if let id = focusedID, !scene.accessibilityNodes.contains(where: { $0.focusID == id && $0.isEnabled }) {
            focusedID = nil
        }
        if let id = editingTextInputID, !scene.textInputRegions.contains(where: { $0.id == id }) {
            editingTextInputID = nil
        }
        touchRouter.detachMissing(from: output.handlers)

        // A callback can replace the consumer. The next pass then registers every stream with the new one, so the
        // lists of registered streams must not change after the first call.
        let consumer = consumer, place = place
        isConsumerNew = false
        self.place = nil
        let streams = consumer == nil ? [] : output.streams.filter { registeredStreamIDs.insert($0.id).inserted }
        let numericStreams = consumer == nil ? []
            : output.numericStreams.filter { registeredNumericStreamIDs.insert($0.id).inserted }
        consumer?.beginUpdate()
        if let consumer {
            for stream in streams { consumer.registerStream(stream) }
            for stream in numericStreams { consumer.registerNumericStream(stream) }
            if let place, let prepared = output.prepared, let consumer = consumer as? any EarlySceneConsumer {
                consumer.submit(prepared, at: place)
            } else {
                consumer.submit(scene: scene)
            }
            if let focusedID { consumer.setFocus(id: focusedID) }
            if let scroll { consumer.playScrollTransition(scroll) }
            let primary = scene.primaryScrollRegion
            for region in scene.effectiveScrollRegions {
                let isPrimary = region.groupId == primary?.groupId
                guard !isPrimary || scroll == nil, let value = scrollOffsets[region.id], value != .zero else { continue }
                consumer.setScrollOffset(value, forRegion: region.id)
                if isPrimary { consumer.setScrollOffsetY(value.y) }
            }
            for (id, transform) in movedTransforms { consumer.setTransform(transform, forGroup: id) }
            // Re-send settled overrides so a newly attached consumer starts from the same 3D state.
            for (id, override) in spatial.cameras where spatial.cameraTransitions[id] == nil {
                consumer.setCamera3D(override.value, forViewport: id)
            }
            for (id, override) in spatial.transforms where spatial.transforms3DTransitions[id] == nil {
                consumer.setSpatialTransform(override.value, forLayer: id)
            }
        }
        let newOffset = scrollOffsetY
        if newOffset != oldOffset { onScrollChange?(newOffset) }
        onScenePublished?(scene)
        onGeometryChange?()
        consumer?.endUpdate()
    }

    /// Ends a pass whose result is not needed.
    private func drop(_ output: PassOutput) {
        tracker.endPass(publishing: nil)
        place = nil
        retired = output.scene.revision
    }

    private func takeRetired() -> UInt64? {
        defer { retired = nil }
        return retired
    }

    // MARK: - Scrolling
    //
    // Interaction entry points update the engine and the consumer at once and invoke view callbacks synchronously.
    // Every tap, pointer, drag, scroll, magnify, key, slider, toggle, picker and text callback runs on the main actor.

    /// Primary-region vertical offset (legacy single-ScrollView API).
    public var scrollOffsetY: Float {
        guard let region = latestScene?.primaryScrollRegion else { return 0 }
        return offset(of: region, primary: region.groupId, at: GPUMotionClock.now()).y
    }
    public var scrollContentHeight: Float { latestScene?.scrollContentHeight ?? 0 }
    public var scrollViewportHeight: Float { latestScene?.scrollViewport.height ?? 0 }
    public var scrollOverflow: Float { latestScene?.scrollOverflow ?? 0 }
    /// Primary-region vertical offset changes (legacy).
    public var onScrollChange: (@MainActor @Sendable (Float) -> Void)?
    /// Any region's offset change `(region id, offset)`.
    public var onScrollRegionChange: (@MainActor @Sendable (String, Point2D) -> Void)?
    /// Runtime transform changes `(group id, transform)` (pan / zoom, programmatic or interactive).
    public var onTransformChange: (@MainActor @Sendable (String, GroupTransform) -> Void)?
    package var richEditors: [RichTextPlacement] { published?.richEditors ?? [] }

    /// Host-internal: scene, scroll offsets or transforms changed (`SwiftalHostView` keeps its native text
    /// editor aligned).
    package var onGeometryChange: (@MainActor @Sendable () -> Void)?

    /// Called once for every published scene, in publish order. The consumer calls that it makes belong to the
    /// same update as the scene.
    public var onScenePublished: (@MainActor @Sendable (RenderScene) -> Void)? {
        didSet { if onScenePublished != nil { holdScene() } }
    }

    public var scrollRegions: [ScrollRegionInfo] { latestScene?.scrollRegions ?? [] }

    public func scrollOffset(forRegion id: String) -> Point2D {
        guard let scene = latestScene, let region = scene.effectiveScrollRegions.first(where: { $0.id == id }) else {
            return scrollOffsets[id] ?? .zero
        }
        return offset(of: region, primary: scene.primaryScrollRegion?.groupId, at: GPUMotionClock.now())
    }

    private func offset(of region: ScrollRegionInfo, primary: UInt16?, at time: Double) -> Point2D {
        var value = scrollOffsets[region.id] ?? .zero
        if region.groupId == primary, let scroll { value.y = scroll.offset(at: time) }
        return region.clamp(value)
    }

    /// Current content → view mapping of every coordinate space (index = group id).
    public func currentSpaces() -> [SpaceTransform] { spaces(at: GPUMotionClock.now()) }

    private func spaces(at time: Double) -> [SpaceTransform] {
        guard let scene = latestScene else { return [.identity] }
        let primary = scene.primaryScrollRegion?.groupId
        return spatial.spaces(for: scene, at: time, scrollOffset: { offset(of: $0, primary: primary, at: time) },
                              transform: { transforms[$0.id]?.current ?? $0.declared })
    }

    /// View-space rect of `frame` (content coordinates of `group`), clipped by its space.
    public func viewRect(for frame: Rect2D, group: UInt32) -> Rect2D {
        let spaces = currentSpaces()
        return (Int(group) < spaces.count ? spaces[Int(group)] : .identity).visible(frame)
    }

    public func playScrollTransition(_ transition: ScrollTransition) {
        let bounded = transition.clamped(to: scrollOverflow)
        scroll = bounded
        if let id = primaryRegionID { scrollOffsets[id, default: .zero].y = bounded.to }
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

    private var primaryRegionID: String? { latestScene?.primaryScrollRegion?.id }

    private func updateScroll(_ id: String, _ update: (Point2D) -> Point2D) {
        let primary = latestScene?.primaryScrollRegion
        guard let region = latestScene?.effectiveScrollRegions.first(where: { $0.id == id }) else {
            // Unknown (not yet laid out) region: remember the request; it is clamped on the next pass.
            scrollOffsets[id] = update(scrollOffsets[id] ?? .zero)
            return
        }
        let current = offset(of: region, primary: primary?.groupId, at: GPUMotionClock.now())
        let value = region.clamp(update(current))
        let isPrimary = region.groupId == primary?.groupId
        if isPrimary { scroll = nil }
        scrollOffsets[id] = value
        consumer?.setScrollOffset(value, forRegion: id)
        if isPrimary { consumer?.setScrollOffsetY(value.y) }
        guard value != current else { return }
        if isPrimary, value.y != current.y { onScrollChange?(value.y) }
        onScrollRegionChange?(id, value)
        onGeometryChange?()
    }

    // MARK: - Transforms

    public func transform(forGroup id: String) -> GroupTransform? {
        requireMainActor()
        return transforms[id]?.current ?? latestScene?.transformRegions.first { $0.id == id }?.declared
    }

    /// Pans / zooms a `TransformGroup` (or `PrimitiveEmitter.transformed` scope) on the GPU. Zero layout passes.
    public func setTransform(_ transform: GroupTransform, forGroup id: String) {
        requireMainActor()
        let declared = transforms[id]?.declared
            ?? latestScene?.transformRegions.first { $0.id == id }?.declared ?? .identity
        let changed = transforms[id]?.current != transform
        transforms[id] = TransformState(current: transform, declared: declared)
        consumer?.setTransform(transform, forGroup: id)
        guard changed, let onGeometryChange else { return }
        onTransformChange?(id, transform)
        onGeometryChange()
    }

    private func panZoom(_ spec: PanZoomSpec, pan delta: Point2D = .zero, zoom magnification: Float = 0,
                         around location: Point2D = .zero) {
        guard let region = latestScene?.transformRegions.first(where: { $0.id == spec.id }) else { return }
        let spaces = currentSpaces()
        let parent = Int(region.parentGroup) < spaces.count ? spaces[Int(region.parentGroup)] : .identity
        var t = transforms[spec.id]?.current ?? region.declared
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
        setTransform(t, forGroup: spec.id)
    }

    // MARK: - 3D cameras & surfaces
    //
    // Every call below updates the engine's hit-testing state and forwards to the consumer. None of them runs
    // a layout pass or submits a scene: the renderer re-projects the retained geometry on the GPU.

    private func declaredCamera(_ id: String) -> Camera3D? {
        latestScene?.viewports3D.first { $0.id == id }?.camera
    }

    /// Current camera of `Viewport3D(id:)` (runtime override, running flight, or the declared camera).
    public func camera(forViewport id: String) -> Camera3D? {
        guard let declared = declaredCamera(id) else { return spatial.cameras[id]?.value }
        return spatial.camera(id: id, declared: declared, at: GPUMotionClock.now())
    }

    /// Current placement of `Surface3D(id:)` / `Scene3D(id:)`.
    public func spatialTransform(forLayer id: String) -> Transform3D? {
        guard let declared = latestScene?.declaredTransform3D(id: id) else { return spatial.transforms[id]?.value }
        return spatial.transform(id: id, declared: declared, at: GPUMotionClock.now())
    }

    /// Replaces the camera of `Viewport3D(id:)`. Zero layout passes.
    public func setCamera3D(_ camera: Camera3D, forViewport id: String) {
        spatial.setCamera(camera, id: id, declared: declaredCamera(id))
        spatialGenerations["camera:" + id, default: 0] &+= 1
        consumer?.setCamera3D(camera, forViewport: id)
        onGeometryChange?()
    }

    /// Flies a viewport camera on the GPU timeline; `completion` runs on the main actor at the end unless a
    /// newer camera request for the same viewport supersedes it. Zero layout passes.
    public func playCameraTransition(_ transition: CameraTransition,
                                     completion: (@MainActor @Sendable () -> Void)? = nil) {
        spatial.play(transition, declared: declaredCamera(transition.viewportID))
        let isCurrent = supersede("camera:" + transition.viewportID)
        consumer?.playCameraTransition(transition, completion: nil)
        onGeometryChange?()
        scheduleSpatialCompletion(completion, end: transition.timeline.end, isCurrent: isCurrent)
    }

    /// Places `Surface3D(id:)` / `Scene3D(id:)`. Zero layout passes.
    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {
        spatial.setTransform(transform, id: id, declared: latestScene?.declaredTransform3D(id: id))
        spatialGenerations["layer:" + id, default: 0] &+= 1
        consumer?.setSpatialTransform(transform, forLayer: id)
        onGeometryChange?()
    }

    /// Flies `Surface3D(id:)` / `Scene3D(id:)` on the GPU timeline. Zero layout passes.
    public func playSpatialTransition(_ transition: SpatialTransition,
                                      completion: (@MainActor @Sendable () -> Void)? = nil) {
        spatial.play(transition, declared: latestScene?.declaredTransform3D(id: transition.id))
        let isCurrent = supersede("layer:" + transition.id)
        consumer?.playSpatialTransition(transition, completion: nil)
        onGeometryChange?()
        scheduleSpatialCompletion(completion, end: transition.timeline.end, isCurrent: isCurrent)
    }

    /// Starts a new request for `key` and returns whether it is still the newest one.
    private func supersede(_ key: String) -> @MainActor @Sendable () -> Bool {
        let generation = spatialGenerations[key, default: 0] &+ 1
        spatialGenerations[key] = generation
        return { [weak self] in self?.spatialGenerations[key] == generation }
    }

    /// Shades the meshes of `Viewport3D(id:)` by depth (rendering only).
    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {
        requireMainActor()
        spatial.debugDepth[id] = enabled
        consumer?.setDebugDepthBuffer(enabled, forViewport: id)
    }

    /// World ray under a view point for `Viewport3D(id:)` (nil when the viewport is unknown).
    public func ray(at point: Point2D, inViewport id: String) -> Ray3D? {
        guard let vp = latestScene?.viewports3D.first(where: { $0.id == id }) else { return nil }
        let time = GPUMotionClock.now()
        let spaces = spaces(at: time)
        let base = Int(vp.parentGroup) < spaces.count ? spaces[Int(vp.parentGroup)] : .identity
        let frame = base.toFlat(vp.frame)
        let camera = spatial.camera(id: id, declared: vp.camera, at: time)
        return camera.unprojectRay(screenPoint: Point2D(x: point.x - frame.x, y: point.y - frame.y),
                                   viewport: frame.size)
    }

    // MARK: - Focus

    public private(set) var focusedID: String?

    private func focusableNode(_ id: String?) -> AccessibilityNode? {
        guard let id else { return nil }
        return latestScene?.accessibilityNodes.first { $0.focusID == id && $0.isEnabled }
    }

    public func setFocus(id: String?) {
        requireMainActor()
        let node = focusableNode(id)
        focusedID = node?.focusID
        if let node, node.scrollGroup > 0,
           let region = latestScene?.effectiveScrollRegions.first(where: { UInt32($0.groupId) == node.scrollGroup }) {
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
        requireMainActor()
        guard let press = focusableNode(focusedID)?.pressAction else { return false }
        press()
        return true
    }

    public func adjustFocus(_ delta: Int) -> Bool {
        requireMainActor()
        guard let adjust = focusableNode(focusedID)?.adjustAction else { return false }
        adjust(delta)
        return true
    }

    // MARK: - Hit testing

    /// Topmost hit region under `point` (view coordinates) with every scroll / transform group applied.
    public func hitRegion(at point: Point2D) -> HitRegion? {
        latestScene?.hitRegion(at: point, spaces: currentSpaces())
    }

    /// Routes a tap through the topmost hit region (zIndex, paint order, clip, scroll / transform groups)
    /// to its tap handler, `PickerButton` menu, or `TextField` editor. Returns `false` when nothing
    /// actionable is hit. Handlers run synchronously.
    @discardableResult
    public func handleTap(at point: Point2D) -> Bool {
        guard let region = hitRegion(at: point) else { return false }
        return activate(nodeID: region.nodeID)
    }

    /// Performs the primary action of `nodeID`: present its menu, begin text editing, or call its tap handler.
    @discardableResult
    public func activate(nodeID: UInt64) -> Bool {
        requireMainActor()
        guard let handlers = handlers[nodeID] else { return false }
        if let menu = handlers.menu {
            guard let onPresentMenu,
                  let region = latestScene?.hitRegions.first(where: { $0.nodeID == nodeID }) else { return false }
            let spaces = currentSpaces()
            let space = Int(region.scrollGroup) < spaces.count ? spaces[Int(region.scrollGroup)] : .identity
            onPresentMenu(MenuRequest(nodeID: nodeID, frame: space.toView(region.frame), options: menu.options,
                                      selectedIndex: menu.selectedIndex, onSelect: menu.onSelect))
            return true
        }
        if let input = handlers.textInput { return beginTextEditing(id: input.id) }
        guard let tap = handlers.tap else { return false }
        tap()
        return true
    }

    /// Updates hover state for a pointer position (`nil` = pointer left). Only the topmost hit region
    /// is considered; enter / exit callbacks fire synchronously. Returns whether a hover target is active.
    @discardableResult
    public func handleHover(at point: Point2D?) -> Bool {
        requireMainActor()
        let target: Hovered? = if let point, let region = hitRegion(at: point),
                                  let handler = handlers[region.nodeID]?.hover {
            Hovered(nodeID: region.nodeID, handler: handler)
        } else {
            nil
        }
        if hovered?.nodeID != target?.nodeID {
            let exited = hovered
            hovered = target
            exited?.handler(false)
            target?.handler(true)
        }
        return target != nil
    }

    // MARK: - Multi-touch capture

    /// Routes one batch of changed contacts. Returns the IDs consumed by touch
    /// handlers so a host can send unclaimed input to its ordinary controls.
    /// Handlers run synchronously.
    @discardableResult
    public func handleTouches(_ events: [TouchEvent]) -> Set<UInt64> {
        requireMainActor()
        guard !events.isEmpty else { return [] }
        // Finish the old gesture before acquiring new contacts. A cancellation
        // callback can itself change the scene or call cancelTouches().
        while true {
            let cancelled = touchRouter.takeCancellations()
            if cancelled.isEmpty { break }
            for batch in cancelled.values { batch.handler(batch.events) }
        }
        guard let scene = latestScene else { return [] }
        let batches = touchRouter.route(events, scene: scene, spaces: currentSpaces(), handlers: handlers)
        for batch in batches.values { batch.handler(batch.events) }
        return Set(batches.values.flatMap { $0.events.map(\.id) })
    }

    /// End all active contacts, for example when a custom host leaves its window.
    public func cancelTouches() {
        cancelTouches(detachedOnly: false)
    }

    package func cancelTouches(detachedOnly: Bool) {
        requireMainActor()
        if !detachedOnly { touchRouter.detachMissing(from: [:]) }
        for batch in touchRouter.takeCancellations().values { batch.handler(batch.events) }
    }

    // MARK: - Pointer capture

    /// Node currently capturing the pointer (between `.began` and `.ended`), if any.
    public var capturedNodeID: UInt64? { capture?.nodeID }

    /// Cursor of the captured node (e.g. `.closedHand` while panning), if a press is captured.
    public var capturedCursor: PointerCursor? {
        guard let capture else { return nil }
        if capture.panZoom != nil { return .closedHand }
        return latestScene?.hitRegions.first { $0.nodeID == capture.nodeID }?.cursor
    }

    /// Routes a raw pointer event (view coordinates). `.began` hit-tests the topmost pressable region and,
    /// when it has `.onPointer` / `.onDrag` (or is an interactive `TransformGroup`), captures it; later
    /// phases go to the captured node wherever the pointer is. Returns whether a captured node handled it.
    @discardableResult
    public func handlePointer(_ event: PointerEvent) -> Bool {
        let spaces = currentSpaces()
        if event.phase == .began {
            guard let scene = latestScene else { return false }
            let region = scene.hitRegion(at: event.location, spaces: spaces) { [handlers] region in
                guard let h = handlers[region.nodeID] else { return false }
                return event.button == .left ? h.takesPress : (h.pointer != nil || h.rightClick != nil)
            }
            guard let region, let handlers = handlers[region.nodeID],
                  handlers.pointer != nil || (handlers.panZoom != nil && event.button == .left) else {
                capture = nil
                return false
            }
            capture = Capture(nodeID: region.nodeID, button: event.button, frame: region.frame,
                              space: region.scrollGroup, handler: handlers.pointer,
                              panZoom: handlers.pointer == nil ? handlers.panZoom : nil,
                              clickCount: event.clickCount, last: event.location)
        }
        guard let captured = capture, captured.button == event.button || event.phase == .cancelled else { return false }
        let delta = Point2D(x: event.location.x - captured.last.x, y: event.location.y - captured.last.y)
        if event.phase == .ended || event.phase == .cancelled {
            capture = nil
        } else {
            capture?.last = event.location
        }
        if let spec = captured.panZoom {
            if event.phase == .changed { panZoom(spec, pan: delta) }
            return true
        }
        let space = Int(captured.space) < spaces.count ? spaces[Int(captured.space)] : .identity
        let content = space.toContent(event.location)
        var routedEvent = event
        routedEvent.localLocation = Point2D(x: content.x - captured.frame.x, y: content.y - captured.frame.y)
        routedEvent.delta = event.phase == .began ? .zero : delta
        routedEvent.nodeSize = captured.frame.size
        routedEvent.clickCount = event.phase == .began ? event.clickCount : captured.clickCount
        captured.handler?(routedEvent)
        return true
    }

    /// Secondary click: the topmost pressable region's `.onRightClick` handler (view-space point).
    @discardableResult
    public func handleRightClick(at point: Point2D, modifiers: KeyModifiers = []) -> Bool {
        guard let region = latestScene?.hitRegion(at: point, spaces: currentSpaces(), where: { [handlers] region in
            guard let h = handlers[region.nodeID] else { return false }
            return h.takesPress || h.rightClick != nil
        }), let handler = handlers[region.nodeID]?.rightClick else { return false }
        handler(point, modifiers)
        return true
    }

    // MARK: - Wheel & magnify

    /// Routes a two-axis scroll: an `.onScroll` / interactive `TransformGroup` nested inside (or outside
    /// any) scroll region wins; otherwise the innermost `ScrollView` under the pointer that can still move
    /// in the scroll direction (scroll chaining to enclosing regions). Returns whether it was consumed.
    @discardableResult
    public func handleScroll(_ event: ScrollEvent) -> Bool {
        guard let scene = latestScene else { return false }
        let spaces = currentSpaces()
        let point = event.location
        let containing = scene.effectiveScrollRegions.filter { region in
            let id = Int(region.groupId)
            return id < spaces.count && spaces[id].clip.contains(point)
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
        let custom = scene.hitRegion(at: point, spaces: spaces) { [handlers] region in
            guard let h = handlers[region.nodeID], h.scroll != nil || h.panZoom != nil else { return false }
            guard let innermost else { return true }
            return scene.spaceChain(region.scrollGroup).contains(innermost.groupId)
        }
        if let custom, let handlers = handlers[custom.nodeID] {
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
        requireMainActor()
        var target = magnify
        if event.phase == .began || target == nil {
            guard let region = latestScene?.hitRegion(at: event.location, spaces: currentSpaces(), where: { [handlers] in
                handlers[$0.nodeID]?.magnify != nil || handlers[$0.nodeID]?.panZoom != nil
            }), let handlers = handlers[region.nodeID] else { return false }
            target = MagnifyCapture(nodeID: region.nodeID, handler: handlers.magnify,
                                    panZoom: handlers.magnify == nil ? handlers.panZoom : nil)
        }
        guard let target else { return false }
        magnify = event.phase == .ended || event.phase == .cancelled ? nil : target
        if let handler = target.handler {
            handler(event)
        } else if let spec = target.panZoom {
            panZoom(spec, zoom: event.magnification, around: event.location)
        }
        return true
    }

    // MARK: - Menus

    /// Presents `PickerButton` menus (host installs an `NSMenu` presenter).
    public var onPresentMenu: (@MainActor @Sendable (MenuRequest) -> Void)?

    // MARK: - Text input portal

    /// `TextField` / `TextArea` currently edited through the host's native field editor.
    public private(set) var editingTextInputID: String?

    /// Host hook: show a native editor for the region.
    public var onBeginTextEditing: (@MainActor @Sendable (TextInputRegion) -> Void)?

    /// Host hook: tear down the native editor for the region id.
    public var onEndTextEditing: (@MainActor @Sendable (String) -> Void)?

    public func textInputRegion(id: String) -> TextInputRegion? {
        latestScene?.textInputRegions.first { $0.id == id }
    }

    /// Starts editing `id`: suppresses its GPU text (one layout pass) and asks the host for an editor.
    @discardableResult
    public func beginTextEditing(id: String) -> Bool {
        guard let region = textInputRegion(id: id) else { return false }
        let previous = editingTextInputID
        editingTextInputID = id
        holdScene()
        if let previous, previous != id { onEndTextEditing?(previous) }
        if previous != id { invalidate() }
        onBeginTextEditing?(region)
        return true
    }

    /// Forwards an edit from the native editor to the field's `onChange`.
    public func updateTextInput(id: String, text: String) {
        requireMainActor()
        published?.textInputs[id]?.onChange?(text)
    }

    /// Forwards Return from the native editor to the field's `onCommit`.
    public func commitTextInput(id: String, text: String) {
        requireMainActor()
        published?.textInputs[id]?.onCommit?(text)
    }

    /// Ends editing (blur, Escape, click outside); the GPU text reappears on the next pass.
    public func endTextEditing() {
        requireMainActor()
        guard let ended = editingTextInputID else { return }
        editingTextInputID = nil
        invalidate()
        onEndTextEditing?(ended)
    }
}
