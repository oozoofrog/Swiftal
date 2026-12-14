import AppKit
import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
import SwiftalMetal

/// Drop-in AppKit host view combining `SwiftalEngine` (background DSL/layout) and
/// `SwiftalMetalView` (background Metal encoding + demand-driven 120 Hz `CADisplayLink`).
@MainActor
public final class SwiftalHostView: NSView {
    public let metalView: SwiftalMetalView
    public let engine: SwiftalEngine

    public var allowsKeyboardFocus: Bool {
        get { metalView.allowsKeyboardFocus }
        set { metalView.allowsKeyboardFocus = newValue }
    }

    public var onKeyDown: ((NSEvent) -> Bool)? {
        get { metalView.onKeyDown }
        set { metalView.onKeyDown = newValue }
    }

    public var onEscape: (() -> Void)? {
        get { metalView.onEscape }
        set { metalView.onEscape = newValue }
    }

    public var focusedID: String? { engine.focusedID }
    public func setFocus(id: String?) {
        if id != nil && allowsKeyboardFocus { window?.makeFirstResponder(metalView) }
        engine.setFocus(id: id)
    }

    public var scrollOffsetY: Float { engine.scrollOffsetY }
    public var scrollContentHeight: Float { engine.scrollContentHeight }
    public var scrollViewportHeight: Float { engine.scrollViewportHeight }
    public var scrollOverflow: Float { engine.scrollOverflow }
    public var onScrollChange: (@Sendable (Float) -> Void)? {
        get { engine.onScrollChange }
        set { engine.onScrollChange = newValue }
    }
    public func setScrollOffsetY(_ offset: Float) { engine.setScrollOffsetY(offset) }
    public func playScrollTransition(_ transition: ScrollTransition) { engine.playScrollTransition(transition) }
    public func scrollBy(deltaY: Float) { engine.scrollBy(deltaY: deltaY) }

    public func playCRTTransition(_ transition: CRTTransition,
                                  completion: (@MainActor @Sendable () -> Void)? = nil) {
        metalView.renderer.playCRTTransition(transition, completion: completion)
    }

    public func stopCRTTransition() { metalView.renderer.stopCRTTransition() }

    public var allowsWindowDrag: Bool {
        get { metalView.allowsWindowDrag }
        set { metalView.allowsWindowDrag = newValue }
    }

    public var acceptsFirstMouseClick: Bool {
        get { metalView.acceptsFirstMouseClick }
        set { metalView.acceptsFirstMouseClick = newValue }
    }

    public var frameRatePolicy: FrameRatePolicy {
        get { metalView.frameRatePolicy }
        set { metalView.frameRatePolicy = newValue }
    }

    public var animationSuspended: Bool {
        get { metalView.animationSuspended }
        set { metalView.animationSuspended = newValue }
    }

    public var isAnimating: Bool {
        metalView.isAnimating
    }

    public func performanceSnapshot() -> SwiftalPerformanceSnapshot {
        SwiftalPerformanceSnapshot(
            timestamp: GPUMotionClock.now(),
            layoutPassCount: UInt64(engine.layoutPassCount),
            lastLayoutMS: (engine.latestScene?.layoutDurationUs ?? 0) / 1000,
            render: metalView.renderer.metrics,
            process: SwiftalProcessProbe.sample()
        )
    }

