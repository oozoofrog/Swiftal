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

    public init<Root: SwiftalView>(
        root: Root,
        clearColor: ColorRGBA = .ground,
        device: MTLDevice? = MTLCreateSystemDefaultDevice()
    ) throws {
        let renderer = try MetalBackgroundRenderer(device: device)
        let metalView = SwiftalMetalView(frame: .zero, renderer: renderer)
        let engine = SwiftalEngine(
            root: root,
            consumer: metalView,
            viewport: Size2D(width: 800, height: 600),
            scale: Float(NSScreen.main?.backingScaleFactor ?? 2),
            clearColor: clearColor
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
        metalView.onPointerTap = { [weak engine] point in
            _ = engine?.handleTap(at: point)
        }
        metalView.onPointerMove = { [weak engine] point in
            engine?.handleHover(at: point)
        }
    }

    public convenience init<Root: SwiftalView>(
        clearColor: ColorRGBA = .ground,
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) throws {
        let renderer = try MetalBackgroundRenderer(device: device)
        let metalView = SwiftalMetalView(frame: .zero, renderer: renderer)
        let engine = SwiftalEngine(
            consumer: metalView,
            viewport: Size2D(width: 800, height: 600),
            scale: Float(NSScreen.main?.backingScaleFactor ?? 2),
            clearColor: clearColor,
            content: content
        )
        try self.init(metalView: metalView, engine: engine)
    }

    private init(metalView: SwiftalMetalView, engine: SwiftalEngine) throws {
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
        metalView.onPointerTap = { [weak engine] point in
            _ = engine?.handleTap(at: point)
        }
        metalView.onPointerMove = { [weak engine] point in
            engine?.handleHover(at: point)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }
}

/// Headless Metal snapshot helper for deterministic visual inspection, fixtures, and tests.
public enum SwiftalSnapshot {
    public static func render<Root: SwiftalView>(
        root: Root,
        viewport: Size2D,
        scale: Float = 2,
        clearColor: ColorRGBA = .ground,
        streams: [GPURingStream] = [],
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
        let image = try renderer.renderOffscreen(scene: scene, streams: streams)
        return (image, scene, renderer.metrics)
    }
}
