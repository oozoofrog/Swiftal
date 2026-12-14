import AppKit
import CoreGraphics
import Foundation
import Metal
import SwiftalCore
@testable import SwiftalMetal
import os
import Testing

private struct Pixels {
    let data: CFData
    let stride: Int
    init(_ image: CGImage) {
        data = image.dataProvider!.data!
        stride = image.bytesPerRow
    }

    func rgba(_ x: Int, _ y: Int) -> UInt32 {
        let bytes = CFDataGetBytePtr(data)! + y * stride + x * 4
        return UInt32(bytes[2]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[0]) << 8 | UInt32(bytes[3])
    }

    func ink(_ xs: Range<Int>, _ ys: Range<Int>) -> Int {
        var count = 0
        for y in ys {
            for x in xs where rgba(x, y) & 255 > 64 { count += 1 }
        }
        return count
    }
}

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
struct SwiftalMetalTests {
    @Test func envelopeWakesRenderer() throws {
        let renderer = try MetalBackgroundRenderer()
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        renderer.onDemand { wakes.withLock { $0 += 1 } }
        renderer.setCRTEnvelope(.init(scaleY: 0.08))
        renderer.setCRTEnvelope(.identity)
        #expect(wakes.withLock { $0 } == 2)
    }

    @Test func ringWritesSharedBuffer() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let stream = GPURingStream(capacity: 4, minValue: 10, maxValue: 20)
        let buffer = try #require(device.makeBuffer(length: 4 * MemoryLayout<Float>.stride, options: .storageModeShared))
        let destination = UnsafeMutableBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float.self), count: 4)
        #expect(stream.copyNormalized(into: destination) == 0)
        stream.push(contentsOf: [19, 9, 12, 15, 22])
        #expect(stream.copyNormalized(into: destination) == 4)
        #expect(Array(destination) == stream.snapshotNormalized().values)
        #expect(Array(destination) == [0, 0.2, 0.5, 1])
        let suffix = UnsafeMutableBufferPointer(rebasing: destination[2...])
        #expect(stream.copyNormalized(into: suffix) == 2)
        #expect(Array(destination) == [0, 0.2, 0, 0.2])
        withExtendedLifetime(buffer) {}
    }

    @Test func trackingWidensRenderedGlyphSpan() throws {
        let renderer = try MetalBackgroundRenderer()
        let frame = Rect2D(width: 160, height: 32)
        func span(_ tracking: Float) throws -> Int {
            let font = FontSpec(family: "Menlo-Bold", size: 16, tracking: tracking)
            let scene = RenderScene(viewport: frame.size, scale: 2, clearColor: .clear,
                textRuns: [.init(text: "MMMMMM", frame: frame, font: font)])
            let pixels = Pixels(try renderer.renderOffscreen(scene: scene))
            let columns = (0..<320).filter { pixels.ink($0..<($0 + 1), 0..<64) > 0 }
            let first = try #require(columns.first)
            let last = try #require(columns.last)
            return last - first
        }
        // Five gaps, two points per gap, two pixels per point.
        let delta = try span(2) - span(0)
        #expect(delta == 20)
    }

    @MainActor @Test func mouseDownRouting() throws {
        final class Receiver: NSResponder {
            var clicks = 0
            override func mouseDown(with event: NSEvent) { clicks += 1 }
        }
        let view = try SwiftalMetalView(frame: NSRect(x: 0, y: 0, width: 80, height: 40),
                                        renderer: MetalBackgroundRenderer())
        let receiver = Receiver()
        view.nextResponder = receiver
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 12, y: 10),
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        #expect(!view.mouseDownCanMoveWindow)
        #expect(!view.acceptsFirstMouse(for: event))
        view.allowsWindowDrag = true
        view.acceptsFirstMouseClick = true
        #expect(view.mouseDownCanMoveWindow)
        #expect(view.acceptsFirstMouse(for: event))
        var tap: Point2D?
        view.onPointerTap = { tap = $0; return true }
        view.mouseDown(with: event)
        #expect(tap == Point2D(x: 12, y: 30))
        #expect(receiver.clicks == 0)
        view.onPointerTap = { _ in false }
        view.mouseDown(with: event)
        #expect(receiver.clicks == 1)
        view.onPointerTap = nil
        view.mouseDown(with: event)
        #expect(receiver.clicks == 2)
    }

    @Test func crtPostProcessCoverageAndBypass() throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: .init(width: 120, height: 80), scale: 2,
                                clearColor: ColorRGBA(hex: 0x808080).opacity(0.5))
        renderer.submit(scene: scene)
        let baseline = try renderer.measureSubmittedFrame()
        renderer.setScreenEffect(.cyberpunkCRT())
        let crt = try renderer.measureSubmittedFrame()
        #expect(crt.drawCallCount == baseline.drawCallCount + 1)
        #expect(try renderer.measureSubmittedFrame(screenEffect: .off).drawCallCount == baseline.drawCallCount)
        let plain = Pixels(try renderer.renderOffscreen(scene: scene, screenEffect: .off))
        let glass = Pixels(try renderer.renderOffscreen(scene: scene, screenEffect: .cyberpunkCRT()))
        #expect(plain.rgba(0, 0) == plain.rgba(120, 80))
        #expect(glass.rgba(120, 80) != glass.rgba(120, 81))
        #expect(glass.rgba(120, 80) & 255 == plain.rgba(120, 80) & 255)
        let burst = Pixels(try renderer.renderOffscreen(scene: scene, screenEffect: .cyberpunkCRT(glitch: 1)))
        for x in [0, 239] {
            for y in [0, 159] {
                #expect(glass.rgba(x, y) == 0)
                #expect(burst.rgba(x, y) == 0)
            }
        }
    }

    @Test func launchTearsMoveCoverageBetweenSlices() throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: .init(width: 512, height: 180), scale: 1, clearColor: .clear,
                                primitives: [.init(frame: .init(x: 250, y: 0, width: 12, height: 180),
                                                   kind: .roundedRect, fill: ColorRGBA(hex: 0xffffff))])
        func edges(_ effect: CRTScreenEffect) throws -> [Int] {
            let pixels = Pixels(try renderer.renderOffscreen(scene: scene, screenEffect: effect))
            return (10..<170).map { y in (220..<290).first { pixels.rgba($0, y) & 255 > 127 } ?? -1 }
        }
        let effect = CRTScreenEffect.cyberpunkCRT(glitch: 1, time: 0.23)
        let torn = try edges(effect)
        #expect(torn.min()! > 220)
        #expect(torn.max()! - torn.min()! > 8)
        #expect(try edges(effect) == torn)
        #expect(try edges(.cyberpunkCRT(glitch: 1, time: 0.34)) != torn)
        #expect(try edges(.cyberpunkCRT(glitch: 1, reduceMotion: true)) == edges(.cyberpunkCRT()))
    }

    @Test func crtEnvelopePixels() throws {
        let renderer = try MetalBackgroundRenderer()
        let box = Rect2D(width: 120, height: 100)
        let scene = RenderScene(viewport: box.size, scale: 1, clearColor: .clear, primitives: [
            .init(frame: box, kind: .roundedRect, fill: ColorRGBA(hex: 0x102030), cornerRadius: 16)
        ])
        let normal = Pixels(try renderer.renderOffscreen(scene: scene, crtEnvelope: .identity))
        #expect(normal.rgba(60, 50) == 0x102030ff)
        for x in [0, 119] {
            for y in [0, 99] { #expect(normal.rgba(x, y) == 0) }
        }
        let collapsed = CRTEnvelope(scaleX: 1, scaleY: 0.08, brightness: 1.8, alpha: 1, flash: 0.7)
        let line = Pixels(try renderer.renderOffscreen(scene: scene, crtEnvelope: collapsed))
        let bytes = line.data as Data
        #expect(bytes.prefix(46 * line.stride).allSatisfy { $0 == 0 })
        #expect(bytes.suffix(46 * line.stride).allSatisfy { $0 == 0 })
        #expect(line.ink(16..<104, 46..<54) == 88 * 8)
        let center = line.rgba(60, 50)
        #expect((206...208).contains(center >> 24))
        #expect((center & 255) == 255)
        let narrow = Pixels(try renderer.renderOffscreen(scene: scene, crtEnvelope: .init(scaleX: 0.5)))
        #expect(narrow.ink(0..<30, 0..<100) == 0)
        #expect(narrow.ink(30..<90, 49..<51) == 120)
        #expect(narrow.ink(90..<120, 0..<100) == 0)
        let off = Pixels(try renderer.renderOffscreen(scene: scene, crtEnvelope: .init(alpha: 0, flash: 1)))
        #expect((off.data as Data).allSatisfy { $0 == 0 })
    }

    @Test func composite() throws {
        let renderer = try MetalBackgroundRenderer()
        let stream = GPURingStream(capacity: 5)
        stream.push(contentsOf: [0, 0.25, 1, 0.25, 0])
        renderer.registerStream(stream)
        let red = ColorRGBA(hex: 0xff0000)
        let green = ColorRGBA(hex: 0x00ff00)
        let blue = ColorRGBA(hex: 0x0000ff)
        func tile(_ x: Float, _ y: Float) -> Rect2D { .init(x: x, y: y, width: 40, height: 40) }
        let scene = RenderScene(viewport: .init(width: 220, height: 160), scale: 2, clearColor: .clear,
            primitives: [
                .init(frame: tile(5,5), kind: .roundedRect, fill: red, borderColor: blue,
                      borderWidth: 2, cornerRadius: 8, clipRect: .init(width: 34, height: 48)),
                .init(frame: tile(55,5), kind: .chamferRect, fill: green, cornerRadius: 12),
                .init(frame: tile(105,5), kind: .circle, fill: blue, param0: 5, param1: 0.5),
                .init(frame: tile(155,5), kind: .heatBar, fill: red, borderColor: green,
                      param0: 0.5, param1: 4, param2: 2),
                .init(frame: tile(5,55), kind: .lineSegment, fill: green, borderWidth: 4,
                      glowRadius: 3, param0: 5, param1: 75, param2: 45, param3: 75),
                .init(frame: tile(55,55), kind: .glassPanel, fill: blue, borderColor: .white,
                      borderWidth: 1, cornerRadius: 5, param0: 1, param1: 0.5),
                .init(frame: .init(x: 110, y: 55, width: 90, height: 40), kind: .sparklineSlot,
                      fill: red, glowRadius: 2, param0: 3, param1: 0.2, streamID: stream.id)
            ], textRuns: [
                .init(text: "한글", frame: .init(x: 5, y: 110, width: 55, height: 28), font: .headline),
                .init(text: "Metal", frame: .init(x: 60, y: 110, width: 60, height: 28), alignment: .center),
                .init(text: "1234", frame: .init(x: 125, y: 110, width: 75, height: 28),
                      font: .readout, color: .white, alignment: .trailing, opacity: 0.5,
                      clipRect: .init(width: 185, height: 150))
            ])
        let image = try renderer.renderOffscreen(scene: scene)
        #expect(image.width == 440 && image.height == 320)
        let pixels = Pixels(image)
        #expect(pixels.rgba(50,50) == 0xff0000ff)
        #expect(pixels.rgba(12,50) == 0x0000ffff)
        #expect(pixels.rgba(74,50) == 0)
        #expect(pixels.rgba(150,50) == 0x00ff00ff)
        #expect(pixels.rgba(116,16) == 0)
        #expect(pixels.rgba(282,50) == 0x0000ffff)
        #expect(pixels.rgba(218,50) == 0)
        #expect(pixels.rgba(250,50) == 0)
        #expect(pixels.rgba(318,50) == 0xff0000ff)
        #expect(pixels.rgba(329,50) == 0)
        #expect(pixels.rgba(380,50) == 0x00ff00ff)
        #expect(pixels.rgba(50,150) == 0x00ff00ff)
        #expect(pixels.rgba(50,157) & 255 > 0)
        #expect(pixels.rgba(150,150) == 0x00008080)
        #expect(pixels.ink(10..<90, 220..<276) > 100)
        #expect(pixels.ink(120..<240, 220..<276) > 100)
        #expect(pixels.ink(250..<300, 220..<276) == 0)
        #expect(pixels.ink(300..<370, 220..<276) > 100)
        #expect(pixels.ink(370..<400, 220..<276) == 0)
        #expect(renderer.metrics.drawCallCount == 3)
        #expect(renderer.metrics.glyphCount == 11)
        #expect(pixels.rgba(310,112) == 0xff0000ff)
        stream.push(0)
        let updated = Pixels(try renderer.renderOffscreen(scene: scene))
        #expect(updated.rgba(310,112) == 0)
        #expect(updated.rgba(265,112) == 0xff0000ff)
        #expect(renderer.metrics.frameCounter == 2)
    }

    @Test func paintOrderAndContinuousBar() throws {
        let renderer = try MetalBackgroundRenderer()
        let box = Rect2D(width: 60, height: 20)
        let scene = RenderScene(viewport: box.size, scale: 1, clearColor: .black, primitives: [
            .init(frame: box, kind: .circle, fill: .white, zIndex: 1),
            .init(frame: box, kind: .roundedRect, fill: .yellow),
            .init(frame: box, kind: .heatBar, fill: .cyan, borderColor: .green, param0: 0.5,
                  clipRect: .init(width: 25, height: 20), zIndex: 1)
        ])
        let pixels = Pixels(try renderer.renderOffscreen(scene: scene))
        #expect(pixels.rgba(23,10) == 0x35f6ffff)
        #expect(pixels.rgba(28,10) == 0xffffffff)
        #expect(pixels.rgba(52,10) == 0xfcee09ff)
        #expect(renderer.metrics.drawCallCount == 1)
    }

    @Test func tenThousand() throws {
        let renderer = try MetalBackgroundRenderer()
        let items = (0..<10_000).map { i in
            RenderPrimitive(frame: Rect2D(x: Float(i % 100) * 10, y: Float(i / 100) * 10,
                                          width: 9, height: 9),
                            kind: i.isMultiple(of: 2) ? .roundedRect : .chamferRect,
                            fill: .cyan, borderColor: .surface, borderWidth: 1, cornerRadius: 2)
        }
        let scene = RenderScene(viewport: Size2D(width: 1000, height: 1000), scale: 1, primitives: items)
        let stats = try renderer.benchmarkOffscreen(scene: scene, iterations: 30)
        print(String(format: "Metal 10000 x %d draws=%d CPU avg/p95 %.4f/%.4f ms GPU avg/p95 %.4f/%.4f ms wall %.4f ms/frame",
                     stats.iterations, stats.drawCallCount, stats.averageCPUEncodeMS, stats.p95CPUEncodeMS,
                     stats.averageGPUMS, stats.p95GPUMS, stats.averageFrameMS))
        #expect(renderer.metrics.primitiveCount == 10_000)
        #expect(stats.drawCallCount == 1)
        #expect(stats.averageGPUMS > 0)
        #expect(stats.averageFrameMS < 16)
        #expect(stats.p95CPUEncodeMS + stats.p95GPUMS < 16)
    }

    @Test func atlasRepackingPreservesEarlierGlyphs() throws {
        let renderer = try MetalBackgroundRenderer()
        let text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let runs = text.enumerated().map { index, letter in
            TextRun(text: String(letter), frame: .init(x: Float(index % 6) * 220,
                y: Float(index / 6) * 240, width: 220, height: 240),
                font: .init(size: 184, weight: .bold), alignment: .center)
        }
        let scene = RenderScene(viewport: .init(width: 1320, height: 1200), scale: 2,
                                clearColor: .clear, textRuns: runs)
        let pixels = Pixels(try renderer.renderOffscreen(scene: scene))
        #expect(pixels.ink(0..<440, 0..<480) > 5000)
        #expect(pixels.ink(440..<880, 1920..<2400) > 5000)
        #expect(renderer.metrics.glyphCount == 26)
        #expect(renderer.metrics.drawCallCount == 1)
    }

    @Test func growingBuffers() throws {
        let renderer = try MetalBackgroundRenderer()
        let tile = Rect2D(width: 3, height: 3)
        let item = RenderPrimitive(frame: tile, kind: .roundedRect, fill: .green)
        var scene = RenderScene(viewport: Size2D(width: 1600, height: 1000), scale: 1, primitives: [item])
        _ = try renderer.renderOffscreen(scene: scene)
        scene.primitives = (0..<100_000).map { i in
            var next = item
            next.frame.x = Float(i % 400) * 4
            next.frame.y = Float(i / 400) * 4
            return next
        }
        let pixels = Pixels(try renderer.renderOffscreen(scene: scene))
        #expect(pixels.rgba(1,1) == 0x39ffaaff)
        #expect(pixels.rgba(1597,997) == 0x39ffaaff)
        #expect(renderer.metrics.drawCallCount == 1)
    }

    @MainActor @Test func hostView() async throws {
        let renderer = try MetalBackgroundRenderer()
        let view = SwiftalMetalView(frame: NSRect(x: 0, y: 0, width: 80, height: 40), renderer: renderer)
        let layer = try #require(view.layer as? CAMetalLayer)
        #expect(layer.pixelFormat == .bgra8Unorm)
        #expect(layer.framebufferOnly && !layer.isOpaque && !layer.presentsWithTransaction)
        var size = Size2D.zero
        view.onViewportChange = { viewport, _ in size = viewport }
        view.setFrameSize(NSSize(width: 100, height: 60))
        #expect(size == Size2D(width: 100, height: 60))
        #expect(layer.drawableSize.width == 100 * layer.contentsScale)
        view.submit(scene: RenderScene(viewport: size, scale: Float(layer.contentsScale),
            primitives: [.init(frame: .init(origin: .zero, size: size), kind: .roundedRect, fill: .white)]))
        try await Task.sleep(for: .milliseconds(20))
        #expect(renderer.metrics.frameCounter == 0)
        #expect(renderer.render(to: layer))
        for _ in 0..<200 where renderer.metrics.frameCounter == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(renderer.metrics.frameCounter == 1)
        #expect(renderer.metrics.drawCallCount == 1)
    }

    @Test func concurrentSubmissions() async throws {
        let renderer = try MetalBackgroundRenderer()
        let stream = GPURingStream(capacity: 32)
        stream.push(contentsOf: [0, 1])
        renderer.registerStream(stream)
        let box = Rect2D(width: 64, height: 64)
        let scene = RenderScene(viewport: box.size, scale: 1, primitives: [
            .init(frame: box, kind: .sparklineSlot, fill: .white, param0: 2, streamID: stream.id)
        ])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for i in 0..<500 {
                        var update = scene
                        update.revision = UInt64(worker * 500 + i)
                        renderer.submit(scene: update)
                        renderer.setCRTEnvelope(.init(scaleY: Float(i) / 500))
                        stream.push(Float(i % 10) / 10)
                        _ = renderer.metrics
                    }
                }
            }
            for _ in 0..<3 {
                group.addTask {
                    let stats = try renderer.benchmarkOffscreen(scene: scene, iterations: 20)
                    #expect(stats.drawCallCount == 1)
                }
            }
            try await group.waitForAll()
        }
        #expect(renderer.metrics.frameCounter == 69)
        #expect(stream.generation == 4001)
    }
}
