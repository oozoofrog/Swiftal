import AppKit
import CoreText
import Swiftal
import Testing
import os

private func pixels(_ image: CGImage) -> Data { image.dataProvider!.data! as Data }

private struct BodyRows: SwiftalView {
    let count: Int
    let press: @Sendable (Int) -> Void
    let adjust: @Sendable (Int) -> Void
    let hover: @Sendable (Int) -> Void

    init(count: Int = 3, press: @escaping @Sendable (Int) -> Void = { _ in },
         adjust: @escaping @Sendable (Int) -> Void = { _ in },
         hover: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.count = count
        self.press = press
        self.adjust = adjust
        self.hover = hover
    }

    var body: some SwiftalView {
        VStack(spacing: 0) {
            Text("Header").frame(width: 120, height: 20).background(.cyan)
                .accessibility(label: "Header", role: .header)
            ScrollView {
                ForEach(0..<count) { i in
                    Text(i == 0 ? "A" : "WWWW").frame(width: 120, height: 100)
                        .background(i == 0 ? .danger : .green)
                        .onHover { active in if active { hover(i) } }
                        .focusable(id: "row-\(i)", action: { press(i) }, onAdjust: adjust)
                        .accessibility(identifier: "id-\(i)", label: "Item \(i)", value: "42", help: "Change",
                                       role: i == 0 ? .button : .slider, isSelected: i == 1)
                }
            }
            Text("Footer").frame(width: 120, height: 20).background(.cyan)
        }
    }
}

@Suite(.serialized)
struct PanelTests {
    let size = Size2D(width: 120, height: 140)

    @Test(arguments: [GPUProceduralEffect.grid, .shimmer, .scanline, .stripes, .sparks, .pulse])
    func procedural(_ kind: GPUProceduralEffect) throws {
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(consumer: renderer, viewport: size, scale: 1) {
            Canvas { frame, draw in
                draw.effect(.init(kind: kind, seed: 37), in: frame, color: .cyan)
            }
        }
        let scene = engine.buildSceneSync()
        func frame(_ t: Double) throws -> Data { pixels(try renderer.renderOffscreen(scene: scene, animationClock: t)) }
        let first = try frame(0)
        #expect(try frame(0.5) != first)
        #expect(try frame(0) == first)
        #expect(try frame(16_777_216.5) == frame(0.5))
        #expect(renderer.isAnimating)
        var finite = scene
        finite.primitives[0].effect?.duration = 0.1
        finite.primitives[0].effect?.startTime = GPUMotionClock.now() - 1
        renderer.submit(scene: finite)
        #expect(!renderer.isAnimating)
        #expect(engine.layoutPassCount == 1)
    }

    @Test(arguments: [GPUProceduralEffect.arc, .ember, .shockwave, .jitterOutline])
    func canvasAdditiveVFX(_ kind: GPUProceduralEffect) throws {
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(consumer: renderer, viewport: size, scale: 1) {
            Canvas { frame, draw in
                draw.effect(.init(kind: kind, seed: 37), in: frame, color: .cyan,
                            secondary: .danger, glow: 5, intensity: 1.25)
            }
        }
        let scene = engine.buildSceneSync()
        let fx = try #require(scene.primitives.first?.effect)
        #expect(fx.secondaryColor == .danger && fx.glow == 5 && fx.intensity == 1.25 && !fx.staticUnderReduceMotion)
        func frame(_ t: Double) throws -> Data { pixels(try renderer.renderOffscreen(scene: scene, animationClock: t)) }
        let first = try frame(0.1)
        #expect(try frame(0.6) != first)
        #expect(try frame(0.1) == first)
        #expect(engine.layoutPassCount == 1)
    }

