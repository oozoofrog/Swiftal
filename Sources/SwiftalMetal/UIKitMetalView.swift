#if canImport(UIKit) && !os(macOS)
import UIKit
import SwiftalCore

/// Draws on the thread of its renderer, like the AppKit view.
@MainActor
public final class SwiftalMetalView: UIView {
    public override class var layerClass: AnyClass { CAMetalLayer.self }
    private var surface: CAMetalLayer { layer as! CAMetalLayer }
    public nonisolated let renderer: MetalBackgroundRenderer
    private var viewport = Size2D(width: 0, height: 0)
    private var scale: CGFloat = 0
    public var onViewportChange: ((Size2D, Float) -> Void)?
    public var frameRatePolicy: FrameRatePolicy = .automatic { didSet { updatePolicy() } }
    public var animationSuspended = false { didSet { updatePolicy() } }
    public override var isHidden: Bool { didSet { updatePolicy() } }

    public init(frame: CGRect = .zero, renderer: MetalBackgroundRenderer) {
        self.renderer = renderer
        super.init(frame: frame)
        isOpaque = false
        surface.device = renderer.device
        surface.pixelFormat = .bgra8Unorm
        surface.framebufferOnly = true
        surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var shown: RenderSurface?

    isolated deinit { hide() }

    private func hide() {
        if let shown { renderer.detach(shown) }
        shown = nil
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        hide()
        let center = NotificationCenter.default
        center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
        center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
        guard let scene = window?.windowScene else { return }
        center.addObserver(self, selector: #selector(activate), name: UIScene.didActivateNotification, object: scene)
        center.addObserver(self, selector: #selector(deactivate), name: UIScene.willDeactivateNotification, object: scene)
        let shown = RenderSurface(view: self, layer: surface, core: renderer.core)
        self.shown = shown
        renderer.attach(shown, size: drawableSize)
        setNeedsLayout()
        updatePolicy()
    }

    @objc private func activate() { updatePolicy() }
    @objc private func deactivate() {
        if let shown { renderer.setPolicy(visible: false, fps: 0, for: shown) }
    }

    private func updatePolicy() {
        guard let shown else { return }
        let active = window?.windowScene?.activationState == .foregroundActive
        let fps = frameRatePolicy.effectiveFPS(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        renderer.setPolicy(visible: active && !isHidden && !bounds.isEmpty, fps: animationSuspended ? 0 : fps, for: shown)
    }

    private var displayScale: CGFloat { max(1, traitCollection.displayScale) }
    private var drawableSize: CGSize {
        CGSize(width: ceil(bounds.width * displayScale), height: ceil(bounds.height * displayScale))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let size = Size2D(width: Float(bounds.width), height: Float(bounds.height))
        guard size != viewport || displayScale != scale else { return }
        viewport = size
        scale = displayScale
        // In a window only the render thread changes the size of the layer.
        if let shown { renderer.resize(shown, to: drawableSize) } else { surface.drawableSize = drawableSize }
        updatePolicy()
        guard !bounds.isEmpty else { return }
        contentScaleFactor = scale
        onViewportChange?(size, Float(scale))
    }
}
#endif
