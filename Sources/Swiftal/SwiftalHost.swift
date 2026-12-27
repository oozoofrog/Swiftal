import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
import SwiftalMetal

#if os(macOS)
import AppKit

/// Drop-in AppKit host view combining `SwiftalEngine` (background DSL/layout) and
/// `SwiftalMetalView` (background Metal encoding + demand-driven 120 Hz `CADisplayLink`).
///
/// Threading: AppKit events are routed to view handlers (`.onTap`, `.onPointer`, `.onDrag`,
/// `.onRightClick`, `.onScroll`, `.onMagnify`, control callbacks, `TextField` `onChange` / `onCommit`)
/// synchronously on the main actor. Host and engine callbacks (`onKeyDown`, `onKeyUp`, `onFlagsChanged`,
/// `onEscape`, `menuPresenter`, `engine.onScenePublished`) also run there. Layout and Metal encoding never do.
@MainActor
public final class SwiftalHostView: NSView, NSTextFieldDelegate, NSTextViewDelegate {
    public let metalView: SwiftalMetalView
    public let engine: SwiftalEngine

    private var compositor: WindowGlassCompositor?

    /// Opt into the experimental WindowServer pass for the first root window
    /// lens in a transparent scene. Leave disabled for shared texture backdrops.
    public var usesWindowCompositor: Bool {
        get { compositor != nil }
        set {
            guard newValue != usesWindowCompositor else { return }
            if newValue {
                compositor = WindowGlassCompositor()
                engine.hostFollowsScenes = compositor != nil
                if compositor != nil { wantsLayer = true; updateWindowGlass() }
            } else {
                compositor?.remove()
                compositor = nil
                engine.hostFollowsScenes = false
            }
        }
    }

    private func updateWindowGlass() {
        guard let compositor else { return }
        let face = engine.latestScene?.primitives.first { $0.isWindowGlass && $0.scrollGroup == 0 }
        compositor.update(in: self, face: face)
    }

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

    /// Key release (main thread). Return true to consume.
    public var onKeyUp: ((NSEvent) -> Bool)? {
        get { metalView.onKeyUp }
        set { metalView.onKeyUp = newValue }
    }

    /// Modifier key changes (main thread).
    public var onFlagsChanged: ((NSEvent) -> Void)? {
        get { metalView.onFlagsChanged }
        set { metalView.onFlagsChanged = newValue }
    }

    /// Replaces the default `NSMenu` presentation of `PickerButton` menus (main thread).
    /// Call `request.onSelect(index)` to choose an option.
    public var menuPresenter: ((MenuRequest) -> Void)?

    // MARK: Textures

    /// Texture registry shared by every renderer on this host's `SwiftalMetalContext`.
    public var textures: SwiftalTextureRegistry { metalView.renderer.textures }

    /// Uploads `image` for `ImageView(textureKey:)`. Older revisions are ignored. For a large image, `await textures.upload(_:for:)`
    /// keeps the main actor free.
    @discardableResult
    public func registerTexture(_ image: CGImage, for key: TextureKey) throws -> Bool {
        try textures.register(image, for: key)
    }

    @discardableResult
    public func registerTexture(_ texture: MTLTexture, for key: TextureKey) -> Bool {
        textures.register(texture, for: key)
    }

    // MARK: Scroll regions & transform groups

    public var scrollRegions: [ScrollRegionInfo] { engine.scrollRegions }
    public func scrollOffset(forRegion id: String) -> Point2D { engine.scrollOffset(forRegion: id) }
    public func setScrollOffset(_ offset: Point2D, forRegion id: String) { engine.setScrollOffset(offset, forRegion: id) }
    public func scrollBy(deltaX: Float = 0, deltaY: Float = 0, forRegion id: String) {
        engine.scrollBy(deltaX: deltaX, deltaY: deltaY, forRegion: id)
    }
    public var onScrollRegionChange: (@MainActor @Sendable (String, Point2D) -> Void)? {
        get { engine.onScrollRegionChange }
        set { engine.onScrollRegionChange = newValue }
    }

    /// Pans / zooms `TransformGroup(id:)` on the GPU (zero layout passes).
    public func setTransform(id: String, offset: Point2D, scale: Float = 1) {
        engine.setTransform(GroupTransform(offset: offset, scale: scale), forGroup: id)
    }
    public func transform(id: String) -> GroupTransform? { engine.transform(forGroup: id) }
    public var onTransformChange: (@MainActor @Sendable (String, GroupTransform) -> Void)? {
        get { engine.onTransformChange }
        set { engine.onTransformChange = newValue }
    }

    // MARK: 3D viewports & surfaces

