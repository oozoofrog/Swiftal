import AppKit
import QuartzCore
import SwiftalCore
import os

@MainActor
public final class SwiftalMetalView: NSView, SwiftalSceneConsumer {
    public nonisolated let renderer: MetalBackgroundRenderer
    public var onViewportChange: ((Size2D, Float) -> Void)? {
        didSet { lastSize = nil; updateViewport() }
    }
    public var allowsWindowDrag = false
    public var acceptsFirstMouseClick = false
    public override var mouseDownCanMoveWindow: Bool { allowsWindowDrag }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsFirstMouseClick }

    /// Frame pacing & power budget for continuous GPU-driven motion.
    public var frameRatePolicy: FrameRatePolicy = .automatic {
        didSet {
            guard frameRatePolicy != oldValue else { return }
            reconcileDisplayLink()
        }
    }

    /// Host-level suspension flag (e.g. display sleep, inactive session, or load shedding).
    public var animationSuspended = false {
        didSet {
            guard animationSuspended != oldValue else { return }
            reconcileDisplayLink()
        }
    }

    /// True while the view is actively driving continuous GPU animation frames.
    public var isAnimating: Bool {
        visible && continuousAnimationRequested
    }

    /// Return true to consume the click, or false to let AppKit handle it.
    public var onPointerTap: ((Point2D) -> Bool)?
    public var onPointerMove: ((Point2D?) -> Void)?

    private let surface = CAMetalLayer()
    private let wakeScheduled = OSAllocatedUnfairLock(initialState: false)
    private var lastSize: Size2D?
    private var lastScale: Float = 0
    private var tracking: NSTrackingArea?
    private var link: CADisplayLink?
    private var dirty = true
    private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    @MainActor private final class Tick: NSObject {
        weak var view: SwiftalMetalView?
        @objc func fire(_ sender: CADisplayLink) {
            guard let view else { sender.invalidate(); return }
            view.drawIfNeeded(at: sender.targetTimestamp)
        }
    }

    public init(frame: NSRect = .zero, renderer: MetalBackgroundRenderer) {
        self.renderer = renderer
        super.init(frame: frame)
        surface.device = renderer.device
        surface.pixelFormat = .bgra8Unorm
        surface.framebufferOnly = true
        surface.isOpaque = false
        surface.presentsWithTransaction = false
        surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer = surface
        wantsLayer = true
        renderer.onDemand { [weak self] in
            guard let self else { return }
            let shouldDispatch = self.wakeScheduled.withLock { pending -> Bool in
                if pending { return false }
                pending = true
                return true
            }
            guard shouldDispatch else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.wakeScheduled.withLock { $0 = false }
                self.invalidateFrame()
            }
        }
    }

    public convenience init(device: MTLDevice?) throws {
        try self.init(renderer: MetalBackgroundRenderer(device: device))
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    public nonisolated func submit(scene: RenderScene) { renderer.submit(scene: scene) }
    public nonisolated func registerStream(_ stream: GPURingStream) { renderer.registerStream(stream) }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification,
                                                      object: window)
        }
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
                                                  object: nil)
        link?.invalidate()
        link = nil
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let target = Tick()
        target.view = self
        let display = displayLink(target: target, selector: #selector(Tick.fire(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        display.isPaused = true
        display.add(to: .main, forMode: .common)
        link = display
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(powerStateChanged(_:)),
            name: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil)
        updateViewport()
        invalidateFrame()
    }

    @objc private func visibilityChanged(_ notification: Notification) { invalidateFrame() }
    @objc private func powerStateChanged(_ notification: Notification) {
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        reconcileDisplayLink()
    }
    public override func viewDidHide() { super.viewDidHide(); invalidateFrame() }
    public override func viewDidUnhide() { super.viewDidUnhide(); invalidateFrame() }

    private var visible: Bool {
        window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor && !bounds.isEmpty
    }

    private var effectiveMotionFPS: Int {
        guard !animationSuspended, renderer.isAnimating else { return 0 }
        return frameRatePolicy.effectiveFPS(lowPowerMode: lowPowerMode)
    }

    private var continuousAnimationRequested: Bool {
        effectiveMotionFPS > 0
    }

    private func reconcileDisplayLink() {
        guard let link else { return }
        let wantsContinuous = continuousAnimationRequested
        let active = visible && (dirty || wantsContinuous)
        if active {
            if dirty {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            } else {
                let fps = Float(effectiveMotionFPS)
                link.preferredFrameRateRange = CAFrameRateRange(minimum: min(fps, 15), maximum: fps, preferred: fps)
            }
        }
        link.isPaused = !active
    }

    private func invalidateFrame() {
        dirty = true
        reconcileDisplayLink()
    }

    private func drawIfNeeded(at timestamp: CFTimeInterval) {
        SwiftalSignpost.event("VsyncTick")
        let wantsContinuous = continuousAnimationRequested
        if (dirty || wantsContinuous) && visible && renderer.render(to: surface, at: timestamp) {
            dirty = false
        }
        reconcileDisplayLink()
    }

    public override func layout() { super.layout(); updateViewport() }
    public override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); updateViewport() }
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateViewport()
    }

    private func updateViewport() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let size = Size2D(width: Float(bounds.width), height: Float(bounds.height))
        guard size != lastSize || Float(scale) != lastScale else { return }
        lastSize = size
        lastScale = Float(scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.contentsScale = scale
        surface.drawableSize = CGSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
        CATransaction.commit()
        invalidateFrame()
        onViewportChange?(size, lastScale)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
            .mouseMoved, .mouseEnteredAndExited, .enabledDuringMouseDrag], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func point(_ event: NSEvent) -> Point2D {
        let location = convert(event.locationInWindow, from: nil)
        return Point2D(x: Float(location.x - bounds.minX), y: Float(bounds.maxY - location.y))
    }

    public override func mouseDown(with event: NSEvent) {
        if onPointerTap?(point(event)) != true {
            super.mouseDown(with: event)
        }
    }
    public override func mouseEntered(with event: NSEvent) { onPointerMove?(point(event)) }
    public override func mouseMoved(with event: NSEvent) { onPointerMove?(point(event)) }
    public override func mouseDragged(with event: NSEvent) { onPointerMove?(point(event)) }
    public override func mouseExited(with event: NSEvent) { onPointerMove?(nil) }
}
