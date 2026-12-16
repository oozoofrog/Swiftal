import AppKit
import Swiftal

/// Two independent windows draw the same registered texture. Only the front
/// window runs the glass pass. Neither window reads pixels from the desktop.
@MainActor
final class GlassDemoWindow: NSWindow, NSWindowDelegate {
    private let source: NSWindow
    private let surface: SwiftalMetalView
    private let compositor = WindowGlassCompositor()
    private var optics = GlassOptics()
    private var centers = GlassDemo.initial
    private var selected: Int?
    private var scale: Float = 2
    private static let key: TextureKey = "glass.background"

    init(context: SwiftalMetalContext) throws {
        let back = try MetalBackgroundRenderer(context: context)
        try back.textures.register(GlassDemo.background(.waves), for: Self.key)
        let sourceRect = NSRect(origin: .zero, size: GlassDemo.backdropSize)
        source = NSWindow(contentRect: sourceRect, styleMask: .borderless, backing: .buffered, defer: false)
        let image = SwiftalMetalView(frame: sourceRect, renderer: back)
        image.onViewportChange = { size, scale in
            var canvas = PrimitiveEmitter(bounds: .init(origin: .zero, size: size))
            canvas.image(rect: canvas.bounds, textureKey: Self.key)
            back.submit(scene: RenderScene(viewport: size, scale: scale, primitives: canvas.primitives))
        }
        source.contentView = image
        source.ignoresMouseEvents = true
        source.isReleasedWhenClosed = false
        source.hasShadow = false
        let bounds = NSRect(x: 0, y: 0, width: 800, height: 480 + BackdropBar.height)
        surface = try SwiftalMetalView(frame: bounds, renderer: MetalBackgroundRenderer(context: context))
        super.init(contentRect: bounds, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = "Swiftal — Liquid Glass"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isOpaque = false
        backgroundColor = .clear
        isMovableByWindowBackground = true
        let content = NSView(frame: bounds)
        content.wantsLayer = true
        content.addSubview(surface)
        optics.showBackdrop = compositor == nil
        surface.allowsWindowDrag = true
        surface.onViewportChange = { [weak self] _, scale in
            self?.scale = scale
            self?.redraw()
        }
        surface.onPointerEvent = { [weak self] event in self?.drag(event) ?? false }
        let bar = BackdropBar(hasCompositor: compositor != nil, settings: Signal(optics), tune: { [weak self] settings in
            guard let self else { return }
            let changed = optics.showBackdrop != settings.showBackdrop
            optics = settings
            if changed { positionBackdrop() }
            redraw()
        }) { image in
            try back.textures.register(image, for: Self.key)
        }
        let controls = try SwiftalHostView(root: bar, clearColor: ColorRGBA(hex: 0x101526), context: context)
        controls.frame = NSRect(x: 0, y: 0, width: 800, height: BackdropBar.height)
        controls.allowsKeyboardFocus = true
        content.addSubview(controls)
        contentView = content
        delegate = self
        center()
        makeKeyAndOrderFront(nil)
        positionBackdrop()
        redraw()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func positionBackdrop() {
        guard optics.showBackdrop, !isMiniaturized else { source.orderOut(nil); return }
        source.setFrameOrigin(NSPoint(x: frame.midX - source.frame.width / 2,
                                      y: frame.midY - source.frame.height / 2))
        source.order(.below, relativeTo: windowNumber)
    }

    private func redraw() {
        let backdrop = source.contentView.flatMap { WindowBackdrop(key: Self.key, source: $0, receiver: surface) }
        let size = Size2D(width: Float(surface.bounds.width), height: Float(surface.bounds.height))
        let scene = GlassDemo.scene(centers, scale: scale, optics: optics, windowSize: size, backdrop: backdrop)
        if let contentView {
            let face = optics.showBackdrop ? nil : scene.primitives.first(where: \.isWindowGlass)
            compositor?.update(in: contentView, face: face)
        }
        surface.submit(scene: scene)
    }

    func windowDidMove(_ notification: Notification) { redraw() }
    func windowDidBecomeKey(_ notification: Notification) {
        if optics.showBackdrop && !source.isVisible { positionBackdrop(); redraw() }
    }
    func windowDidResignKey(_ notification: Notification) { source.orderOut(nil); redraw() }
    func windowWillClose(_ notification: Notification) { source.close() }

    private func drag(_ event: PointerEvent) -> Bool {
        switch event.phase {
        case .began:
            selected = centers.indices.first { hypot(centers[$0] - event.location.x, 246 - event.location.y) <= 62 }
            return selected != nil
        case .changed:
            guard let i = selected else { return false }
            let lo = i == 0 ? 68 : centers[i-1] + 88
            let hi = i == 2 ? 732 : centers[i+1] - 88
            centers[i] = min(hi, max(lo, centers[i] + event.delta.x))
            if i != 1 && centers[1] == 400 { centers[2-i] = 800 - centers[i] }
            redraw()
        case .ended, .cancelled: selected = nil
        }
        return true
    }
}
