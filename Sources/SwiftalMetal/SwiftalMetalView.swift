#if os(macOS)
import AppKit
import QuartzCore
import SwiftalCore

/// Pure-Metal AppKit view. Every callback below is invoked on the main thread (AppKit event delivery).
@MainActor
public final class SwiftalMetalView: NSView, SwiftalSceneConsumer, EarlySceneConsumer {
    public nonisolated let renderer: MetalBackgroundRenderer
    public var onViewportChange: ((Size2D, Float) -> Void)? {
        didSet { lastSize = nil; updateViewport() }
    }
    public var allowsKeyboardFocus = false
    public override var acceptsFirstResponder: Bool { allowsKeyboardFocus }
    public var onEscape: (() -> Void)?
    public var onKeyDown: ((NSEvent) -> Bool)?
    public var onFocusMove: ((Bool) -> Bool)?
    public var onActivate: (() -> Bool)?
    public var onAdjust: ((Int) -> Bool)?
    public var onScroll: ((Float) -> Void)?
    public var allowsWindowDrag = false
    public var acceptsFirstMouseClick = false
    public override var mouseDownCanMoveWindow: Bool { allowsWindowDrag }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsFirstMouseClick }

    /// Frame pacing & power budget for continuous GPU-driven motion.
    public var frameRatePolicy: FrameRatePolicy = .automatic {
        didSet {
            guard frameRatePolicy != oldValue else { return }
            invalidateFrame()
        }
    }

    /// Host-level suspension flag (e.g. display sleep, inactive session, or load shedding).
    public var animationSuspended = false {
        didSet {
            guard animationSuspended != oldValue else { return }
            invalidateFrame()
        }
    }

    /// True while the view is actively driving continuous GPU animation frames.
    public var isAnimating: Bool {
        visible && continuousAnimationRequested
    }

    /// Return true to consume the click, or false to let AppKit handle it.
    public var onPointerTap: ((Point2D) -> Bool)?
    public var onPointerMove: ((Point2D?) -> Void)?
    /// Full pointer stream (left button: began / changed / ended). Return true from `.began` to capture the
    /// pointer: subsequent drags and the mouse-up are delivered even outside the view until release.
    /// When set, `onPointerTap` still runs first on mouse-down (v0.6 tap semantics).
    public var onPointerEvent: ((PointerEvent) -> Bool)?
    /// Secondary click (right button or control-click). Return true to consume.
    public var onRightClick: ((Point2D, KeyModifiers) -> Bool)?
    /// Two-axis wheel / trackpad scroll. Return true to consume; false falls back to `onScroll` / primary scroll.
    public var onScrollEvent: ((ScrollEvent) -> Bool)?
    /// Trackpad pinch. Return true to consume.
    public var onMagnify: ((MagnifyEvent) -> Bool)?
    /// Key release. Return true to consume.
    public var onKeyUp: ((NSEvent) -> Bool)?
    /// Modifier key changes (shift, command, option, control).
    public var onFlagsChanged: ((NSEvent) -> Void)?
    /// Called before any mouse-down routing (used by the host to dismiss an active text editor).
    public var onMouseDownBegin: ((Point2D) -> Void)?
    /// Cursor to keep while a pointer capture is active (e.g. `.closedHand` while panning).
    public var capturedCursor: (() -> PointerCursor?)?
    private var pointerCaptured = false

    private let surface = CAMetalLayer()
    private var shown: RenderSurface?
    private var lastSize: Size2D?
    private var lastScale: Float = 0
    private var tracking: NSTrackingArea?
    private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    isolated deinit { hide() }

    private func hide() {
        if let shown { renderer.detach(shown) }
        shown = nil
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
    }

    public convenience init(device: MTLDevice?) throws {
        try self.init(renderer: MetalBackgroundRenderer(device: device))
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    public func beginUpdate() { renderer.beginUpdate() }
    public func endUpdate() { renderer.endUpdate() }
    public func submit(scene: RenderScene) { renderer.submit(scene: scene) }
    package func reservePlace() -> ScenePlace { renderer.reservePlace() }
    package func submit(_ prepared: any Sendable, at place: ScenePlace) { renderer.submit(prepared, at: place) }
    package func holdScene(at place: ScenePlace) { renderer.holdScene(at: place) }
    public func playScrollTransition(_ transition: ScrollTransition) {
        renderer.playScrollTransition(transition)
    }
    public func setScrollOffsetY(_ offset: Float) { renderer.setScrollOffsetY(offset) }
    public func setFocus(id: String?) { renderer.setFocus(id: id) }
    public func registerStream(_ stream: GPURingStream) { renderer.registerStream(stream) }
    public func registerNumericStream(_ stream: GPUNumericStream) { renderer.registerNumericStream(stream) }
    public func setScrollOffset(_ offset: Point2D, forRegion id: String) {
        renderer.setScrollOffset(offset, forRegion: id)
    }
    public func setTransform(_ transform: GroupTransform, forGroup id: String) {
        renderer.setTransform(transform, forGroup: id)
    }
    public func setCamera3D(_ camera: Camera3D, forViewport id: String) {
        renderer.setCamera3D(camera, forViewport: id)
    }
    public func playCameraTransition(_ transition: CameraTransition,
                                                 completion: (@MainActor @Sendable () -> Void)?) {
        renderer.playCameraTransition(transition, completion: completion)
    }
    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {
        renderer.setSpatialTransform(transform, forLayer: id)
    }
    public func playSpatialTransition(_ transition: SpatialTransition,
                                                  completion: (@MainActor @Sendable () -> Void)?) {
        renderer.playSpatialTransition(transition, completion: completion)
    }
    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {
        renderer.setDebugDepthBuffer(enabled, forViewport: id)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification,
                                                      object: window)
        }
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
                                                  object: nil)
        renderer.setGlassPointer(nil)
        hide()
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let shown = RenderSurface(view: self, layer: surface, core: renderer.core)
        self.shown = shown
        renderer.attach(shown, size: drawableSize)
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
        invalidateFrame()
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

    private func invalidateFrame() {
        let fps = animationSuspended ? 0 : frameRatePolicy.effectiveFPS(lowPowerMode: lowPowerMode)
        if let shown { renderer.setPolicy(visible: visible, fps: fps, for: shown) }
    }

    public override func layout() { super.layout(); updateViewport() }
    public override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); updateViewport() }
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateViewport()
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1 }
    private var drawableSize: CGSize {
        CGSize(width: ceil(bounds.width * backingScale), height: ceil(bounds.height * backingScale))
    }

    private func updateViewport() {
        let scale = backingScale
        let size = Size2D(width: Float(bounds.width), height: Float(bounds.height))
        guard size != lastSize || Float(scale) != lastScale else { return }
        lastSize = size
        lastScale = Float(scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.contentsScale = scale
        // In a window only the render thread changes the size of the layer.
        if let shown { renderer.resize(shown, to: drawableSize) } else { surface.drawableSize = drawableSize }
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

    private func point(_ event: NSEvent) -> Point2D { scenePoint(event.locationInWindow) }

    private func scenePoint(_ inWindow: NSPoint) -> Point2D {
        let location = convert(inWindow, from: nil)
        let display = Point2D(x: Float(location.x - bounds.minX), y: Float(bounds.maxY - location.y))
        return renderer.scenePoint(fromDisplay: display)
    }

    private var lastPointer = Point2D.zero

    private func pointerEvent(_ phase: PointerPhase, _ event: NSEvent, at location: Point2D) -> PointerEvent {
        let delta = Point2D(x: location.x - lastPointer.x, y: location.y - lastPointer.y)
        lastPointer = location
        return PointerEvent(phase: phase, location: location, delta: phase == .began ? .zero : delta, button: .left,
                            modifiers: KeyModifiers(event.modifierFlags), clickCount: event.clickCount)
    }

    public override func mouseDown(with event: NSEvent) {
        if allowsKeyboardFocus { window?.makeFirstResponder(self) }
        let location = point(event)
        onMouseDownBegin?(location)
        // Control-click is the macOS secondary click.
        if event.modifierFlags.contains(.control), let onRightClick,
           onRightClick(location, KeyModifiers(event.modifierFlags)) {
            return
        }
        renderer.setGlassPointer(location, pressed: true)
        let tapped = onPointerTap?(location) == true
        let captured = onPointerEvent?(pointerEvent(.began, event, at: location)) == true
        pointerCaptured = captured
        if captured { applyCursor(at: location) }
        if !tapped && !captured {
            super.mouseDown(with: event)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        let location = point(event)
        if pointerCaptured {
            renderer.setGlassPointer(location, pressed: true)
            _ = onPointerEvent?(pointerEvent(.changed, event, at: location))
            applyCursor(at: location)
        } else {
            updatePointer(location, pressed: true)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        guard pointerCaptured else {
            renderer.setGlassPointer(point(event))
            super.mouseUp(with: event)
            return
        }
        pointerCaptured = false
        let location = point(event)
        _ = onPointerEvent?(pointerEvent(.ended, event, at: location))
        updatePointer(location)
    }

    public override func rightMouseDown(with event: NSEvent) {
        let location = point(event)
        onMouseDownBegin?(location)
        if onRightClick?(location, KeyModifiers(event.modifierFlags)) != true {
            super.rightMouseDown(with: event)
        }
    }

    public override func otherMouseDown(with event: NSEvent) {
        onMouseDownBegin?(point(event))
        super.otherMouseDown(with: event)
    }

    public override func mouseEntered(with event: NSEvent) { updatePointer(point(event)) }
    public override func mouseMoved(with event: NSEvent) { updatePointer(point(event)) }
    public override func mouseExited(with event: NSEvent) {
        if pointerCaptured { renderer.setGlassPointer(nil) }
        else { updatePointer(nil) }
    }

    private func updatePointer(_ point: Point2D?, pressed: Bool = false) {
        renderer.setGlassPointer(point, pressed: pressed)
        if !pointerCaptured { applyCursor(at: point) }
        onPointerMove?(point)
    }

    private func applyCursor(at point: Point2D?) {
        let cursor = pointerCaptured ? capturedCursor?() : nil
        (cursor ?? point.flatMap { renderer.hitRegion(at: $0)?.cursor } ?? .arrow).nsCursor.set()
    }

    public override func scrollWheel(with event: NSEvent) {
        let location = point(event)
        let scale: Float = event.hasPreciseScrollingDeltas ? 1 : 16
        if let onScrollEvent {
            let wheel = ScrollEvent(location: location, deltaX: Float(event.scrollingDeltaX) * scale,
                                    deltaY: Float(event.scrollingDeltaY) * scale,
                                    isPrecise: event.hasPreciseScrollingDeltas,
                                    modifiers: KeyModifiers(event.modifierFlags))
            if onScrollEvent(wheel) {
                updatePointer(location)
                return
            }
        }
        guard let scene = renderer.submittedScene, scene.scrollOverflow > 0, scene.scrollViewport.contains(location) else {
            super.scrollWheel(with: event)
            return
        }
        let delta = -Float(event.scrollingDeltaY) * scale
        if let onScroll { onScroll(delta) } else { renderer.scrollBy(deltaY: delta) }
        updatePointer(location)
    }

    public override func magnify(with event: NSEvent) {
        let phase: PointerPhase = switch event.phase {
        case .began, .mayBegin: .began
        case .ended: .ended
        case .cancelled: .cancelled
        default: .changed
        }
        let pinch = MagnifyEvent(location: point(event), magnification: Float(event.magnification), phase: phase,
                                 modifiers: KeyModifiers(event.modifierFlags))
        if onMagnify?(pinch) != true { super.magnify(with: event) }
    }

    public override func keyUp(with event: NSEvent) {
        if onKeyUp?(event) != true { super.keyUp(with: event) }
    }

    public override func flagsChanged(with event: NSEvent) {
        onFlagsChanged?(event)
        super.flagsChanged(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        guard allowsKeyboardFocus else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 48: if onFocusMove?(event.modifierFlags.contains(.shift)) == true { return }
        case 36, 76, 49: if onActivate?() == true { return }
        case 123, 125: if onAdjust?(-1) == true { return }
        case 124, 126: if onAdjust?(1) == true { return }
        case 53: if let onEscape { onEscape(); return }
        default: break
        }
        if onKeyDown?(event) != true { super.keyDown(with: event) }
    }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }

    /// VoiceOver holds only references that end with their element, so the view keeps the elements. An element stays the
    /// same while its node is in the scene, which also keeps the place of the VoiceOver cursor.
    private var accessibleElements: [PanelElement] = []

    fileprivate var screenFrame: NSRect {
        let frame = convert(bounds, to: nil)
        return window?.convertToScreen(frame) ?? frame
    }

    public override func accessibilityChildren() -> [Any]? {
        guard let scene = renderer.submittedScene else { return [] }
        // Recessed `Surface3D` layers with an accessibility summary collapse to that single element.
        let nodes = scene.has3D ? scene.accessibleNodes(spaces: renderer.currentSpaces()) : scene.accessibilityNodes
        var known = Dictionary(accessibleElements.map { ($0.node.id, $0) }, uniquingKeysWith: { first, _ in first })
        accessibleElements = nodes.map { node in
            let element = known.removeValue(forKey: node.id) ?? PanelElement(node: node, view: self)
            element.node = node
            element.setAccessibilityElement(true)
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(node.role.appKitRole)
            element.setAccessibilityIdentifier(node.identifier)
            element.setAccessibilityLabel(node.label)
            element.setAccessibilityHelp(node.help)
            element.setAccessibilityEnabled(node.isEnabled)
            element.setAccessibilitySelected(node.isSelected)
            let isChoice = node.role == .checkBox || node.role == .radioButton
            element.setAccessibilityValue(node.value ?? (isChoice ? NSNumber(value: node.isSelected) : nil))
            return element
        }
        return accessibleElements
    }

    /// AppKit would take the first element at the point, which is the one at the back.
    public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        let view: any NSAccessibilityProtocol = self
        let elements = view.accessibilityChildren() as? [PanelElement] ?? []
        // AppKit asks on the main thread.
        let front = MainActor.assumeIsolated {
            window.flatMap { renderer.hitRegion(at: scenePoint($0.convertPoint(fromScreen: point)))?.nodeID }
        }
        return elements.first { $0.node.id == front } ?? elements.last { $0.accessibilityFrame().contains(point) }
            ?? super.accessibilityHitTest(point)
    }
}

private extension AccessibilityRole {
    var appKitRole: NSAccessibility.Role {
        switch self {
        case .button: .button
        case .checkBox: .checkBox
        case .radioButton: .radioButton
        case .staticText: .staticText
        case .header: NSAccessibility.Role(rawValue: "AXHeading")
        case .group: .group
        case .slider: .slider
        case .popUpButton: .popUpButton
        case .textField: .textField
        }
    }
}

extension KeyModifiers {
    /// Device-independent AppKit modifier flags mapped to Swiftal modifiers.
    public init(_ flags: NSEvent.ModifierFlags) {
        var value = KeyModifiers()
        if flags.contains(.shift) { value.insert(.shift) }
        if flags.contains(.command) { value.insert(.command) }
        if flags.contains(.option) { value.insert(.option) }
        if flags.contains(.control) { value.insert(.control) }
        self = value
    }
}

extension PointerCursor {
    /// AppKit cursor for this Swiftal cursor.
    @MainActor public var nsCursor: NSCursor {
        switch self {
        case .arrow: .arrow
        case .pointingHand: .pointingHand
        case .crosshair: .crosshair
        case .iBeam: .iBeam
        case .openHand: .openHand
        case .closedHand: .closedHand
        case .resizeLeftRight: .resizeLeftRight
        case .resizeUpDown: .resizeUpDown
        }
    }
}

private final class PanelElement: NSAccessibilityElement {
    weak var view: SwiftalMetalView?
    var node: AccessibilityNode

    init(node: AccessibilityNode, view: SwiftalMetalView) {
        self.node = node
        self.view = view
        super.init()
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(accessibilityPerformPress): return node.isEnabled && node.pressAction != nil
        case #selector(accessibilityPerformIncrement), #selector(accessibilityPerformDecrement):
            return node.isEnabled && node.adjustAction != nil
        default: return super.isAccessibilitySelectorAllowed(selector)
        }
    }

    override func accessibilityFrame() -> NSRect {
        guard let view else { return .zero }
        let (frame, clipRect, group) = (node.frame, node.clipRect, node.scrollGroup)
        // AppKit reads accessibility frames on the main thread.
        return MainActor.assumeIsolated {
            let renderer = view.renderer, place = view.screenFrame
            guard let rect = renderer.submittedScene?.visibleRect(frame, clipRect: clipRect, group: group, spaces: renderer.currentSpaces()),
                  rect.width > 0, rect.height > 0 else { return .zero }
            return NSRect(x: place.minX + CGFloat(rect.x), y: place.maxY - CGFloat(rect.maxY),
                          width: CGFloat(rect.width), height: CGFloat(rect.height))
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard node.isEnabled, let press = node.pressAction else { return false }
        // AppKit calls accessibility actions on the main thread.
        MainActor.assumeIsolated { press() }
        return true
    }

    private func adjust(_ delta: Int) -> Bool {
        guard node.isEnabled, let adjust = node.adjustAction else { return false }
        MainActor.assumeIsolated { adjust(delta) }
        return true
    }

    override func accessibilityPerformIncrement() -> Bool { adjust(1) }
    override func accessibilityPerformDecrement() -> Bool { adjust(-1) }
}
#endif
