import Foundation
import os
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
        var offset: Float = 0
        var scroll: ScrollTransition?
        var currentOffset: Float { scroll?.offset(at: GPUMotionClock.now()) ?? offset }
        var focusedID: String?
        var onScrollChange: (@Sendable (Float) -> Void)?
        var passCount = 0
    }

    private struct Subscription {
        let source: any InvalidationSource
        let token: UInt64
    }

    private struct PassOutput {
        let scene: RenderScene
        let handlers: [UInt64: InteractionHandlers]
        let streams: [GPURingStream]
    }

    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let root: AnySwiftalView
    private let measurer: any TextMeasurer
    private let shared: OSAllocatedUnfairLock<Shared>

    // Confined to `queue`.
    private var revision: UInt64 = 0
    private var registeredStreamIDs: Set<UInt32> = []
    private var subscriptions: [ObjectIdentifier: Subscription] = [:]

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
        self.queue = DispatchQueue(label: Self.layoutQueueLabel, qos: .userInteractive, autoreleaseFrequency: .workItem)
        self.shared = OSAllocatedUnfairLock(initialState: Shared(
            viewport: viewport, scale: scale, clearColor: clearColor, consumer: consumer
        ))
        queue.setSpecific(key: queueKey, value: 1)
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

    deinit {
        for subscription in subscriptions.values {
            subscription.source.removeInvalidationObserver(subscription.token)
        }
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
        queue.async { [self] in registeredStreamIDs.removeAll() }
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
            queue.async { [self] in drain() }
        }
    }

    /// Suspends until every pass scheduled so far (including coalesced follow-ups) has been published.
    public func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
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
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return passAndPublish()
        }
        let result = OSAllocatedUnfairLock<RenderScene?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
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
        dispatchPrecondition(condition: .onQueue(queue))
        let (viewport, scale, clearColor) = shared.withLock { ($0.viewport, $0.scale, $0.clearColor) }
        let output = runPass(viewport: viewport, scale: scale, clearColor: clearColor)
        let (consumer, callback, offset) = shared.withLock { state in
            let oldOffset = state.offset
            state.scene = output.scene
            state.offset = min(state.offset, output.scene.scrollOverflow)
            state.scroll = state.scroll?.clamped(to: output.scene.scrollOverflow)
            if let id = state.focusedID, !output.scene.accessibilityNodes.contains(where: { $0.focusID == id && $0.isEnabled }) {
                state.focusedID = nil
            }
            state.handlers = output.handlers
            state.passCount += 1
            return (state.consumer, oldOffset == state.offset ? nil : state.onScrollChange, state.offset)
        }
        if let consumer {
            for stream in output.streams where registeredStreamIDs.insert(stream.id).inserted {
                consumer.registerStream(stream)
            }
            consumer.submit(scene: output.scene)
            if let focusedID { consumer.setFocus(id: focusedID) }
            if let transition = shared.withLock({ $0.scroll }) {
                consumer.playScrollTransition(transition)
            } else if scrollOffsetY > 0 {
                consumer.setScrollOffsetY(scrollOffsetY)
            }
        }
        callback?(offset)
        return output.scene
    }

    private func runPass(viewport: Size2D, scale: Float, clearColor: ColorRGBA) -> PassOutput {
        let signpost = SwiftalSignpost.begin("Layout")
        defer { SwiftalSignpost.end("Layout", signpost) }
        let start = DispatchTime.now().uptimeNanoseconds
        let emitter = Emitter()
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

        revision &+= 1
        let elapsedUs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
        let scene = RenderScene(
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
            scrollContentHeight: emitter.scrollContentHeight
        )
        return PassOutput(scene: scene, handlers: emitter.handlers, streams: emitter.streams)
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

    // MARK: - Interaction

    public var scrollOffsetY: Float { shared.withLock { $0.currentOffset } }
    public var scrollContentHeight: Float { latestScene?.scrollContentHeight ?? 0 }
    public var scrollViewportHeight: Float { latestScene?.scrollViewport.height ?? 0 }
    public var scrollOverflow: Float { latestScene?.scrollOverflow ?? 0 }
    public var onScrollChange: (@Sendable (Float) -> Void)? {
        get { shared.withLock { $0.onScrollChange } }
        set { shared.withLock { $0.onScrollChange = newValue } }
    }

    public func playScrollTransition(_ transition: ScrollTransition) {
        let (consumer, bounded) = shared.withLock { state in
            let bounded = transition.clamped(to: state.scene?.scrollOverflow ?? 0)
            state.scroll = bounded
            return (state.consumer, bounded)
        }
        consumer?.playScrollTransition(bounded)
    }

    public func scrollBy(deltaY: Float) { updateScroll { $0 + deltaY } }

    public func setScrollOffsetY(_ offset: Float) { updateScroll { _ in offset } }

    private func updateScroll(_ update: @Sendable (Float) -> Float) {
        let (consumer, callback, value) = shared.withLock { state in
            let current = state.currentOffset
            let value = min(state.scene?.scrollOverflow ?? 0, max(0, update(current)))
            let changed = value != current
            state.scroll = nil
            state.offset = value
            return (state.consumer, changed ? state.onScrollChange : nil, value)
        }
        consumer?.setScrollOffsetY(value)
        callback?(value)
    }

    public var focusedID: String? { shared.withLock { $0.focusedID } }

    private var focusedNode: AccessibilityNode? {
        shared.withLock { state in
            guard let id = state.focusedID else { return nil }
            return state.scene?.accessibilityNodes.first { $0.focusID == id && $0.isEnabled }
        }
    }

    public func setFocus(id: String?) {
        let consumer = shared.withLock { state in
            state.focusedID = id.flatMap { key in
                state.scene?.accessibilityNodes.contains { $0.focusID == key && $0.isEnabled } == true ? key : nil
            }
            return state.consumer
        }
        if let node = focusedNode, node.scrollGroup > 0 {
            let minOffset = node.frame.maxY - node.clipRect.maxY
            let maxOffset = node.frame.minY - node.clipRect.minY
            setScrollOffsetY(min(maxOffset, max(minOffset, scrollOffsetY)))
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

    /// Routes a tap through `RenderScene.hitTest(_:)` (zIndex, paint order, clip) to the topmost
    /// region's tap handler. Returns `false` when nothing tappable is hit. Thread-safe; the handler
    /// runs synchronously on the calling thread.
    @discardableResult
    public func handleTap(at point: Point2D) -> Bool {
        let (scene, handlers, offset) = shared.withLock { ($0.scene, $0.handlers, $0.currentOffset) }
        guard let scene, let nodeID = scene.hitTest(point, scrollOffsetY: offset), let action = handlers[nodeID]?.tap else {
            return false
        }
        action()
        return true
    }

    /// Updates hover state for a pointer position (`nil` = pointer left). Only the topmost hit region
    /// is considered; enter / exit callbacks fire on the calling thread. Returns whether a hover target is active.
    @discardableResult
    public func handleHover(at point: Point2D?) -> Bool {
        let (scene, handlers, offset) = shared.withLock { ($0.scene, $0.handlers, $0.currentOffset) }
        let target: Hovered? = if let point, let scene, let nodeID = scene.hitTest(point, scrollOffsetY: offset),
                                  let handler = handlers[nodeID]?.hover {
            Hovered(nodeID: nodeID, handler: handler)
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
}