    @Test(arguments: [CRTTransitionKind.powerOn, .powerOff, .glitch])
    func transition(_ kind: CRTTransitionKind) throws {
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(root: BodyRows(), consumer: renderer, viewport: size, scale: 1)
        let scene = engine.buildSceneSync()
        let transition = CRTTransition(kind: kind, timeline: .init(startTime: 255.75, duration: 1))
        func frame(_ t: Double) throws -> Data {
            pixels(try renderer.renderOffscreen(scene: scene, transition: transition, animationClock: 255.75 + t))
        }
        let first = try frame(0)
        let middle = try frame(0.5)
        #expect(first != middle)
        #expect(try frame(1) != middle)
        #expect(try frame(0.5) == middle)
        #expect(engine.layoutPassCount == 1)
    }

    @Test func tubeRasterLocksFromBelowAndDecaysToASpot() throws {
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(root: BodyRows(), consumer: renderer, viewport: size, scale: 1)
        let scene = engine.buildSceneSync()
        let effect = CRTScreenEffect(curvature: 0)
        func frame(_ kind: CRTTransitionKind, _ t: Double) throws -> NSBitmapImageRep {
            let power = CRTTransition(kind: kind, timeline: .init(startTime: 255.75, duration: 1))
            let image = try renderer.renderOffscreen(scene: scene, screenEffect: effect,
                                                     transition: power, animationClock: 255.75 + t)
            return NSBitmapImageRep(cgImage: image)
        }
        func alpha(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
            image.colorAt(x: x, y: y)!.alphaComponent
        }
        let ignition = try frame(.powerOn, 1.0 / 16)
        #expect(alpha(ignition, 60, 119) > 0.3)
        #expect(alpha(ignition, 60, 70) == 0)
        let locked = try frame(.powerOn, 1)
        #expect(alpha(locked, 60, 70) == 1)
        let beam = try frame(.powerOff, 2.0 / 11)
        #expect(alpha(beam, 42, 72) > 0.3)
        #expect(alpha(beam, 60, 10) == 0)
        let spot = try frame(.powerOff, 0.5)
        #expect(alpha(spot, 60, 72) > 0.5)
        #expect(alpha(spot, 42, 72) == 0)
        let dark = try frame(.powerOff, 1)
        #expect(alpha(dark, 60, 72) == 0)
        #expect(engine.layoutPassCount == 1)
    }

    @Test @MainActor func aReleasedRendererDropsItsCompletions() async throws {
        var completions = [String]()
        let camera = Camera3D.standard2D(viewport: Size2D(width: 1, height: 1))
        var renderer: MetalBackgroundRenderer? = try MetalBackgroundRenderer()
        weak let released = renderer
        renderer?.playCRTTransition(.init(kind: .powerOff, timeline: .init(duration: 0.05))) { completions.append("crt") }
        renderer?.playCameraTransition(.init(viewportID: "deck", from: camera, to: camera,
                                             timeline: .init(duration: 0.05))) { completions.append("camera") }
        renderer = nil
        #expect(released == nil)
        // A finite end that no clock can reach must neither trap nor complete.
        let engine = SwiftalEngine(root: EmptyView(), viewport: Size2D(width: 1, height: 1))
        engine.playCameraTransition(.init(viewportID: "deck", from: camera, to: camera,
                                          timeline: .init(duration: .greatestFiniteMagnitude))) { completions.append("never") }
        try await Task.sleep(for: .milliseconds(150))
        #expect(completions.isEmpty)
    }

    @Test @MainActor func finishedTransitionsCompleteInCallOrder() async throws {
        let renderer = try MetalBackgroundRenderer()
        for _ in 0..<50 {
            var order = [Int]()
            await withCheckedContinuation { done in
                for index in 0..<8 {
                    renderer.playSpatialTransition(.init(id: "\(index)", from: .identity, to: .identity,
                                                         timeline: .init(duration: 0))) {
                        order.append(index)
                        if order.count == 8 { done.resume() }
                    }
                }
            }
            #expect(order == Array(0..<8))
        }
    }