    public override var mouseDownCanMoveWindow: Bool { allowsWindowDrag }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsFirstMouseClick }

    public func updateClearColor(_ color: ColorRGBA) {
        engine.updateClearColor(color)
    }

    public func setScreenEffect(_ effect: CRTScreenEffect) {
        metalView.renderer.setScreenEffect(effect)
    }

    public func setCRTEnvelope(_ envelope: CRTEnvelope) {
        metalView.renderer.setCRTEnvelope(envelope)
    }

    public convenience init<Root: SwiftalView>(
        root: Root,
        clearColor: ColorRGBA = .ground,
        device: MTLDevice? = MTLCreateSystemDefaultDevice()
    ) throws {
        try self.init(clearColor: clearColor, device: device) { root }
    }

    public func resourceSnapshot() -> MetalResourceSnapshot { metalView.renderer.resourceSnapshot() }
    public func frameTimingSnapshot() -> FrameTimingSnapshot { metalView.renderer.frameTimingSnapshot() }

    public func releaseResources(_ policy: ResourceReleasePolicy = .transient) async {
        await metalView.renderer.releaseResources(policy)
    }

    public convenience init<Root: SwiftalView>(
        root: Root, clearColor: ColorRGBA = .ground, context: SwiftalMetalContext
    ) throws {
        try self.init(clearColor: clearColor, context: context) { root }
    }

    public convenience init<Root: SwiftalView>(
        clearColor: ColorRGBA = .ground, context: SwiftalMetalContext,
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) throws {
        try self.init(clearColor: clearColor, renderer: MetalBackgroundRenderer(context: context), content: content)
    }

    public convenience init<Root: SwiftalView>(
        clearColor: ColorRGBA = .ground,
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) throws {
        try self.init(clearColor: clearColor, renderer: MetalBackgroundRenderer(device: device), content: content)
    }

    private init<Root: SwiftalView>(
        clearColor: ColorRGBA, renderer: MetalBackgroundRenderer,
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) {
        let metalView = SwiftalMetalView(frame: .zero, renderer: renderer)
        let engine = SwiftalEngine(
            consumer: metalView,
            viewport: Size2D(width: 800, height: 600),
            scale: Float(NSScreen.main?.backingScaleFactor ?? 2),
            clearColor: clearColor,
            content: content
        )
        self.metalView = metalView
        self.engine = engine
        super.init(frame: .zero)
        metalView.frame = bounds
        metalView.autoresizingMask = [.width, .height]
        addSubview(metalView)
        metalView.onViewportChange = { [weak engine] size, scale in
            guard size.width > 0, size.height > 0 else { return }
            engine?.setViewport(size, scale: scale)
        }
        metalView.onScroll = { [weak engine] delta in engine?.scrollBy(deltaY: delta) }
        metalView.onFocusMove = { [weak engine] backwards in engine?.moveFocus(backwards: backwards) ?? false }
        metalView.onActivate = { [weak engine] in engine?.activateFocus() ?? false }
        metalView.onAdjust = { [weak engine] delta in engine?.adjustFocus(delta) ?? false }
        metalView.onPointerTap = { [weak engine] point in
            engine?.handleTap(at: point) ?? false
        }
        metalView.onPointerMove = { [weak engine] point in
            engine?.handleHover(at: point)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }
}

/// Point-in-time performance telemetry snapshot combining Swiftal's layout engine,
/// Metal renderer counters, and macOS process CPU/instruction accounting.
public struct SwiftalPerformanceSnapshot: Equatable, Sendable, Codable {
    public let timestamp: Double
    public let layoutPassCount: UInt64
    public let lastLayoutMS: Double
    public let render: RenderMetrics
    public let process: SwiftalProcessMetrics?

    public init(timestamp: Double, layoutPassCount: UInt64, lastLayoutMS: Double,
                render: RenderMetrics, process: SwiftalProcessMetrics?) {
        self.timestamp = timestamp
        self.layoutPassCount = layoutPassCount
        self.lastLayoutMS = lastLayoutMS
        self.render = render
        self.process = process
    }
}

/// Measured interval report between two `SwiftalPerformanceSnapshot` readings.
public struct SwiftalPerformanceDelta: Equatable, Sendable, Codable {
    public let durationSeconds: Double
    public let deliveredFPS: Double
    public let layoutPassesPerSecond: Double
    public let gpuOnlyFramesPerSecond: Double
    public let gpuOnlyRatio: Double?
    public let slotRebuilds: UInt64
    public let textCacheHitRate: Double?
    public let lastEncodeMS: Double
    public let lastGPUMS: Double
    public let cpuPercent: Double?
    public let userCPUPercent: Double?
    public let systemCPUPercent: Double?
    public let instructionsPerSecond: Double?
    public let cyclesPerSecond: Double?
    public let wakeupsPerSecond: Double?
    public let physicalFootprintMB: Double?

