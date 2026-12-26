import AppKit
import CoreText
import Swiftal
import Testing

// MARK: - Helpers

/// BGRA (premultiplied first, little endian) readback from `renderOffscreen`.
private struct Bitmap {
    let data: CFData
    let stride: Int

    init(_ image: CGImage) {
        data = image.dataProvider!.data!
        stride = image.bytesPerRow
    }

    func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let p = CFDataGetBytePtr(data)! + y * stride + x * 4
        return (Int(p[2]), Int(p[1]), Int(p[0]))
    }

    func matches(_ x: Int, _ y: Int, _ color: ColorRGBA, tolerance: Int = 10) -> Bool {
        let p = rgb(x, y)
        return abs(p.r - Int(color.r * 255)) <= tolerance && abs(p.g - Int(color.g * 255)) <= tolerance
            && abs(p.b - Int(color.b * 255)) <= tolerance
    }

    func count(_ xs: Range<Int>, _ ys: Range<Int>, where test: ((r: Int, g: Int, b: Int)) -> Bool) -> Int {
        var n = 0
        for y in ys { for x in xs where test(rgb(x, y)) { n += 1 } }
        return n
    }
}

/// `width`x`height` RGBA image whose rows are listed top to bottom.
private func makeImage(width: Int, height: Int, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CGImage {
    var bytes = [UInt8]()
    for y in 0..<height {
        for x in 0..<width {
            let c = color(x, y)
            bytes += [c.0, c.1, c.2, 255]
        }
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

private let quadrants = makeImage(width: 8, height: 8) { x, y in
    switch (x < 4, y < 4) {
    case (true, true): (255, 0, 0)
    case (false, true): (0, 255, 0)
    case (true, false): (0, 0, 255)
    case (false, false): (255, 255, 255)
    }
}

private func center(_ r: Rect2D) -> Point2D { Point2D(x: r.midX, y: r.midY) }

@MainActor
private final class Log<T: Sendable> {
    private(set) var values: [T] = []
    func append(_ value: T) { values.append(value) }
}

@MainActor
private func makeHost<Root: SwiftalView>(_ root: Root, width: CGFloat, height: CGFloat) async throws -> SwiftalHostView {
    let host = try SwiftalHostView(root: root)
    host.setFrameSize(NSSize(width: width, height: height))
    host.metalView.setFrameSize(NSSize(width: width, height: height))
    await host.engine.waitUntilIdle()
    return host
}

@MainActor
private func mouse(_ type: NSEvent.EventType, _ p: Point2D, in view: NSView,
                   flags: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: NSPoint(x: CGFloat(p.x), y: view.bounds.height - CGFloat(p.y)),
                       modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                       clickCount: clicks, pressure: 1)!
}

// MARK: - Fixtures

private struct Occlusion: SwiftalView {
    let cover: Bool
    let raise: Bool
    let image: Bool

    var body: some SwiftalView {
        ZStack(alignment: .topLeading) {
            Text("WWWWWW").font(FontSpec(size: 28, weight: .bold)).foregroundColor(.white)
                .frame(width: 120, height: 60)
            if cover {
                if image {
                    ImageView(textureKey: "v070.occluder", contentMode: .stretch).frame(width: 120, height: 60)
                        .zIndex(raise ? 1 : 0)
                } else {
                    RoundedRect(cornerRadius: 0, fill: .danger).frame(width: 120, height: 60).zIndex(raise ? 1 : 0)
                }
            }
        }
    }
}

private struct PointerProbe: SwiftalView {
    let drags: Log<PointerEvent>
    let rights: Log<(Point2D, KeyModifiers)>
    let threads: Log<Bool>

    var body: some SwiftalView {
        HStack(spacing: 0) {
            RoundedRect(cornerRadius: 0, fill: .danger).frame(width: 50, height: 50)
                .onDrag { event in
                    threads.append(Thread.isMainThread)
                    drags.append(event)
                }
            RoundedRect(cornerRadius: 0, fill: .green).frame(width: 50, height: 50)
                .onRightClick { point, modifiers in
                    threads.append(Thread.isMainThread)
                    rights.append((point, modifiers))
                }
            Spacer()
        }
    }
}

private struct GestureProbe: SwiftalView {
    let scrolls: Log<ScrollEvent>
    let pinches: Log<MagnifyEvent>

    var body: some SwiftalView {
        RoundedRect(cornerRadius: 0, fill: .surface).frame(width: 100, height: 100)
            .onScroll { scrolls.append($0) }
            .onMagnify { pinches.append($0) }
    }
}

private struct TwoScrollers: SwiftalView {
    let taps: Log<Int>

    var body: some SwiftalView {
        HStack(spacing: 0) {
            ScrollView(.vertical, id: "list") {
                VStack(spacing: 0) {
                    ForEach(0..<4) { i in
                        Text("").frame(width: 100, height: 50).background(i % 2 == 0 ? .danger : .green)
                            .onTap { taps.append(i) }
                    }
                }
            }
            .frame(width: 100, height: 100)
            ScrollView(axes: .horizontal, id: "strip") {
                HStack(spacing: 0) {
                    ForEach(0..<4) { i in
                        Text("").frame(width: 50, height: 100).background(i % 2 == 0 ? .cyan : .amber)
                    }
                }
            }
            .frame(width: 100, height: 100)
        }
    }
}

private struct Board: SwiftalView {
    let taps: Log<Int>

    var body: some SwiftalView {
        TransformGroup(id: "board", interactive: true) {
            RoundedRect(cornerRadius: 0, fill: .danger).frame(width: 20, height: 20)
                .onTap { taps.append(1) }
                .padding(EdgeInsets(top: 50, leading: 50))
        }
        .frame(width: 200, height: 200)
    }
}

// MARK: - Tests

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct InteractiveTests {
    // P0: higher-z shapes and images occlude lower-z text; equal z keeps v0.6 (text on top) with one band.
    @Test func zBandsOccludeLowerTextAcrossPipelines() async throws {
        let size = Size2D(width: 120, height: 60)
        func render(_ view: Occlusion) async throws -> (Bitmap, RenderMetrics) {
            let result = try await SwiftalSnapshot.render(root: view, viewport: size, scale: 1,
                                                    textures: ["v070.occluder": makeImage(width: 4, height: 4) { _, _ in (255, 90, 110) }])
            return (Bitmap(result.image), result.metrics)
        }
        let white: ((r: Int, g: Int, b: Int)) -> Bool = { $0.r > 200 && $0.g > 200 && $0.b > 200 }
        let (bare, bareMetrics) = try await render(Occlusion(cover: false, raise: false, image: false))
        #expect(bare.count(0..<120, 0..<60, where: white) > 50)
        #expect(bareMetrics.drawCallCount == 1)

        // Same z: v0.6 order (text above shapes), still a single band = 2 draw calls.
        let (flat, flatMetrics) = try await render(Occlusion(cover: true, raise: false, image: false))
        #expect(flat.count(0..<120, 0..<60, where: white) > 50)
        #expect(flatMetrics.drawCallCount == 2)

        // Raised shape: a second band paints the rect over the glyphs.
        let (raised, raisedMetrics) = try await render(Occlusion(cover: true, raise: true, image: false))
        #expect(raised.count(0..<120, 0..<60, where: white) == 0)
        #expect(raised.matches(60, 30, .danger))
        #expect(raisedMetrics.drawCallCount == 2)

        // Raised textured quad occludes text too.
        let (image, _) = try await render(Occlusion(cover: true, raise: true, image: true))
        #expect(image.count(0..<120, 0..<60, where: white) == 0)
        #expect(image.matches(60, 30, .danger))
    }

    @Test @MainActor func pointerCaptureRightClickAndModifiers() async throws {
        let drags = Log<PointerEvent>(), rights = Log<(Point2D, KeyModifiers)>(), threads = Log<Bool>()
        let host = try await makeHost(PointerProbe(drags: drags, rights: rights, threads: threads), width: 200, height: 100)
        let view = host.metalView
        let scene = try #require(host.engine.latestScene)
        let regions = scene.hitRegions.sorted { $0.order < $1.order }
        try #require(regions.count == 2)
        let (a, b) = (regions[0], regions[1])
        let passes = host.engine.layoutPassCount

        view.mouseDown(with: mouse(.leftMouseDown, center(a.frame), in: view))
        #expect(host.engine.capturedNodeID == a.nodeID)
        // Dragged far outside the node and the view: still delivered to the captured node.
        view.mouseDragged(with: mouse(.leftMouseDragged, Point2D(x: 500, y: -40), in: view, flags: .shift))
        view.mouseUp(with: mouse(.leftMouseUp, Point2D(x: 520, y: -40), in: view))
        #expect(host.engine.capturedNodeID == nil)
        let log = drags.values
        #expect(log.map(\.phase) == [.began, .changed, .ended])
        #expect(log[0].localLocation == Point2D(x: a.frame.width / 2, y: a.frame.height / 2))
        #expect(log[1].localLocation == Point2D(x: 500 - a.frame.x, y: -40 - a.frame.y))
        #expect(log[1].modifiers == .shift)
        #expect(log[1].delta == Point2D(x: 500 - a.frame.midX, y: -40 - a.frame.midY))
        #expect(log.allSatisfy { $0.nodeSize == a.frame.size })

        // Pressing an empty area captures nothing.
        view.mouseDown(with: mouse(.leftMouseDown, Point2D(x: 180, y: 90), in: view))
        #expect(host.engine.capturedNodeID == nil)

        // Right click (with modifiers) and control-click both route to `.onRightClick`.
        view.rightMouseDown(with: mouse(.rightMouseDown, center(b.frame), in: view, flags: [.command, .option]))
        view.mouseDown(with: mouse(.leftMouseDown, center(b.frame), in: view, flags: .control))
        let clicks = rights.values
        #expect(clicks.count == 2)
        #expect(clicks.first?.0 == center(b.frame))
        #expect(clicks.first?.1 == [.command, .option])
        #expect(clicks.last?.1 == .control)
        #expect(drags.values.count == 3)
        #expect(threads.values.allSatisfy { $0 } && !threads.values.isEmpty)
        #expect(host.engine.layoutPassCount == passes)
    }

    @Test @MainActor func magnifyAndTwoAxisScroll() async throws {
        let scrolls = Log<ScrollEvent>(), pinches = Log<MagnifyEvent>()
        let host = try await makeHost(GestureProbe(scrolls: scrolls, pinches: pinches), width: 100, height: 100)
        let view = host.metalView
        // Real AppKit wheel event with both axes.
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: -7, wheel2: 3, wheel3: 0))
        cg.location = CGPoint(x: 50, y: (NSScreen.screens.first?.frame.height ?? 0) - 50)
        let wheel = try #require(NSEvent(cgEvent: cg))
        view.scrollWheel(with: wheel)
        let first = try #require(scrolls.values.first)
        #expect(first.deltaY < 0 && first.deltaX > 0)
        #expect(abs(first.deltaY / first.deltaX + 7.0 / 3.0) < 0.01)

        #expect(view.onScrollEvent?(ScrollEvent(location: Point2D(x: 50, y: 50), deltaX: -4, deltaY: 9,
                                                modifiers: .option)) == true)
        #expect(scrolls.values.last?.deltaX == -4 && scrolls.values.last?.deltaY == 9)
        #expect(scrolls.values.last?.modifiers == .option)

        // Pinch is captured from .began; later phases route even when the pointer leaves the node.
        #expect(view.onMagnify?(MagnifyEvent(location: Point2D(x: 50, y: 50), magnification: 0.1, phase: .began)) == true)
        #expect(view.onMagnify?(MagnifyEvent(location: Point2D(x: 400, y: 400), magnification: 0.2, phase: .changed)) == true)
        #expect(view.onMagnify?(MagnifyEvent(location: Point2D(x: 400, y: 400), magnification: 0, phase: .ended)) == true)
        #expect(pinches.values.map(\.phase) == [.began, .changed, .ended])
        #expect(pinches.values.map(\.magnification) == [0.1, 0.2, 0])
        // Nothing to pinch outside the node.
        #expect(view.onMagnify?(MagnifyEvent(location: Point2D(x: 400, y: 400), magnification: 0.1, phase: .began)) == false)
    }

    @Test @MainActor func multipleIndependentAndHorizontalScrollViews() async throws {
        let taps = Log<Int>()
        let size = Size2D(width: 200, height: 100)
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(consumer: renderer, viewport: size, scale: 1) { TwoScrollers(taps: taps) }
        let scene = await engine.buildScene()
        let regions = scene.scrollRegions
        #expect(regions.map(\.id) == ["list", "strip"])
        #expect(Set(regions.map(\.groupId)).count == 2 && !regions.contains { $0.groupId == 0 })
        #expect(regions.map(\.axes) == [.vertical, .horizontal])
        #expect(regions[0].contentSize.height == 200 && regions[1].contentSize.width == 200)
        #expect(regions[0].viewport == Rect2D(x: 0, y: 0, width: 100, height: 100))
        #expect(regions[1].viewport == Rect2D(x: 100, y: 0, width: 100, height: 100))
        let passes = engine.layoutPassCount

        // Wheel over the list scrolls only the list.
        #expect(engine.handleScroll(ScrollEvent(location: Point2D(x: 50, y: 50), deltaY: -30)))
        #expect(engine.scrollOffset(forRegion: "list") == Point2D(x: 0, y: 30))
        #expect(engine.scrollOffset(forRegion: "strip") == .zero)
        // A vertical wheel over a horizontal-only region scrolls it horizontally.
        #expect(engine.handleScroll(ScrollEvent(location: Point2D(x: 150, y: 50), deltaY: -20)))
        #expect(engine.scrollOffset(forRegion: "strip") == Point2D(x: 20, y: 0))
        #expect(engine.handleScroll(ScrollEvent(location: Point2D(x: 150, y: 50), deltaX: -500)))
        #expect(engine.scrollOffset(forRegion: "strip") == Point2D(x: 100, y: 0))
        #expect(engine.scrollOffset(forRegion: "list") == Point2D(x: 0, y: 30))
        #expect(renderer.scrollOffset(forRegion: "strip") == Point2D(x: 100, y: 0))
        #expect(renderer.scrollOffset(forRegion: "list") == Point2D(x: 0, y: 30))
        #expect(engine.layoutPassCount == passes)

        // Hit testing follows each region's own offset.
        #expect(engine.handleTap(at: Point2D(x: 50, y: 40)))
        #expect(taps.values == [1])

        // Offsets persist by id across relayouts.
        engine.invalidate()
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == passes + 1)
        #expect(engine.scrollOffset(forRegion: "list") == Point2D(x: 0, y: 30))
        #expect(engine.scrollOffset(forRegion: "strip") == Point2D(x: 100, y: 0))

        // Pixels: each region renders with its own offset and clips to its viewport.
        let base = Bitmap(try await SwiftalSnapshot.render(root: TwoScrollers(taps: taps), viewport: size, scale: 1).image)
        #expect(base.matches(125, 50, .cyan) && base.matches(50, 25, .danger) && base.matches(75, 75, .green))
        let moved = Bitmap(try await SwiftalSnapshot.render(
            root: TwoScrollers(taps: taps), viewport: size, scale: 1,
            scrollOffsets: ["strip": Point2D(x: 50, y: 0), "list": Point2D(x: 0, y: 50)]).image)
        #expect(moved.matches(125, 50, .amber))
        #expect(moved.matches(50, 25, .green))
        // The strip's first column now lies left of its viewport, over the list: clipped away.
        #expect(moved.matches(75, 75, .danger))
        #expect(moved.count(0..<100, 0..<100) { abs($0.r - 0x35) < 10 && abs($0.b - 0xFF) < 10 } == 0)
    }

    @Test func imageViewTexturedQuadPixels() async throws {
        let size = Size2D(width: 80, height: 80)
        let stretch = try await SwiftalSnapshot.render(
            root: ImageView(textureKey: "v070.quadrants", contentMode: .stretch).frame(width: 80, height: 80),
            viewport: size, scale: 1, textures: ["v070.quadrants": quadrants])
        let px = Bitmap(stretch.image)
        #expect(px.matches(20, 20, ColorRGBA(r: 1, g: 0, b: 0)))
        #expect(px.matches(60, 20, ColorRGBA(r: 0, g: 1, b: 0)))
        #expect(px.matches(20, 60, ColorRGBA(r: 0, g: 0, b: 1)))
        #expect(px.matches(60, 60, .white))
        #expect(stretch.metrics.drawCallCount == 1)

        // Fit letterboxes a 2:1 image; rounded corners clip; tint multiplies.
        let wide = makeImage(width: 16, height: 8) { _, _ in (255, 255, 255) }
        let fit = Bitmap(try await SwiftalSnapshot.render(
            root: ImageView(textureKey: "v070.wide", contentMode: .fit, cornerRadius: 0, tint: .cyan)
                .frame(width: 80, height: 80),
            viewport: size, scale: 1, textures: ["v070.wide": wide]).image)
        #expect(fit.matches(40, 40, .cyan))
        #expect(fit.matches(40, 8, .ground))
        #expect(fit.matches(40, 72, .ground))
        let rounded = Bitmap(try await SwiftalSnapshot.render(
            root: ImageView(textureKey: "v070.quadrants", contentMode: .fill, cornerRadius: 30).frame(width: 80, height: 80),
            viewport: size, scale: 1, textures: ["v070.quadrants": quadrants]).image)
        #expect(rounded.matches(1, 1, .ground))
        #expect(rounded.matches(20, 20, ColorRGBA(r: 1, g: 0, b: 0)))

        // PrimitiveEmitter.image with a UV sub-rect (bottom-right quadrant only) inside a Canvas.
        let canvas = Bitmap(try await SwiftalSnapshot.render(
            root: Canvas { frame, out in
                out.image(rect: frame, textureKey: "v070.quadrants", uvRect: Rect2D(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
            }.frame(width: 80, height: 80),
            viewport: size, scale: 1, textures: ["v070.quadrants": quadrants]).image)
        #expect(canvas.matches(10, 10, .white) && canvas.matches(70, 70, .white))

        // Missing textures draw nothing.
        let missing = try await SwiftalSnapshot.render(
            root: ImageView(textureKey: "v070.missing").frame(width: 80, height: 80), viewport: size, scale: 1)
        #expect(Bitmap(missing.image).matches(40, 40, .ground))
        #expect(missing.metrics.drawCallCount == 0)

        // Registry keeps the newest revision.
        let registry = try MetalBackgroundRenderer().textures
        let red = makeImage(width: 1, height: 1) { _, _ in (255, 0, 0) }
        #expect(try registry.register(red, for: TextureKey("v070.rev", revision: 2)))
        #expect(try !registry.register(red, for: TextureKey("v070.rev", revision: 1)))
        #expect(registry.revision(for: "v070.rev") == 2)
    }

    @Test func shapeViewsStayInlineInExistentials() {
        // `AnySwiftalView` stores an existential; values over 24 bytes get heap-boxed.
        #expect(MemoryLayout<RoundedRect>.size <= 24)
        #expect(MemoryLayout<Circle>.size <= 24)
        var font = FontSpec.body.design(.serif).italic().lineSpacing(3)
        #expect(font.design == .serif && font.italic && font.lineSpacing == 3)
        font.italic = false
        font.design = .monospaced
        #expect(font.design == .monospaced && !font.italic && font != FontSpec.body)
    }

    @Test func fontSpecDesignItalicAndLineSpacing() async throws {
        let measurer = CoreTextMeasurer.shared
        let sample = "Hamburgefonstiv 0123"
        let base = FontSpec(size: 20)
        let width = measurer.measure(sample, font: base).width
        #expect(measurer.measure(sample, font: base.design(.serif)).width != width)
        #expect(measurer.measure(sample, font: base.design(.monospaced)).width != width)
        func name(_ spec: FontSpec) -> String { CTFontCopyPostScriptName(CoreTextMeasurer.makeCTFont(spec)) as String }
        #expect(name(base.design(.rounded)) != name(base))
        #expect(name(base.design(.serif)) != name(base))

        let italic = CoreTextMeasurer.makeCTFont(base.italic())
        #expect(CTFontGetSymbolicTraits(italic).contains(.traitItalic) || CTFontGetMatrix(italic).c != 0)
        #expect(!CTFontGetSymbolicTraits(CoreTextMeasurer.makeCTFont(base)).contains(.traitItalic))

        // lineSpacing adds space between wrapped rows only.
        let limit = measurer.measure("WWW", font: base).width
        let one = measurer.measure("WW", font: base.lineSpacing(10), maxWidth: limit)
        let tight = measurer.measure("WW WW", font: base, maxWidth: limit)
        let loose = measurer.measure("WW WW", font: base.lineSpacing(10), maxWidth: limit)
        #expect(one.height == measurer.measure("WW", font: base, maxWidth: limit).height)
        #expect(abs(loose.height - tight.height - 10) < 0.5)

        // Source compatible initializers; new fields default off.
        #expect(FontSpec(size: 13, weight: .bold, monospaced: true)
                == FontSpec(size: 13, weight: .bold, monospaced: true, design: .default, italic: false, lineSpacing: 0))

        func glyphs(_ font: FontSpec) async throws -> Data {
            try await SwiftalSnapshot.render(root: Text("Swiftal").font(font).frame(width: 140, height: 40),
                                       viewport: Size2D(width: 140, height: 40), scale: 1).image.dataProvider!.data! as Data
        }
        let upright = try await glyphs(FontSpec(size: 24))
        #expect(try await glyphs(FontSpec(size: 24).italic()) != upright)
        #expect(try await glyphs(FontSpec(size: 24).design(.serif)) != upright)
        #expect(try await glyphs(FontSpec(size: 24).design(.rounded)) != upright)
    }

    @Test func shadowAndLinearGradientPixels() async throws {
        let size = Size2D(width: 100, height: 100)
        func card(_ shadow: Bool) -> AnySwiftalView {
            let rect = RoundedRect(cornerRadius: 0, fill: .cyan).frame(width: 40, height: 40)
            return shadow ? AnySwiftalView(rect.shadow(color: .black, radius: 2, offsetX: 10, offsetY: 10))
                          : AnySwiftalView(rect)
        }
        let plain = Bitmap(try await SwiftalSnapshot.render(root: card(false), viewport: size, scale: 1, clearColor: .white).image)
        let lifted = Bitmap(try await SwiftalSnapshot.render(root: card(true), viewport: size, scale: 1, clearColor: .white).image)
        #expect(plain.matches(75, 75, .white))
        // The root is top-leading aligned: card at 0..40, shadow offset to 10..50.
        #expect(plain.matches(45, 45, .white))
        #expect(lifted.rgb(45, 45).r < 60)           // offset shadow beyond the card's bottom-right
        #expect(lifted.matches(20, 20, .cyan))       // card paints over its own shadow
        #expect(lifted.matches(45, 5, .white))       // above the offset shadow
        #expect(lifted.matches(75, 75, .white))

        let horizontal = Bitmap(try await SwiftalSnapshot.render(
            root: RoundedRect(cornerRadius: 0).linearGradient(startColor: .black, endColor: .white)
                .frame(width: 100, height: 20),
            viewport: Size2D(width: 100, height: 20), scale: 1).image)
        let left = horizontal.rgb(2, 10).r, mid = horizontal.rgb(50, 10).r, right = horizontal.rgb(97, 10).r
        #expect(left < 20 && right > 235 && mid > 100 && mid < 160)

        let column = Bitmap(try await SwiftalSnapshot.render(
            root: Circle().linearGradient(startColor: .black, endColor: .white, angleRadians: .pi / 2)
                .frame(width: 60, height: 60),
            viewport: Size2D(width: 60, height: 60), scale: 1).image)
        #expect(column.rgb(30, 4).r < 40 && column.rgb(30, 56).r > 215)

        let modifier = Bitmap(try await SwiftalSnapshot.render(
            root: RoundedRect(cornerRadius: 0, fill: .white).linearGradient(startColor: .danger, endColor: .cyan)
                .frame(width: 100, height: 20),
            viewport: Size2D(width: 100, height: 20), scale: 1).image)
        #expect(modifier.matches(0, 10, .danger, tolerance: 12) && modifier.matches(99, 10, .cyan, tolerance: 12))
    }

    @Test @MainActor func transformGroupPanZoomWithoutRelayout() async throws {
        let taps = Log<Int>()
        let size = Size2D(width: 200, height: 200)
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(consumer: renderer, viewport: size, scale: 1) { Board(taps: taps) }
        let scene = await engine.buildScene()
        let region = try #require(scene.transformRegions.first)
        #expect(region.id == "board" && region.groupId > 0 && region.frame == Rect2D(x: 0, y: 0, width: 200, height: 200))
        let passes = engine.layoutPassCount
        #expect(engine.handleTap(at: Point2D(x: 60, y: 60)))

        let zoomed = GroupTransform(offset: Point2D(x: 30, y: 0), scale: 2)
        engine.setTransform(zoomed, forGroup: "board")
        #expect(engine.layoutPassCount == passes)
        #expect(renderer.transform(forGroup: "board") == zoomed)
        #expect(!engine.handleTap(at: Point2D(x: 60, y: 60)))
        #expect(engine.handleTap(at: Point2D(x: 150, y: 120)))  // (150-30)/2 = 60, 120/2 = 60: inside 50...70
        #expect(taps.values == [1, 1])

        let pixels = Bitmap(try await SwiftalSnapshot.render(root: Board(taps: taps), viewport: size, scale: 1,
                                                       transforms: ["board": zoomed]).image)
        #expect(pixels.matches(150, 120, .danger))
        #expect(pixels.matches(60, 60, .ground))
        // Content rect 50...70 maps to 130...170 (x) and 100...140 (y).
        #expect(pixels.matches(131, 110, .danger) && pixels.matches(169, 110, .danger))
        #expect(pixels.matches(128, 110, .ground) && pixels.matches(172, 110, .ground))

        // Interactive pan (captured drag) and pinch zoom anchored under the pointer.
        #expect(engine.handlePointer(PointerEvent(phase: .began, location: Point2D(x: 10, y: 10))))
        #expect(engine.capturedCursor == .closedHand)
        #expect(engine.handlePointer(PointerEvent(phase: .changed, location: Point2D(x: 20, y: 15))))
        #expect(engine.handlePointer(PointerEvent(phase: .ended, location: Point2D(x: 20, y: 15))))
        #expect(engine.transform(forGroup: "board")?.offset == Point2D(x: 40, y: 5))
        let anchor = Point2D(x: 100, y: 100)
        let before = engine.currentSpaces()[Int(region.groupId)].toContent(anchor)
        #expect(engine.handleMagnify(MagnifyEvent(location: anchor, magnification: 0.5, phase: .began)))
        #expect(engine.transform(forGroup: "board")?.scale == 3)
        let after = engine.currentSpaces()[Int(region.groupId)].toContent(anchor)
        #expect(abs(after.x - before.x) < 1e-3 && abs(after.y - before.y) < 1e-3)
        #expect(engine.layoutPassCount == passes)
        #expect(renderer.transform(forGroup: "board") == engine.transform(forGroup: "board"))
    }

    @Test @MainActor func sliderToggleAndSegmentedControl() async throws {
        let values = Log<Double>()
        let slider = SwiftalEngine(consumer: nil, viewport: Size2D(width: 216, height: 20), scale: 1) {
            Slider(value: 0.3, step: 0.1, onChange: { values.append($0) }).frame(width: 216)
        }
        let sliderScene = await slider.buildScene()
        let track = try #require(sliderScene.hitRegions.first)
        #expect(track.cursor == .pointingHand)
        // Click-to-jump at 50 %, captured drag past both ends, release.
        #expect(slider.handlePointer(PointerEvent(phase: .began, location: Point2D(x: track.frame.x + 108, y: 10))))
        #expect(slider.handlePointer(PointerEvent(phase: .changed, location: Point2D(x: 1000, y: 500))))
        #expect(slider.handlePointer(PointerEvent(phase: .changed, location: Point2D(x: -300, y: -20))))
        #expect(slider.handlePointer(PointerEvent(phase: .ended, location: Point2D(x: -300, y: -20))))
        #expect(slider.capturedNodeID == nil)
        let ax = try #require(sliderScene.accessibilityNodes.first { $0.role == .slider })
        ax.adjustAction?(1)
        ax.adjustAction?(-1)
        let expected = [0.5, 1.0, 0.0, 0.4, 0.2]
        #expect(values.values.count == expected.count)
        #expect(zip(values.values, expected).allSatisfy { abs($0 - $1) < 1e-9 })

        let toggles = Log<Bool>()
        let toggle = SwiftalEngine(consumer: nil, viewport: Size2D(width: 160, height: 30), scale: 1) {
            VStack(spacing: 4) {
                Toggle(isOn: false, label: "Wi-Fi") { toggles.append($0) }
                Toggle(isOn: true, label: "Sync", style: .checkbox) { toggles.append($0) }
            }
        }
        let toggleScene = await toggle.buildScene()
        let boxes = toggleScene.accessibilityNodes.filter { $0.role == .checkBox }
        #expect(boxes.map(\.isSelected) == [false, true])
        #expect(boxes.map(\.label) == ["Wi-Fi", "Sync"])
        let switches = toggleScene.hitRegions.sorted { $0.order < $1.order }
        #expect(toggle.handleTap(at: center(switches[0].frame)))
        #expect(toggle.handleTap(at: center(switches[1].frame)))
        #expect(toggles.values == [true, false])

        let picks = Log<Int>()
        let segmented = SwiftalEngine(consumer: nil, viewport: Size2D(width: 240, height: 28), scale: 1) {
            SegmentedControl(options: ["Day", "Week", "Month"], selectedIndex: 1) { picks.append($0) }
        }
        let segmentScene = await segmented.buildScene()
        let radios = segmentScene.accessibilityNodes.filter { $0.role == .radioButton }
        #expect(radios.map(\.label) == ["Day", "Week", "Month"])
        #expect(radios.map(\.isSelected) == [false, true, false])
        let segments = segmentScene.hitRegions.sorted { $0.frame.x < $1.frame.x }
        #expect(segments.count == 3)
        #expect(segmented.handleTap(at: center(segments[2].frame)))
        radios[0].pressAction?()
        #expect(picks.values == [2, 0])
    }

    @Test @MainActor func pickerButtonPresentsMenuAtNodeFrame() async throws {
        let picked = Log<Int>()
        let host = try await makeHost(
            PickerButton(title: "Mode", options: ["One", "Two", "Three"], selectedIndex: 0) { picked.append($0) },
            width: 160, height: 40)
        let requests = Log<(frame: Rect2D, options: [String], selected: Int)>()
        host.menuPresenter = { request in
            #expect(Thread.isMainThread)
            requests.append((request.frame, request.options, request.selectedIndex))
            request.onSelect(2)
        }
        let scene = try #require(host.engine.latestScene)
        let region = try #require(scene.hitRegions.first)
        #expect(host.metalView.onPointerTap?(center(region.frame)) == true)
        let first = try #require(requests.values.first)
        #expect(first.frame == region.frame && first.options == ["One", "Two", "Three"] && first.selected == 0)
        #expect(picked.values == [2])
        // VoiceOver press on the AX popUpButton presents the same menu.
        let node = try #require(scene.accessibilityNodes.first { $0.role == .popUpButton })
        node.pressAction?()
        #expect(requests.values.count == 2 && picked.values == [2, 2])
    }

    @Test @MainActor func textFieldAndTextAreaNativeEditorPortal() async throws {
        let changes = Log<String>(), commits = Log<String>(), notes = Log<String>(), threads = Log<Bool>()
        let form = VStack(spacing: 8) {
            TextField(id: "name", text: "Ada", placeholder: "Name",
                      onChange: { threads.append(Thread.isMainThread); changes.append($0) },
                      onCommit: { threads.append(Thread.isMainThread); commits.append($0) })
            TextField(id: "pw", text: "secret", isSecure: true)
            TextArea(id: "notes", text: "Line one", onChange: { notes.append($0) }).frame(width: 200, height: 80)
        }
        let host = try await makeHost(form, width: 240, height: 200)
        var scene = try #require(host.engine.latestScene)
        #expect(scene.textInputRegions.map(\.id) == ["name", "pw", "notes"])
        #expect(scene.textInputRegions.map(\.isSecure) == [false, true, false])
        #expect(scene.textInputRegions.map(\.isMultiline) == [false, false, true])
        #expect(scene.textRuns.contains { $0.text == "Ada" } && scene.textRuns.contains { $0.text == "Line one" })
        #expect(!scene.textRuns.contains { $0.text.contains("secret") })
        #expect(scene.textRuns.contains { $0.text == String(repeating: "•", count: 6) })
        #expect(scene.accessibilityNodes.filter { $0.role == .textField }.compactMap(\.identifier) == ["name", "pw", "notes"])
        let name = scene.textInputRegions[0]
        #expect(scene.hitRegions.first { $0.nodeID == name.nodeID }?.cursor == .iBeam)

        // Click focuses: native NSTextField overlay at the node frame; Metal text for it is suppressed.
        #expect(host.metalView.onPointerTap?(center(name.frame)) == true)
        #expect(host.editingTextInputID == "name")
        let field = try #require(host.activeTextEditor as? NSTextField)
        #expect(!(field is NSSecureTextField))
        #expect(field.stringValue == "Ada")
        #expect(field.frame.minX > CGFloat(name.frame.x) && field.frame.maxX < CGFloat(name.frame.maxX))
        let midY = 200 - CGFloat(name.frame.midY)
        #expect(abs(field.frame.midY - midY) < 1)
        await host.engine.waitUntilIdle()
        scene = try #require(host.engine.latestScene)
        #expect(!scene.textRuns.contains { $0.text == "Ada" })

        field.stringValue = "Ada L"
        host.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(changes.values == ["Ada L"])
        #expect(host.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(commits.values == ["Ada L"])
        #expect(host.editingTextInputID == nil && host.activeTextEditor == nil && field.superview == nil)
        await host.engine.waitUntilIdle()
        #expect(host.engine.latestScene?.textRuns.contains { $0.text == "Ada" } == true)

        // Secure field uses NSSecureTextField; a click outside dismisses it.
        let pw = scene.textInputRegions[1]
        #expect(host.metalView.onPointerTap?(center(pw.frame)) == true)
        #expect(host.activeTextEditor is NSSecureTextField)
        host.metalView.mouseDown(with: mouse(.leftMouseDown, Point2D(x: 235, y: 195), in: host.metalView))
        #expect(host.editingTextInputID == nil && host.activeTextEditor == nil)

        // TextArea: NSTextView inside NSScrollView; Escape ends editing.
        let area = scene.textInputRegions[2]
        #expect(host.metalView.onPointerTap?(center(area.frame)) == true)
        let scroll = try #require(host.activeTextEditor as? NSScrollView)
        let text = try #require(scroll.documentView as? NSTextView)
        #expect(text.string == "Line one" && text.allowsUndo)
        text.string = "Line two"
        host.textDidChange(Notification(name: NSText.didChangeNotification, object: text))
        #expect(notes.values == ["Line two"])
        #expect(host.textView(text, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(host.editingTextInputID == nil && host.activeTextEditor == nil)
        #expect(threads.values.allSatisfy { $0 } && threads.values.count == 2)
    }

    @Test @MainActor func textEditorTracksScrolling() async throws {
        let view = ScrollView(.vertical, id: "form") {
            VStack(spacing: 0) {
                Text("").frame(width: 200, height: 40)
                TextField(id: "query", text: "find").frame(width: 160)
                Text("").frame(width: 200, height: 300)
            }
        }
        let host = try await makeHost(view, width: 200, height: 120)
        let region = try #require(host.engine.latestScene?.textInputRegions.first)
        host.beginTextEditing(id: "query")
        let editor = try #require(host.activeTextEditor)
        let y = editor.frame.minY
        let passes = host.engine.layoutPassCount
        host.setScrollOffset(Point2D(x: 0, y: 20), forRegion: "form")
        #expect(abs(editor.frame.minY - (y + 20)) < 0.01)
        #expect(!editor.isHidden)
        host.setScrollOffset(Point2D(x: 0, y: 200), forRegion: "form")
        #expect(editor.isHidden)  // scrolled out of the viewport
        #expect(host.engine.layoutPassCount <= passes + 1)  // only the editing suppression pass
        #expect(region.id == "query")
        host.endTextEditing()
        #expect(host.activeTextEditor == nil)
    }
}