    /// Replaces the camera of `Viewport3D(id:)` on the GPU (zero layout passes, no scene rebuild).
    public func setCamera3D(_ camera: Camera3D, forViewport id: String) { engine.setCamera3D(camera, forViewport: id) }

    /// Flies the camera of `transition.viewportID` (zero layout passes). Use a zero-duration timeline under
    /// Reduce Motion to snap. `completion` runs on the main actor unless superseded.
    public func playCameraTransition(_ transition: CameraTransition,
                                     completion: (@MainActor @Sendable () -> Void)? = nil) {
        engine.playCameraTransition(transition, completion: completion)
    }

    /// Places `Surface3D(id:)` / `Scene3D(id:)` (zero layout passes, no scene rebuild).
    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {
        engine.setSpatialTransform(transform, forLayer: id)
    }

    /// Flies `Surface3D(id:)` / `Scene3D(id:)` (zero layout passes). `completion` runs on the main actor.
    public func playSpatialTransition(_ transition: SpatialTransition,
                                      completion: (@MainActor @Sendable () -> Void)? = nil) {
        engine.playSpatialTransition(transition, completion: completion)
    }

    /// Shades the meshes of `Viewport3D(id:)` by depth.
    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {
        engine.setDebugDepthBuffer(enabled, forViewport: id)
    }

    public func camera(forViewport id: String) -> Camera3D? { engine.camera(forViewport: id) }
    public func spatialTransform(forLayer id: String) -> Transform3D? { engine.spatialTransform(forLayer: id) }

    // MARK: Text editing

    /// Id of the `TextField` / `TextArea` currently edited through the native AppKit editor.
    public var editingTextInputID: String? { engine.editingTextInputID }
    /// Native editor overlaid while a text input is focused (`NSTextField`, `NSSecureTextField`, or an
    /// `NSScrollView` hosting an `NSTextView`).
    public private(set) var activeTextEditor: NSView?
    public func beginTextEditing(id: String) { engine.beginTextEditing(id: id) }
    public func endTextEditing() { engine.endTextEditing() }

    public var focusedID: String? { engine.focusedID }
    public func setFocus(id: String?) {
        if id != nil && allowsKeyboardFocus { window?.makeFirstResponder(metalView) }
        engine.setFocus(id: id)
    }

    public var scrollOffsetY: Float { engine.scrollOffsetY }
    public var scrollContentHeight: Float { engine.scrollContentHeight }
    public var scrollViewportHeight: Float { engine.scrollViewportHeight }
    public var scrollOverflow: Float { engine.scrollOverflow }
    public var onScrollChange: (@MainActor @Sendable (Float) -> Void)? {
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

    public func performanceSnapshot() async -> SwiftalPerformanceSnapshot {
        let layoutPassCount = UInt64(engine.layoutPassCount)
        let lastLayoutMS = (engine.latestScene?.layoutDurationUs ?? 0) / 1000
        // The renderer counts frames also while the main actor is busy, so one moment there gives the time of the snapshot.
        let (render, (timestamp, process)) = await metalView.renderer.metrics {
            (GPUMotionClock.now(), SwiftalProcessProbe.sample())
        }
        return SwiftalPerformanceSnapshot(timestamp: timestamp, layoutPassCount: layoutPassCount, lastLayoutMS: lastLayoutMS,
                                          render: render, process: process)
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

    public func resourceSnapshot() async -> MetalResourceSnapshot { await metalView.renderer.resourceSnapshot() }
    public func frameTimingSnapshot() async -> FrameTimingSnapshot { await metalView.renderer.frameTimingSnapshot() }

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
        metalView.onPointerEvent = { [weak engine] event in engine?.handlePointer(event) ?? false }
        metalView.capturedCursor = { [weak engine] in engine?.capturedCursor }
        metalView.onRightClick = { [weak engine] point, modifiers in
            engine?.handleRightClick(at: point, modifiers: modifiers) ?? false
        }
        metalView.onScrollEvent = { [weak engine] event in engine?.handleScroll(event) ?? false }
        metalView.onMagnify = { [weak engine] event in engine?.handleMagnify(event) ?? false }
        metalView.onMouseDownBegin = { [weak self] _ in
            guard let self, self.engine.editingTextInputID != nil else { return }
            self.engine.endTextEditing()
        }
        engine.onPresentMenu = { [weak self] request in
            self?.presentMenu(request)
        }
        engine.onBeginTextEditing = { [weak self] region in
            self?.showEditor(region)
        }
        engine.onEndTextEditing = { [weak self] id in
            self?.hideEditor(id)
        }
        engine.onGeometryChange = { [weak self] in
            self?.repositionEditor()
            self?.positionRichEditors()
            self?.updateWindowGlass()
        }
    }

    /// View rect (top-leading origin) converted to this view's AppKit coordinates.
    private func appKitRect(_ r: Rect2D) -> NSRect {
        NSRect(x: CGFloat(r.x), y: bounds.height - CGFloat(r.maxY), width: CGFloat(r.width), height: CGFloat(r.height))
    }

    public override func layout() {
        super.layout()
        updateWindowGlass()
        repositionEditor()
        positionRichEditors()
    }

    private var richViews: [ObjectIdentifier: NSScrollView] = [:]

    private func positionRichEditors() {
        let placements = engine.richEditors
        guard !placements.isEmpty || !richViews.isEmpty else { return }
        let spaces = engine.currentSpaces()
        var old = richViews
        richViews.removeAll(keepingCapacity: true)
        for placement in placements {
            let key = ObjectIdentifier(placement.document)
            let scroll = old.removeValue(forKey: key) ?? placement.document.scrollView
            let space = spaces.indices.contains(Int(placement.group)) ? spaces[Int(placement.group)] : .identity
            let visible = space.visible(placement.frame.intersected(with: placement.clip))
            scroll.isHidden = visible.width <= 0 || visible.height <= 0
            if !scroll.isHidden { scroll.frame = appKitRect(visible) }
            if scroll.superview !== self { addSubview(scroll, positioned: .above, relativeTo: metalView) }
            richViews[key] = scroll
        }
        for scroll in old.values { scroll.removeFromSuperview() }
    }

    // MARK: Menus

    private final class MenuAction: NSObject {
        let onSelect: @MainActor @Sendable (Int) -> Void
        init(_ onSelect: @escaping @MainActor @Sendable (Int) -> Void) { self.onSelect = onSelect }
    }

    private func presentMenu(_ request: MenuRequest) {
        if let menuPresenter {
            menuPresenter(request)
            return
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let action = MenuAction(request.onSelect)
        for (index, title) in request.options.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(menuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = index == request.selectedIndex ? .on : .off
            item.representedObject = action
            menu.addItem(item)
        }
        let rect = appKitRect(request.frame)
        menu.minimumWidth = rect.width
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.minY), in: self)
    }

