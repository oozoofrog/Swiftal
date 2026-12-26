import AppKit
import Swiftal
import Testing

@MainActor struct WindowGlassTests {
    let bounds = Rect2D(width: 160, height: 96)

    @Test func windowGlassMappingAndClipping() throws {
        var canvas = PrimitiveEmitter(bounds: bounds)
        let source = WindowBackdrop(key: "test.background", frame: .init(x: -40, y: 24, width: 200, height: 120))
        canvas.windowGlass(.init(.clear), in: bounds, cornerRadius: 14, backdrop: source)
        let image = try #require(canvas.primitives.first)
        #expect(image.kind == .image && image.streamID == source.key.id)
        #expect(image.clipRect == Rect2D(y: 24, width: 160, height: 72))
        #expect(image.param0 == 0.2 && image.param1 == -0.2 && image.param2 == 0.8 && image.param3 == 0.8)
        let face = try #require(canvas.primitives.last)
        #expect(face.isWindowGlass && face.glassProfile == .macOSClear && face.param3 == 1)
        #expect(WindowGlass(refractiveIndex: 1).displacementScale == 0)
        #expect(WindowGlass(refractiveIndex: 2.5).displacementScale > 1)
        var empty = PrimitiveEmitter(bounds: bounds)
        empty.windowGlass(.init(strength: 0), in: bounds, cornerRadius: 0,
                          backdrop: .init(key: "empty", frame: .zero))
        #expect(empty.primitives.isEmpty)
    }

    @Test func zeroStrengthKeepsOnlyTheSharedImage() {
        var canvas = PrimitiveEmitter(bounds: bounds)
        canvas.windowGlass(.init(strength: 0), in: bounds, cornerRadius: 12,
                           backdrop: .init(key: "grid", frame: bounds))
        #expect(canvas.primitives.map(\.kind) == [.image])
        canvas.windowGlass(.init(), in: .zero, cornerRadius: 12)
        #expect(canvas.primitives.count == 1)
    }

    @Test func windowGlassAlphaAndDisplacement() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let renderer = try MetalBackgroundRenderer()
        func draw(_ material: WindowGlass, stripes: Bool = false) async throws -> NSBitmapImageRep {
            var canvas = PrimitiveEmitter(bounds: bounds)
            if stripes {
                for i in 0..<20 {
                    canvas.roundedRect(.init(x: Float(i * 8), width: 8, height: 96),
                                       fill: i.isMultiple(of: 2) ? .white : .black, cornerRadius: 0)
                }
            }
            canvas.windowGlass(material, in: bounds, cornerRadius: 18)
            let scene = RenderScene(viewport: bounds.size, scale: 1, clearColor: .clear, primitives: canvas.primitives)
            return try await NSBitmapImageRep(cgImage: renderer.renderOffscreen(scene: scene))
        }
        let transparent = try await draw(.init(.clear, tint: .clear))
        #expect(transparent.colorAt(x: 80, y: 48)?.alphaComponent == 0)
        #expect(transparent.colorAt(x: 0, y: 0)?.alphaComponent == 0)
        #expect(try #require(transparent.colorAt(x: 80, y: 0)).alphaComponent > 0.1)
        let regular = try await draw(.init())
        #expect(try #require(regular.colorAt(x: 80, y: 48)).alphaComponent > 0.3)
        let flat = try await draw(.init(refractiveIndex: 1, blurRadius: 0, tint: .clear, specular: 0), stripes: true)
        let bent = try await draw(.init(refractiveIndex: 1.5, blurRadius: 0, tint: .clear, specular: 0), stripes: true)
        let blurred = try await draw(.init(refractiveIndex: 1, blurRadius: 12, tint: .clear, specular: 0), stripes: true)
        let difference = (1...14).filter { flat.colorAt(x: $0, y: 48) != bent.colorAt(x: $0, y: 48) }
        #expect(difference.count >= 3)
        #expect(flat.colorAt(x: 84, y: 48) == bent.colorAt(x: 84, y: 48))
        #expect(try #require(flat.colorAt(x: 84, y: 48)).redComponent > 0.95)
        #expect(try #require(blurred.colorAt(x: 84, y: 48)).redComponent < 0.8)
    }
}

extension WindowGlassTests {
    @MainActor @Test func windowCompositorTracksAndRemovesLens() throws {
        #if DEBUG || SWIFTAL_EXPERIMENTAL_COMPOSITOR
        guard #available(macOS 26, *), let compositor = WindowGlassCompositor(),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
              !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else { return }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
        view.wantsLayer = true
        let root = try #require(view.layer)
        let foreground = CALayer()
        root.addSublayer(foreground)
        var canvas = PrimitiveEmitter(bounds: bounds)
        canvas.windowGlass(.init(.clear), in: bounds, cornerRadius: 14)
        var face = try #require(canvas.primitives.first)
        compositor.update(in: view, face: face)
        let lens = try #require(root.sublayers?.first)
        #expect(lens.name == "Swiftal.WindowGlass")
        #expect(lens.frame == CGRect(x: 0, y: 164, width: 160, height: 96))
        face.frame = .init(x: 10, y: 7, width: 300, height: 200)
        face.cornerRadius = 24
        face.opacity = 0.5
        compositor.update(in: view, face: face)
        #expect(root.sublayers?.count == 2)
        #expect(lens.frame == CGRect(x: 10, y: 53, width: 300, height: 200))
        #expect(lens.cornerRadius == 24 && lens.opacity == 0.5)
        compositor.update(in: view, face: nil)
        #expect(root.sublayers == [foreground])
        #else
        #expect(WindowGlassCompositor() == nil)
        #endif
    }
}