extension InteractiveTests {
    @Test @MainActor func markedTextSurvivesReactivationAndDoesNotSubmit() async throws {
        let commits = Log<String>()
        let draft = Signal("")
        let host = try await makeHost(TextField(id: "name", text: draft.value,
            onChange: { draft.value = $0 }, onCommit: { commits.append($0) }), width: 280, height: 50)
        #expect(host.engine.beginTextEditing(id: "name"))
        let field = try #require(host.activeTextEditor as? NSTextField)
        let input = NSTextView()
        input.setMarkedText("ㅎ", selectedRange: NSRange(location: 1, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(input.hasMarkedText())
        #expect(!host.control(field, textView: input, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(commits.values.isEmpty)
        #expect(host.engine.beginTextEditing(id: "name"))
        #expect(host.activeTextEditor === field)
        input.unmarkText()
        field.stringValue = "한글 👩🏽‍💻 日本語 مرحبا"
        host.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(draft.value == field.stringValue)
        #expect(host.control(field, textView: input, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(commits.values == [draft.value])
    }

    @Test @MainActor func secureFieldMasksExtendedGraphemes() async throws {
        let secret = "한👨‍👩‍👧‍👦e\u{301}🇰🇷"
        let host = try await makeHost(TextField(id: "pin", text: secret, isSecure: true), width: 200, height: 50)
        let scene = try #require(host.engine.latestScene)
        #expect(scene.textRuns.map(\.text) == ["••••"])
        #expect(scene.accessibilityNodes.first?.value == nil)
    }

    @Test func emojiRetainsIntrinsicColorBesideMonochromeGlyphs() async throws {
        let result = try await SwiftalSnapshot.render(
            root: Text("A😀한").font(FontSpec(size: 36)).foregroundColor(.white),
            viewport: Size2D(width: 160, height: 64), scale: 1)
        let pixels = Bitmap(result.image)
        #expect(pixels.count(0..<160, 0..<64) { $0.r > 180 && $0.g > 100 && $0.b < 85 } > 50)
        #expect(pixels.count(0..<160, 0..<64) { min($0.r, $0.g, $0.b) > 220 } > 60)
    }

    @Test func markdownPreservesUnicodeAndInlineStyles() async throws {
        let source = "# 한글 👩🏽‍💻\n\n**Bold** *italic* `code` [東京](https://example.org)\n\n- مرحبا\n- e\u{301}"
        #expect(Text(source).content == source)
        let formatted = Text(markdown: source)
        #expect(formatted.content == "한글 👩🏽‍💻\nBold italic code 東京\n• مرحبا\n• e\u{301}")
        func pixels(_ text: Text) async throws -> Data {
            try await SwiftalSnapshot.render(root: text.font(FontSpec(size: 18)).frame(width: 180, height: 64),
                viewport: Size2D(width: 180, height: 64), scale: 1).image.dataProvider!.data! as Data
        }
        let plain = try await pixels(Text("Hello"))
        for source in ["**Hello**", "*Hello*", "`Hello`", "# Hello"] {
            let styled = Text(markdown: source)
            #expect(styled.content == "Hello")
            #expect(try await pixels(styled) != plain)
        }
        #expect(try await pixels(Text(markdown: "**Hello** world\nnext", lineLimit: 1)) != pixels(Text("Hello world\nnext", lineLimit: 1)))
    }
}

extension InteractiveTests {
    @Test @MainActor func editingMarkdownUpdatesPreviewWithoutReplacingEditor() async throws {
        let source = Signal("Original")
        let host = try SwiftalHostView {
            VStack {
                TextArea(id: "draft", text: source.value, onChange: { source.value = $0 }).frame(height: 90)
                Text(markdown: source.value)
            }
        }
        host.setFrameSize(NSSize(width: 320, height: 260))
        host.metalView.setFrameSize(host.bounds.size)
        await host.engine.waitUntilIdle()
        host.beginTextEditing(id: "draft")
        let editor = try #require((host.activeTextEditor as? NSScrollView)?.documentView as? NSTextView)
        editor.string = "# 한글\n\n**👩🏽‍💻** and *東京*"
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        host.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        await host.engine.waitUntilIdle()
        let scene = try #require(host.engine.latestScene)
        #expect(scene.textRuns.map(\.text) == ["한글\n👩🏽‍💻 and 東京"])
        #expect(scene.textInputRegions.first?.text == editor.string)
        #expect((host.activeTextEditor as? NSScrollView)?.documentView === editor)
        #expect(editor.selectedRange().location == 3)
        host.endTextEditing()
        await host.engine.waitUntilIdle()
        #expect(host.engine.latestScene?.textRuns.first?.text == source.value)
    }
}