    @objc private func menuItemChosen(_ sender: NSMenuItem) {
        (sender.representedObject as? MenuAction)?.onSelect(sender.tag)
    }

    // MARK: Native text editor portal

    private var editingRegion: TextInputRegion?
    private var editorFontScale: Float = 0

    private func showEditor(_ region: TextInputRegion) {
        guard engine.editingTextInputID == region.id, editingRegion?.id != region.id else { return }
        removeEditorView()
        editingRegion = region
        editorFontScale = 0
        let editor: NSView
        let responder: NSResponder
        if region.isMultiline {
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = true
            scroll.backgroundColor = region.backgroundColor.nsColor
            let text = NSTextView()
            text.isRichText = false
            text.allowsUndo = true
            text.isVerticallyResizable = true
            text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]
            text.textContainer?.widthTracksTextView = true
            text.drawsBackground = true
            text.backgroundColor = region.backgroundColor.nsColor
            text.textColor = region.textColor.nsColor
            text.insertionPointColor = region.textColor.nsColor
            text.string = region.text
            text.delegate = self
            text.textContainerInset = NSSize(width: max(0, CGFloat(region.padding.width) - 5),
                                             height: CGFloat(region.padding.height))
            text.setAccessibilityIdentifier(region.id)
            scroll.documentView = text
            editor = scroll
            responder = text
        } else {
            let field = region.isSecure ? NSSecureTextField() : NSTextField()
            field.stringValue = region.text
            field.placeholderString = region.placeholder
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = true
            field.backgroundColor = region.backgroundColor.nsColor
            field.textColor = region.textColor.nsColor
            field.focusRingType = .none
            field.usesSingleLineMode = true
            field.lineBreakMode = .byClipping
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.delegate = self
            field.setAccessibilityIdentifier(region.id)
            editor = field
            responder = field
        }
        activeTextEditor = editor
        addSubview(editor, positioned: .above, relativeTo: metalView)
        repositionEditor()
        window?.makeFirstResponder(responder)
    }

    private func removeEditorView() {
        guard let editor = activeTextEditor else { return }
        // Clear first so end-editing delegate callbacks triggered by removal are ignored.
        activeTextEditor = nil
        editingRegion = nil
        if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: editor) {
            window.makeFirstResponder(allowsKeyboardFocus ? metalView : nil)
        }
        editor.removeFromSuperview()
    }

    private func hideEditor(_ id: String) {
        guard editingRegion?.id == id else { return }
        removeEditorView()
    }

    /// Keeps the editor aligned with its node through relayouts, scrolling and transform changes.
    private func repositionEditor() {
        guard let editor = activeTextEditor, let current = editingRegion else { return }
        let region = engine.textInputRegion(id: current.id) ?? current
        editingRegion = region
        let spaces = engine.currentSpaces()
        let space = Int(region.scrollGroup) < spaces.count ? spaces[Int(region.scrollGroup)] : .identity
        let visible = space.visible(region.frame.intersected(with: region.clipRect))
        editor.isHidden = visible.width <= 0 || visible.height <= 0
        if editorFontScale != space.scale {
            editorFontScale = space.scale
            let base = CoreTextMeasurer.makeCTFont(region.font) as NSFont
            let font = NSFont(descriptor: base.fontDescriptor, size: base.pointSize * CGFloat(space.scale)) ?? base
            (editor as? NSTextField)?.font = font
            ((editor as? NSScrollView)?.documentView as? NSTextView)?.font = font
        }
        let frame = space.toView(region.frame)
        if let field = editor as? NSTextField {
            let inset = CGFloat(region.padding.width * space.scale) - 2
            let height = field.intrinsicContentSize.height
            let outer = appKitRect(frame)
            field.frame = NSRect(x: outer.minX + inset, y: outer.midY - height / 2,
                                 width: max(1, outer.width - 2 * inset), height: height)
        } else {
            editor.frame = appKitRect(frame).insetBy(dx: 1, dy: 1)
        }
    }

    public func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === activeTextEditor,
              let id = editingRegion?.id else { return }
        engine.updateTextInput(id: id, text: field.stringValue)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === activeTextEditor, !textView.hasMarkedText(), let id = editingRegion?.id else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            engine.commitTextInput(id: id, text: (control as? NSTextField)?.stringValue ?? "")
            if engine.editingTextInputID == id { engine.endTextEditing() }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            engine.endTextEditing()
            return true
        }
        return false
    }

    public func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === activeTextEditor else { return }
        engine.endTextEditing()
    }

    public func textDidChange(_ notification: Notification) {
        guard let text = notification.object as? NSTextView, let id = editingRegion?.id,
              (activeTextEditor as? NSScrollView)?.documentView === text else { return }
        engine.updateTextInput(id: id, text: text.string)
    }

    public func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard (activeTextEditor as? NSScrollView)?.documentView === textView, !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            engine.endTextEditing()
            return true
        }
        return false
    }

    public func textDidEndEditing(_ notification: Notification) {
        guard let text = notification.object as? NSTextView,
              (activeTextEditor as? NSScrollView)?.documentView === text else { return }
        engine.endTextEditing()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }
}

