import AppKit
import Swiftal

enum GlassDemo {
    static let backdropSize = NSSize(width: 1120, height: 800)
    static let size = Size2D(width: 800, height: 480)
    static let initial: [Float] = [214, 400, 586]

    @MainActor static func renderer() throws -> MetalBackgroundRenderer {
        let renderer = try MetalBackgroundRenderer()
        try renderer.textures.register(background(.waves), for: "glass.background")
        return renderer
    }

    static func background(_ preset: Backdrop) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: 1600, height: 960, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MetalRenderError.allocation }
        ctx.translateBy(x: 0, y: 960)
        ctx.scaleBy(x: 2, y: -2)
        func gradient(_ colors: [UInt32], _ start: CGPoint, _ end: CGPoint) {
            let stops = colors.map { hex -> CGColor in
                let c = ColorRGBA(hex: hex)
                return CGColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: 1)
            }
            let gradient = CGGradient(colorsSpace: space, colors: stops as CFArray, locations: nil)!
            ctx.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        switch preset {
        case .waves:
            drawWaves(in: ctx, gradient: gradient)
        case .sunset:
            gradient([0x301740, 0xdd4962, 0xffbd76], .zero, CGPoint(x: 0, y: 320))
            ctx.setFillColor(CGColor(red: 1, green: 0.91, blue: 0.66, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 455, y: 128, width: 178, height: 178))
            for layer in 0..<5 {
                let f = CGFloat(layer)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0, y: 480))
                for x in stride(from: CGFloat(0), through: 800, by: 2) {
                    let y = 228 + f*41 + 49*sin(x/121 + f) + 16*cos(x/47 - f)
                    ctx.addLine(to: CGPoint(x: x, y: y))
                }
                ctx.addLine(to: CGPoint(x: 800, y: 480))
                ctx.setFillColor(CGColor(red: 0.63 - f*0.14, green: 0.16 - f*0.02,
                                        blue: 0.29 - f*0.03, alpha: 1))
                ctx.fillPath()
            }
        case .grid:
            gradient([0x05273c, 0x008e91, 0x062541], .zero, CGPoint(x: 800, y: 480))
            for i in 0...40 {
                ctx.setStrokeColor(CGColor(gray: 1, alpha: i.isMultiple(of: 5) ? 0.75 : 0.26))
                let p = CGFloat(i * 20)
                ctx.strokeLineSegments(between: [.init(x: p, y: 0), .init(x: p, y: 480),
                                                 .init(x: 0, y: p), .init(x: 800, y: p)])
            }
        case .midnight:
            ctx.setFillColor(CGColor(red: 0.07, green: 0.09, blue: 0.16, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 480))
        }
        guard let image = ctx.makeImage() else { throw MetalRenderError.allocation }
        return image
    }

    private static func drawWaves(in ctx: CGContext, gradient: ([UInt32], CGPoint, CGPoint) -> Void) {
        gradient([0x0e1132, 0x4235a5, 0xbf68df, 0xff987a], .zero, CGPoint(x: 70, y: 365))
        for (offset, colors) in [[0xffc196, 0xfb619c, 0x7625de], [0x66efff, 0x196cea, 0x221569],
                                 [0x8d75ff, 0x4222a2, 0x14123c], [0x3951ce, 0x18154b, 0x090c27]].enumerated() {
            let f = CGFloat(offset)
            ctx.saveGState()
            ctx.move(to: CGPoint(x: -5, y: 480))
            for x in stride(from: CGFloat(-5), through: 805, by: 2) {
                let y = 212 + 45*f + 44*sin(x/119 + f * 1.15) + 20*cos(x/60 - f)
                ctx.addLine(to: CGPoint(x: x, y: y))
            }
            ctx.addLine(to: CGPoint(x: 805, y: 480))
            ctx.clip()
            gradient(colors.map(UInt32.init), CGPoint(x: 300, y: 150 + f*41), CGPoint(x: 335, y: 310 + f*44))
            ctx.restoreGState()
        }
        ctx.setLineWidth(0.65)
        for n in 0..<32 {
            let f = CGFloat(n)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.25))
            ctx.move(to: .init(x: -5, y: 150 + f*6))
            ctx.addCurve(to: .init(x: 805, y: 128 + f*8), control1: .init(x: 290, y: 130 + f*11),
                         control2: .init(x: 460, y: 440 - f*4))
            ctx.strokePath()
        }
    }

    static func scene(_ centers: [Float], scale: Float = 2,
                      optics: GlassOptics = .init(strength: 100, index: 1.5, blur: 10),
                      windowSize: Size2D? = nil, backdrop: WindowBackdrop? = nil) -> RenderScene {
        let viewport = windowSize ?? size
        var canvas = PrimitiveEmitter(bounds: .init(origin: .zero, size: viewport))
        if windowSize != nil {
            canvas.windowGlass(optics.material, in: canvas.bounds, cornerRadius: 24, backdrop: backdrop)
        } else {
            canvas.image(rect: canvas.bounds, textureKey: "glass.background")
        }
        let opacity = optics.strength / 100
        for x in centers {
            let frame = Rect2D(x: x - 62, y: 184, width: 124, height: 124)
            var panel = RenderPrimitive(frame: frame, kind: .glassPanel, fill: ColorRGBA(hex: 0x162058),
                                        borderColor: .white.opacity(0.66), borderWidth: 1.3, cornerRadius: 62,
                                        opacity: opacity, param0: 1, param1: 0.23,
                                        param2: optics.blur, param3: optics.displacement)
            panel.glassGroup = 1
            canvas.emit(panel)
        }
        for (index, x) in centers.enumerated() {
            if index == 1 {
                for i in -2...2 {
                    let h: Float = [18, 35, 49, 30, 15][i + 2]
                    canvas.roundedRect(.init(x: x + Float(i)*10 - 3, y: 246 - h/2, width: 6, height: h),
                                       fill: .white, cornerRadius: 3)
                }
            } else {
                canvas.roundedRect(.init(x: x-18, y: 243, width: 36, height: 6), fill: .white, cornerRadius: 3)
                if index == 2 {
                    canvas.roundedRect(.init(x: x-3, y: 228, width: 6, height: 36), fill: .white, cornerRadius: 3)
                }
            }
        }
        canvas.text("SWIFTAL   /   METAL", frame: .init(y: 34, width: 800, height: 18),
                    font: .init(size: 11, weight: .semibold, monospaced: true, tracking: 2),
                    color: .white.opacity(0.8), alignment: .center)
        canvas.text("Liquid Glass", frame: .init(y: 55, width: 800, height: 60),
                    font: .init(size: 46, weight: .semibold, tracking: -1.5), color: .white, alignment: .center)
        canvas.text("Drag the circles together or apart", frame: .init(y: 409, width: 800, height: 28),
                    font: .init(size: 16, weight: .medium), color: .white.opacity(0.9), alignment: .center)
        return RenderScene(viewport: viewport, scale: scale, clearColor: .clear, primitives: canvas.primitives, textRuns: canvas.textRuns)
    }

    /// Identical source, geometry and foreground in every cell for optical comparisons.
    @MainActor static func profiles(to path: String, appearance: GlassAppearance) async throws {
        let renderer = try renderer()
        let viewport = Size2D(width: 800, height: 540)
        var canvas = PrimitiveEmitter(bounds: .init(origin: .zero, size: viewport))
        let cells: [(GlassProfile, String)] = [
            (.macOSRegular, "macOS  /  Regular"), (.macOSClear, "macOS  /  Clear"),
            (.iOSRegular, "iOS  /  Regular"), (.iOSClear, "iOS  /  Clear")
        ]
        for (i, cell) in cells.enumerated() {
            let (profile, label) = cell
            let x = 400 * Float(i % 2), y = 270 * Float(i / 2)
            canvas.image(rect: .init(x: x, y: y, width: 400, height: 270), textureKey: "glass.background")
            canvas.text(label, frame: .init(x: x + 24, y: y + 16, width: 350, height: 24),
                        font: .init(size: 14, weight: .semibold), color: .white)
            var panel = RenderPrimitive(frame: .init(x: x + 68, y: y + 74, width: 264, height: 140),
                                        kind: .glassPanel, cornerRadius: 48, param0: 0.85)
            panel.glassProfile = profile
            panel.glassAppearance = appearance
            canvas.emit(panel)
            let ink = appearance == .dark && profile != .iOSClear ? ColorRGBA.white : ColorRGBA(hex: 0x14152e)
            for j in -3...3 {
                let h: Float = [12, 26, 41, 24, 54, 36, 18][j + 3]
                canvas.roundedRect(.init(x: x + 197 + 11 * Float(j), y: y + 144 - h / 2, width: 6, height: h),
                                   fill: ink, cornerRadius: 3)
            }
        }
        let scene = RenderScene(viewport: viewport, scale: 2, primitives: canvas.primitives, textRuns: canvas.textRuns)
        try await savePNG(renderer.renderOffscreen(scene: scene), to: path)
    }

    @MainActor static func snapshots(to directory: String) async throws {
        let renderer = try renderer()
        for i in 0..<96 {
            let t = Float(i) / 96
            let travel = (1 - cos(t * 2 * .pi)) / 2
            let x = 214 + 78 * travel
            let point = Point2D(x: x + 28, y: 220 + 10 * sin(t * 2 * .pi))
            let image = try await renderer.renderOffscreen(scene: scene([x, 400, 800-x]), glassPointer: point,
                                                     glassPressed: i > 5 && i < 91)
            try savePNG(image, to: directory + String(format: "/glass-%03d.png", i))
        }
    }

    @MainActor static func window() throws -> NSWindow {
        try GlassDemoWindow(context: .shared())
    }
}
