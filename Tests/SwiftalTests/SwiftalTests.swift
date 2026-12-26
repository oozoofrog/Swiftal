import CoreGraphics
import Foundation
import Metal
import Testing
@testable import Swiftal

private struct EndToEndHUD: SwiftalView {
    let active: Signal<Bool>
    let stream: GPURingStream

    var body: some SwiftalView {
        let on = active.value
        VStack(alignment: .leading, spacing: 10) {
            ChamferCard(cut: 10, fill: .surface, border: on ? .danger : .cyan, borderWidth: 1.5, glow: 6) {
                HStack(spacing: 8) {
                    Text(on ? "OVERDRIVE" : "NOMINAL")
                        .font(.headline)
                        .foregroundColor(on ? .danger : .cyan)
                    Spacer()
                    Button("TOGGLE") {
                        active.update { $0.toggle() }
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity)

            GlassPanel(cornerRadius: 12, tint: ColorRGBA.surface.opacity(0.75), specular: 0.8, border: .cyan) {
                Sparkline(stream: stream, color: .yellow, strokeWidth: 2, fillAlpha: 0.25)
                    .frame(height: 60)
                    .padding(10)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@Test @MainActor func endToEndDSLToMetalOffscreenAndZeroLayoutStreamUpdate() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let active = Signal(false)
    let stream = GPURingStream(capacity: 32, minValue: 0, maxValue: 100)
    for i in 0..<32 { stream.push(Float(i * 3)) }

    let renderer = try MetalBackgroundRenderer()
    let viewport = Size2D(width: 420, height: 200)
    let engine = SwiftalEngine(
        root: EndToEndHUD(active: active, stream: stream),
        consumer: renderer,
        viewport: viewport,
        scale: 2,
        clearColor: .ground
    )

    let scene1 = await engine.buildScene(viewport: viewport, scale: 2, clearColor: .ground)
    #expect(!scene1.primitives.isEmpty)
    #expect(!scene1.textRuns.isEmpty)
    #expect(!scene1.hitRegions.isEmpty)

    let img1 = try await renderer.renderOffscreen(scene: scene1, streams: [stream])
    #expect(img1.width == 840 && img1.height == 400)

    // Pushing to the GPU ring stream must NOT trigger any DSL/layout pass.
    let passCountBefore = engine.layoutPassCount
    for i in 0..<32 { stream.push(100 - Float(i * 3)) }
    let img2 = try await renderer.renderOffscreen(scene: scene1, streams: [stream])
    #expect(engine.layoutPassCount == passCountBefore)
    #expect(img2.width == 840 && img2.height == 400)

    // Tapping the button hit region mutates the Signal cleanly.
    let buttonRegion = try #require(scene1.hitRegions.first)
    let tapped = engine.handleTap(at: Point2D(x: buttonRegion.frame.midX, y: buttonRegion.frame.midY))
    #expect(tapped)
    #expect(active.peek() == true)

    let scene2 = await engine.buildScene(viewport: viewport, scale: 2, clearColor: .ground)
    #expect(scene2.textRuns.contains(where: { $0.text == "OVERDRIVE" }))
}

@MainActor @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
func overlayHostUpdates() async throws {
    let locked = Signal(false)
    let host = try SwiftalHostView(root: RoundedRect().frame(width: 32, height: 20)
        .onTap { locked.update { $0.toggle() } })
    host.allowsWindowDrag = true
    host.acceptsFirstMouseClick = true
    #expect(host.mouseDownCanMoveWindow && host.metalView.mouseDownCanMoveWindow)
    #expect(host.acceptsFirstMouse(for: nil) && host.metalView.acceptsFirstMouse(for: nil))

    let scene = await host.engine.buildScene()
    let tap = try #require(host.metalView.onPointerTap)
    #expect(tap(Point2D(x: 16, y: 10)))
    #expect(locked.peek())
    #expect(!tap(Point2D(x: 60, y: 10)))

    host.updateClearColor(.clear)
    await host.engine.waitUntilIdle()
    let updated = try #require(host.engine.latestScene)
    #expect(updated.revision > scene.revision)
    #expect(updated.clearColor == .clear)

    let passes = host.engine.layoutPassCount
    for i in 1...120 {
        host.setScreenEffect(.cyberpunkCRT(glitch: 0.8, time: Float(i) / 60))
        host.setCRTEnvelope(.init(scaleY: Float(i) / 120))
    }
    await host.engine.waitUntilIdle()
    #expect(host.engine.layoutPassCount == passes)
}

@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
func snapshotEnvelopeHidesAllPipelines() async throws {
    let stream = GPURingStream()
    stream.push(contentsOf: [0, 1, 0])
    let root = ZStack {
        RoundedRect(fill: .white)
        Sparkline(stream: stream)
        Text("CPU").font(.headline).tracking(0.7)
    }
    let snapshot = try await SwiftalSnapshot.render(root: root, viewport: .init(width: 100, height: 50),
                                               clearColor: .clear, crtEnvelope: .init(alpha: 0, flash: 1))
    #expect(snapshot.metrics.drawCallCount == 3)
    let bytes = try #require(snapshot.image.dataProvider?.data)
    #expect((bytes as Data).allSatisfy { $0 == 0 })
}

@Test @MainActor func collapsedCRTEmitsLightWithoutContentOrLayout() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let renderer = try MetalBackgroundRenderer()
    let engine = SwiftalEngine(root: Canvas { _, _ in }, consumer: renderer,
                               viewport: Size2D(width: 64, height: 32), scale: 1, clearColor: .clear)
    let scene = await engine.buildScene()
    let envelope = CRTEnvelope(scaleY: 0.01, alpha: 0,
                               phosphor: CRTPhosphor(beamWidthFraction: 0.5, beamOpacity: 0.5, dotOpacity: 1))
    let image = try await renderer.renderOffscreen(scene: scene, crtEnvelope: envelope)
    let pixels = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(pixels))
    func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[y * image.bytesPerRow + x * 4 + 3] }
    #expect(alpha(32, 16) == 255)
    #expect(alpha(18, 16) > 0 && alpha(18, 16) < 255)
    #expect(alpha(8, 16) == 0)
    #expect(alpha(32, 0) == 0)
    let passes = engine.layoutPassCount
    renderer.setCRTEnvelope(envelope)
    #expect(try await renderer.measureSubmittedFrame().drawCallCount == 1)
    renderer.setCRTEnvelope(.identity)
    #expect(try await renderer.measureSubmittedFrame().drawCallCount == 0)
    #expect(engine.layoutPassCount == passes)
}

@Test @MainActor func resizeAndSignalBatchPublishesOneLayout() async throws {
    let title = Signal("before")
    let engine = SwiftalEngine { Text(title.value) }
    _ = await engine.buildScene()
    let before = engine.layoutPassCount
    let viewport = Size2D(width: 300, height: 48)
    engine.withBatchedUpdates {
        engine.setViewport(viewport)
        engine.withBatchedUpdates { title.value = "after" }
        #expect(engine.layoutPassCount == before)
    }
    await engine.waitUntilIdle()
    #expect(engine.layoutPassCount == before + 1)
    #expect(engine.latestScene?.viewport == viewport)
    #expect(engine.latestScene?.textRuns.first?.text == "after")
}

@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
@MainActor func reservedSparklineSlotsTrackReplacedHistoryWithoutLayout() async throws {
    let stream = GPURingStream(capacity: 5)
    let renderer = try MetalBackgroundRenderer()
    let size = Size2D(width: 100, height: 30)
    let engine = SwiftalEngine(root: Sparkline(stream: stream, reservesCapacity: true), consumer: renderer)
    let scene = await engine.buildScene(viewport: size, scale: 1, clearColor: .clear)
    let passes = engine.layoutPassCount
    func lit(_ x: Int) async throws -> Bool {
        let image = try await renderer.renderOffscreen(scene: scene, streams: [stream])
        let data = try #require(image.dataProvider?.data)
        return CFDataGetBytePtr(data)[15 * image.bytesPerRow + x * 4 + 3] > 0
    }
    stream.replace(with: [0, 0.5, 0.5, 0.5, 0.5, 0.5])
    #expect(try await lit(5))
    stream.replace(with: [0.5, 0.5])
    #expect(try await !lit(70))
    #expect(try await lit(80))
    stream.replace(with: [])
    #expect(try await !lit(80))
    #expect(stream.generation == 3)
    #expect(engine.layoutPassCount == passes)
}

@MainActor
@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
func gpuRotorAnimatesWithZeroLayoutsAndReportsObservability() async throws {
    let rotor = GPURotor().rebased(rate: 1.0, at: 0)
    let view = Canvas(size: Size2D(width: 200, height: 88)) { _, out in
        out.roundedRect(Rect2D(x: 0, y: 0, width: 200, height: 88), fill: .surface, cornerRadius: 12)
        out.rotating(about: Point2D(x: 44, y: 44), rotor: rotor) { out in
            for i in 0..<6 {
                let a = Float(i) * .pi / 3
                out.line(from: Point2D(x: 44, y: 44),
                         to: Point2D(x: 44 + 20 * cos(a), y: 44 + 20 * sin(a)),
                         color: .cyan, width: 1.5, glow: 0)
            }
        }
        out.text("CPU 28%", frame: Rect2D(x: 96, y: 30, width: 92, height: 24),
                 font: FontSpec(family: "Menlo-Bold", size: 12), color: .text, alignment: .center)
    }
    let host = try SwiftalHostView(root: view, clearColor: .clear)
    host.frame.size = CGSize(width: 200, height: 88)
    host.frameRatePolicy = .capped(30)
    await host.engine.waitUntilIdle()

    let start = await host.performanceSnapshot()
    let initialPasses = host.engine.layoutPassCount
    for i in 0..<20 {
        let m = try await host.metalView.renderer.measureSubmittedFrame(animationClock: Double(i) / 60.0)
        #expect(m.animatedPrimitiveCount == 6)
    }
    let end = await host.performanceSnapshot()
    #expect(host.engine.layoutPassCount == initialPasses)

    let delta = SwiftalPerformanceDelta.between(start, end)
    #expect(delta.layoutPassesPerSecond == 0)
    #expect(delta.slotRebuilds <= 3)
    #expect((delta.gpuOnlyRatio ?? 0) >= 0.90)
    #expect(delta.summary.contains("gpu-only"))

    let encoded = try JSONEncoder().encode(delta)
    let decoded = try JSONDecoder().decode(SwiftalPerformanceDelta.self, from: encoded)
    #expect(decoded == delta)
}