    @Test @MainActor func completionAndDemand() async throws {
        let renderer = try MetalBackgroundRenderer()
        var completions = [String]()
        renderer.playCRTTransition(.init(kind: .powerOff, timeline: .init(duration: 0.05))) { completions.append("stale") }
        renderer.playCRTTransition(.init(kind: .powerOn, timeline: .init(duration: 0.05))) { completions.append("open") }
        #expect(renderer.isAnimating)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!renderer.isAnimating)
        #expect(completions == ["open"])
        renderer.playCRTTransition(.init(kind: .glitch, timeline: .init(duration: 1, repeats: true)))
        #expect(renderer.isAnimating)
        renderer.stopCRTTransition()
        #expect(!renderer.isAnimating)
        renderer.setScreenEffect(.init(glitchIntensity: 1, clockDriven: true))
        #expect(renderer.isAnimating)
        renderer.setScreenEffect(.off)
        #expect(!renderer.isAnimating)
    }

    @Test func scrollGeometryAndInput() throws {
        let tapped = OSAllocatedUnfairLock(initialState: -1)
        let hovered = OSAllocatedUnfairLock(initialState: -1)
        let renderer = try MetalBackgroundRenderer()
        let engine = SwiftalEngine(root: BodyRows(press: { i in tapped.withLock { $0 = i } },
            hover: { i in hovered.withLock { $0 = i } }), consumer: renderer, viewport: size, scale: 1)
        let scene = engine.buildSceneSync()
        #expect(engine.scrollOverflow == 200)
        #expect(engine.scrollContentHeight == 300)
        #expect(engine.scrollViewportHeight == 100)
        #expect(scene.textRuns.map(\.scrollGroup) == [0, 1, 1, 1, 0])
        #expect(scene.primitives.map(\.scrollGroup) == [0, 1, 1, 1, 0])
        #expect(scene.hitRegions.allSatisfy { $0.cursor == .pointingHand && $0.scrollGroup == 1 })
        let a = pixels(try renderer.renderOffscreen(scene: scene))
        let b = pixels(try renderer.renderOffscreen(scene: scene, scrollOffsetY: 100))
        #expect(a.prefix(20 * 480) == b.prefix(20 * 480))
        #expect(a.suffix(20 * 480) == b.suffix(20 * 480))
        #expect(a[480*30] != b[480*30] || a[480*30+1] != b[480*30+1])
        var textOnly = scene
        textOnly.primitives = []
        let t0 = pixels(try renderer.renderOffscreen(scene: textOnly))
        let t1 = pixels(try renderer.renderOffscreen(scene: textOnly, scrollOffsetY: 100))
        #expect(t0 != t1)
        #expect(t0.prefix(20 * 480) == t1.prefix(20 * 480))
        let transition = ScrollTransition(from: 0, to: 200, timeline: .init(startTime: 0, duration: 1, curve: .easeInOut))
        #expect(pixels(try renderer.renderOffscreen(scene: scene, scrollTransition: transition, animationClock: 0.5)) == b)
        engine.playScrollTransition(.init(from: 0, to: 100, timeline: .init(startTime: 0, duration: 1)))
        #expect(renderer.scrollOffsetY == 100 && engine.scrollOffsetY == 100)
        #expect(!renderer.isAnimating)
        engine.playScrollTransition(.init(from: 0, to: 100, timeline: .init(duration: 1)))
        #expect(renderer.isAnimating)
        engine.setScrollOffsetY(100)
        #expect(renderer.scrollOffsetY == 100)
        #expect(!renderer.isAnimating)
        #expect(engine.handleTap(at: .init(x: 30, y: 70)))
        #expect(engine.handleHover(at: .init(x: 30, y: 70)))
        #expect(!engine.handleTap(at: .init(x: 30, y: 10)))
        #expect(tapped.withLock { $0 } == 1)
        #expect(hovered.withLock { $0 } == 1)
        engine.scrollBy(deltaY: 500)
        #expect(engine.scrollOffsetY == 200)
        engine.setScrollOffsetY(-1)
        #expect(engine.scrollOffsetY == 0)
        #expect(engine.layoutPassCount == 1)
    }