    public static func between(_ start: SwiftalPerformanceSnapshot, _ end: SwiftalPerformanceSnapshot) -> Self {
        let dt = max(1e-6, end.timestamp - start.timestamp)
        let frames = end.render.frameCounter >= start.render.frameCounter
            ? end.render.frameCounter - start.render.frameCounter : 0
        let layouts = end.layoutPassCount >= start.layoutPassCount
            ? end.layoutPassCount - start.layoutPassCount : 0
        let gpuOnly = end.render.gpuOnlyFrames >= start.render.gpuOnlyFrames
            ? end.render.gpuOnlyFrames - start.render.gpuOnlyFrames : 0
        let layoutDriven = end.render.layoutDrivenFrames >= start.render.layoutDrivenFrames
            ? end.render.layoutDrivenFrames - start.render.layoutDrivenFrames : 0
        let rebuilds = end.render.slotRebuilds >= start.render.slotRebuilds
            ? end.render.slotRebuilds - start.render.slotRebuilds : 0
        let batchReuse = end.render.textBatchReuses >= start.render.textBatchReuses
            ? end.render.textBatchReuses - start.render.textBatchReuses : 0
        let shapeHits = end.render.shapedLineHits >= start.render.shapedLineHits
            ? end.render.shapedLineHits - start.render.shapedLineHits : 0
        let shapeMisses = end.render.shapedLineMisses >= start.render.shapedLineMisses
            ? end.render.shapedLineMisses - start.render.shapedLineMisses : 0
        let totalMode = gpuOnly + layoutDriven
        let totalText = batchReuse + shapeHits + shapeMisses

        var cpuPct: Double?, userPct: Double?, sysPct: Double?
        var instRate: Double?, cycRate: Double?, wkRate: Double?, memMB: Double?
        if let p0 = start.process, let p1 = end.process {
            let du = max(0, p1.userSeconds - p0.userSeconds)
            let ds = max(0, p1.systemSeconds - p0.systemSeconds)
            userPct = (du / dt) * 100
            sysPct = (ds / dt) * 100
            cpuPct = ((du + ds) / dt) * 100
            if p1.instructions >= p0.instructions { instRate = Double(p1.instructions - p0.instructions) / dt }
            if p1.cycles >= p0.cycles { cycRate = Double(p1.cycles - p0.cycles) / dt }
            if p1.interruptWakeups >= p0.interruptWakeups { wkRate = Double(p1.interruptWakeups - p0.interruptWakeups) / dt }
            memMB = p1.physicalFootprintMB
        }
        return Self(
            durationSeconds: dt,
            deliveredFPS: Double(frames) / dt,
            layoutPassesPerSecond: Double(layouts) / dt,
            gpuOnlyFramesPerSecond: Double(gpuOnly) / dt,
            gpuOnlyRatio: totalMode > 0 ? Double(gpuOnly) / Double(totalMode) : nil,
            slotRebuilds: rebuilds,
            textCacheHitRate: totalText > 0 ? Double(batchReuse + shapeHits) / Double(totalText) : nil,
            lastEncodeMS: end.render.cpuEncodeMS,
            lastGPUMS: end.render.gpuMS,
            cpuPercent: cpuPct,
            userCPUPercent: userPct,
            systemCPUPercent: sysPct,
            instructionsPerSecond: instRate,
            cyclesPerSecond: cycRate,
            wakeupsPerSecond: wkRate,
            physicalFootprintMB: memMB
        )
    }

    public var summary: String {
        let gpuPct = gpuOnlyRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a"
        let textPct = textCacheHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
        var parts = [
            String(format: "%.1f fps", deliveredFPS),
            String(format: "layout %.1f/s", layoutPassesPerSecond),
            "gpu-only \(gpuPct)",
            "rebuilds \(slotRebuilds)",
            "text-cache \(textPct)",
            String(format: "encode %.3f ms", lastEncodeMS),
            String(format: "gpu %.3f ms", lastGPUMS),
        ]
        if let cpuPercent, let instructionsPerSecond, let wakeupsPerSecond {
            parts.append(String(format: "cpu %.2f%% (%.1fM inst/s, %.1f wk/s)",
                                cpuPercent, instructionsPerSecond / 1e6, wakeupsPerSecond))
        }
        return parts.joined(separator: " | ")
    }
}

/// Headless Metal snapshot helper for deterministic visual inspection, fixtures, and tests.
public enum SwiftalSnapshot {
    public static func render<Root: SwiftalView>(
        root: Root,
        viewport: Size2D,
        scale: Float = 2,
        clearColor: ColorRGBA = .ground,
        streams: [GPURingStream] = [],
        crtEnvelope: CRTEnvelope = .identity,
        screenEffect: CRTScreenEffect = .off,
        envelope: CRTEnvelope? = nil,
        transition: CRTTransition? = nil,
        scrollTransition: ScrollTransition? = nil,
        scrollOffsetY: Float = 0,
        focusedID: String? = nil,
        animationClock: Double = 0,
        device: MTLDevice? = MTLCreateSystemDefaultDevice()
    ) throws -> (image: CGImage, scene: RenderScene, metrics: RenderMetrics) {
        let renderer = try MetalBackgroundRenderer(device: device)
        for stream in streams { renderer.registerStream(stream) }
        let engine = SwiftalEngine(
            root: root,
            consumer: renderer,
            viewport: viewport,
            scale: scale,
            clearColor: clearColor
        )
        let scene = engine.buildSceneSync(viewport: viewport, scale: scale, clearColor: clearColor)
        let image = try renderer.renderOffscreen(scene: scene, streams: streams, crtEnvelope: crtEnvelope,
                                                 screenEffect: screenEffect, envelope: envelope, transition: transition,
                                                 scrollTransition: scrollTransition, scrollOffsetY: scrollOffsetY,
                                                 focusedID: focusedID, animationClock: animationClock)
        return (image, scene, renderer.metrics)
    }
}