private extension ColorRGBA {
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
    }
}
#endif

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
        numericStreams: [GPUNumericStream] = [],
        crtEnvelope: CRTEnvelope = .identity,
        screenEffect: CRTScreenEffect = .off,
        envelope: CRTEnvelope? = nil,
        transition: CRTTransition? = nil,
        scrollTransition: ScrollTransition? = nil,
        scrollOffsetY: Float = 0,
        focusedID: String? = nil,
        animationClock: Double = 0,
        textures: [TextureKey: CGImage] = [:],
        scrollOffsets: [String: Point2D] = [:],
        transforms: [String: GroupTransform] = [:],
        cameras: [String: Camera3D] = [:],
        spatialTransforms: [String: Transform3D] = [:],
        debugDepthViewports: Set<String> = [],
        device: MTLDevice? = MTLCreateSystemDefaultDevice()
    ) async throws -> (image: CGImage, scene: RenderScene, metrics: RenderMetrics) {
        // The pipelines and the uploads take time. Keep them off the main actor.
        let context = try SwiftalMetalContext.shared(for: device)
        // Registered into the context's shared registry, so live hosts on the same context see them too.
        for (key, image) in textures { try await context.textures.upload(image, for: key) }
        let renderer = try await MetalBackgroundRenderer(context: context)
        await MainActor.run {
            for stream in streams { renderer.registerStream(stream) }
            for stream in numericStreams { renderer.registerNumericStream(stream) }
        }
        let engine = await SwiftalEngine(
            root: root,
            consumer: renderer,
            viewport: viewport,
            scale: scale,
            clearColor: clearColor
        )
        let scene = await engine.buildScene()
        let image = try await renderer.renderOffscreen(scene: scene, streams: streams, numericStreams: numericStreams,
                                                 crtEnvelope: crtEnvelope,
                                                 screenEffect: screenEffect, envelope: envelope, transition: transition,
                                                 scrollTransition: scrollTransition, scrollOffsetY: scrollOffsetY,
                                                 focusedID: focusedID, animationClock: animationClock,
                                                 scrollOffsets: scrollOffsets, transforms: transforms,
                                                 cameras: cameras, spatialTransforms: spatialTransforms,
                                                 debugDepthViewports: debugDepthViewports)
        return (image, scene, await renderer.metrics)
    }
}