    @Test func scrollCost() throws {
        // Text drawn by a parallel test on the shared context would rebuild this renderer's slots.
        let renderer = try MetalBackgroundRenderer(
            context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        let engine = SwiftalEngine(root: BodyRows(count: 50), consumer: renderer,
                                   viewport: Size2D(width: 820, height: 540), scale: 2)
        _ = engine.buildSceneSync()
        _ = try renderer.measureSubmittedFrame()
        let start = renderer.metrics
        var times = [Double]()
        for i in 1...120 {
            engine.setScrollOffsetY(Float(i * 20))
            let metrics = try renderer.measureSubmittedFrame(animationClock: Double(i) / 120)
            times.append(metrics.cpuEncodeMS * 1000)
        }
        print("50 rows, 120 offscreen scroll frames, encode + commit P95 \(times.sorted()[113]) us")
        #expect(renderer.metrics.slotRebuilds == start.slotRebuilds)
        #expect(renderer.metrics.shapedLineMisses == start.shapedLineMisses)
        #expect(renderer.metrics.gpuOnlyFrames == start.gpuOnlyFrames + 120)
        #expect(engine.layoutPassCount == 1)
    }

    @Test func wrappingAndTruncation() throws {
        let text = "한글 CPU 123 한국어 mixed English 456"
        let font = FontSpec(size: 14, monospaced: true)
        let viewport = Size2D(width: 120, height: 240)
        let result = try SwiftalSnapshot.render(root: Text(text).font(font).frame(width: 90), viewport: viewport,
                                                scale: 1, clearColor: .clear)
        let run = try #require(result.scene.textRuns.first)
        let layout = CoreTextMeasurer.layout(text, font: font, width: 90, limit: nil, mode: .tail)
        #expect(layout.rows.count >= 3)
        #expect(layout.size == run.frame.size)
        let explicit = CoreTextMeasurer.layout("첫 줄\nEnglish\n", font: font, width: 90, limit: nil, mode: .tail)
        #expect(explicit.rows.count == 3 && explicit.size.width < 90)
        let data = pixels(result.image)
        for row in layout.rows {
            let y = Int(row.baseline)
            #expect(data[(y-6)*480..<(y+1)*480].contains { $0 > 0 })
        }
        for y in 0..<240 {
            for x in 0..<120 where data[(y*120+x)*4+3] != 0 {
                #expect(x < 90 && Float(y) < run.frame.height)
            }
        }
        var previous = Data()
        for mode in [TextTruncationMode.tail, .middle, .none] {
            let root = Text(text).font(font).lineLimit(1).truncationMode(mode).frame(width: 90)
            let single = try SwiftalSnapshot.render(root: root, viewport: viewport, scale: 1, clearColor: .clear)
            let row = try #require(single.scene.textRuns.first)
            #expect(row.frame.height < run.frame.height)
            #expect(row.lineLimit == 1 && row.truncationMode == mode)
            let bytes = pixels(single.image)
            #expect(bytes != previous && bytes.contains { $0 > 0 })
            #expect(bytes.dropFirst(120 * Int(row.frame.height) * 4).allSatisfy { $0 == 0 })
            previous = bytes
        }
    }

    @Test @MainActor func wheelAndCursor() async throws {
        let host = try SwiftalHostView(root: BodyRows())
        let view = host.metalView
        view.setFrameSize(NSSize(width: 120, height: 140))
        await host.engine.waitUntilIdle()
        let passes = host.engine.layoutPassCount
        let changes = OSAllocatedUnfairLock(initialState: [Float]())
        host.onScrollChange = { y in changes.withLock { $0.append(y) } }
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: -37, wheel2: 0, wheel3: 0))
        cg.location = CGPoint(x: 30, y: (NSScreen.screens.first?.frame.height ?? 0) - 70)
        let wheel = try #require(NSEvent(cgEvent: cg))
        view.scrollWheel(with: wheel)
        #expect(host.scrollOffsetY > 0)
        #expect(view.renderer.scrollOffsetY == host.scrollOffsetY)
        #expect(changes.withLock { $0 } == [host.scrollOffsetY])
        #expect(host.engine.layoutPassCount == passes)
        view.mouseExited(with: wheel)
    }

    @Test func clockDrivenGlitchAndSeededEffects() throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: size, scale: 1)
        var effect = CRTScreenEffect.cyberpunkCRT(glitch: 1, time: 0.5)
        let fixed = pixels(try renderer.renderOffscreen(scene: scene, screenEffect: effect))
        #expect(pixels(try renderer.renderOffscreen(scene: scene, screenEffect: effect, animationClock: 1)) == fixed)
        effect.clockDriven = true
        #expect(pixels(try renderer.renderOffscreen(scene: scene, screenEffect: effect, animationClock: 1)) != fixed)
        func sparks(_ seed: UInt32, _ time: Double) throws -> Data {
            var sample = scene
            sample.primitives = [.init(frame: Rect2D(origin: .zero, size: size), kind: .roundedRect, fill: .cyan,
                effect: .init(kind: .sparks, seed: seed, startTime: 255.9, duration: 0.5))]
            return pixels(try renderer.renderOffscreen(scene: sample, animationClock: time))
        }
        let settled = try sparks(1, 257)
        #expect(try sparks(2, 257) != settled)
        #expect(try sparks(1, 512) == settled)
        #expect(try sparks(1, 256) != settled)
    }

    @Test @MainActor func keyboardAndAccessibility() throws {
        let actions = OSAllocatedUnfairLock(initialState: [Int]())
        let host = try SwiftalHostView(root: BodyRows(press: { i in actions.withLock { $0.append(i) } },
            adjust: { i in actions.withLock { $0.append(10 * i) } }))
        let view = host.metalView
        let scene = host.engine.buildSceneSync(viewport: size, scale: 1)
        let passes = host.engine.layoutPassCount
        #expect(!view.acceptsFirstResponder)
        host.allowsKeyboardFocus = true
        #expect(view.acceptsFirstResponder)
        var escaped = false
        host.onEscape = { escaped = true }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code)!)
        }
        key(48)
        #expect(host.focusedID == "row-0")
        key(36)
        key(48)
        key(49)
        key(124)
        key(125)
        #expect(host.scrollOffsetY == 100)
        let children = try #require(view.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(children.count == 4)
        #expect(children[0].accessibilityRole()?.rawValue == "AXHeading")
        #expect(!children[0].accessibilityPerformPress())
        let slider = children[2]
        #expect(slider.accessibilityIdentifier() == "id-1")
        #expect(slider.accessibilityLabel() == "Item 1")
        #expect(slider.accessibilityRole() == .slider)
        #expect(slider.accessibilityValue() as? String == "42")
        #expect(slider.accessibilityHelp() == "Change")
        #expect(slider.isAccessibilitySelected())
        #expect(slider.accessibilityFrame().height == 100)
        #expect(slider.accessibilityPerformPress())
        #expect(slider.accessibilityPerformIncrement())
        #expect(slider.accessibilityPerformDecrement())
        #expect(actions.withLock { $0 } == [0, 1, 10, -10, 1, 10, -10])
        key(48, .shift)
        #expect(host.focusedID == "row-0")
        #expect(slider.accessibilityFrame() == .zero)
        key(53)
        #expect(escaped)
        host.setFocus(id: "row-2")
        #expect(host.scrollOffsetY == 200)
        let plain = pixels(try view.renderer.renderOffscreen(scene: scene, scrollOffsetY: 200))
        let ring = pixels(try view.renderer.renderOffscreen(scene: scene, scrollOffsetY: 200, focusedID: host.focusedID))
        #expect(plain != ring)
        host.setFocus(id: nil)
        #expect(host.focusedID == nil)
        #expect(host.engine.layoutPassCount == passes)
    }
}
