#if canImport(UIKit) && !os(macOS)
import UIKit
import SwiftalCore

/// A drawable backed by the same off-main-thread driver as the AppKit view.
@MainActor
public final class SwiftalMetalView: UIView {
    public override class var layerClass: AnyClass { CAMetalLayer.self }
    private var surface: CAMetalLayer { layer as! CAMetalLayer }
    public nonisolated let renderer: MetalBackgroundRenderer
    private var driver: MetalFrameDriver?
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

    deinit { driver?.stop() }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        driver?.stop()
        driver = nil
        let center = NotificationCenter.default
        center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
        center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
        guard let scene = window?.windowScene else { return }
        center.addObserver(self, selector: #selector(activate), name: UIScene.didActivateNotification, object: scene)
        center.addObserver(self, selector: #selector(deactivate), name: UIScene.willDeactivateNotification, object: scene)
        driver = MetalFrameDriver(view: self, renderer: renderer, layer: surface)
        setNeedsLayout()
        updatePolicy()
    }

    @objc private func activate() { updatePolicy() }
    @objc private func deactivate() { driver?.wake(.init(visible: false, fps: 0)) }

    private func updatePolicy() {
        let active = window?.windowScene?.activationState == .foregroundActive
        let fps = frameRatePolicy.effectiveFPS(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        driver?.wake(.init(visible: active && !isHidden && !bounds.isEmpty, fps: animationSuspended ? 0 : fps))
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let size = Size2D(width: Float(bounds.width), height: Float(bounds.height))
        let nextScale = max(1, traitCollection.displayScale)
        guard size != viewport || nextScale != scale else { return }
        viewport = size
        scale = nextScale
        updatePolicy()
        guard !bounds.isEmpty else { return }
        contentScaleFactor = scale
        surface.drawableSize = CGSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
        onViewportChange?(size, Float(scale))
    }
}
#endif
