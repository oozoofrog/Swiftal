import AppKit
import CoreGraphics
import CoreVideo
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

    /// Pixels with any color channel above 32. Additive VFX keep alpha at `0.45 ×` coverage.
    func lit(_ xs: Range<Int>, _ ys: Range<Int>) -> Int {
        var count = 0
        for y in ys {
            for x in xs where rgba(x, y) >> 8 & 0xE0E0E0 != 0 { count += 1 }
        }
        return count
    }

    func differences(from other: Pixels, _ xs: Range<Int>, _ ys: Range<Int>) -> Int {
        ys.reduce(0) { sum, y in sum + xs.count { rgba($0, y) != other.rgba($0, y) } }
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
@MainActor struct SwiftalMetalTests {
    @Test func crtInputMatchesRenderedTargetsAcrossTheScreen() async throws {
        let renderer = try MetalBackgroundRenderer()
        let size = Size2D(width: 320, height: 760)
        let fx = CRTScreenEffect(curvature: 0.035, chromaticAberration: 0, bloom: 0)
        let targets = [Point2D(x: 12, y: 16), .init(x: 308, y: 16), .init(x: 160, y: 380),
                       .init(x: 12, y: 744), .init(x: 308, y: 744)]
        let boxes = targets.map { Rect2D(x: $0.x - 3, y: $0.y - 3, width: 6, height: 6) }
        for scale: Float in [1, 2] {
            let scene = RenderScene(viewport: size, scale: scale, clearColor: .clear,
                                    primitives: boxes.map { RenderPrimitive(frame: $0, kind: .roundedRect, fill: .cyan) })
            renderer.submit(scene: scene)
            renderer.setScreenEffect(fx)
            let pixels = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: fx))
            for (target, box) in zip(targets, boxes) {
                var hits = 0
                for y in Int((target.y - 32) * scale)...Int((target.y + 32) * scale) where y >= 0 && y < Int(size.height * scale) {
                    for x in Int((target.x - 16) * scale)...Int((target.x + 16) * scale) where x >= 0 && x < Int(size.width * scale) {
                        guard pixels.rgba(x, y) & 255 > 192 else { continue }
                        let display = Point2D(x: (Float(x) + 0.5) / scale, y: (Float(y) + 0.5) / scale)
                        #expect(box.contains(renderer.scenePoint(fromDisplay: display)))
                        hits += 1
                    }
                }
                #expect(hits >= 8)
            }
            #expect(renderer.scenePoint(fromDisplay: .zero).x < 0)
            #expect(renderer.scenePoint(fromDisplay: targets[2]) == targets[2])
            renderer.setScreenEffect(.off)
            #expect(renderer.scenePoint(fromDisplay: targets[0]) == targets[0])
        }
    }

    @MainActor @Test func appKitUsesOneCRTMappingForCursorClickAndDrag() throws {
        let frame = NSRect(x: 0, y: 0, width: 320, height: 760)
        let renderer = try MetalBackgroundRenderer()
        let view = SwiftalMetalView(frame: frame, renderer: renderer)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = view
        let box = Rect2D(x: 4, y: 4, width: 14, height: 14)
        renderer.submit(scene: RenderScene(viewport: .init(width: 320, height: 760),
                                          hitRegions: [.init(nodeID: 1, frame: box, cursor: .pointingHand)]))
        renderer.setScreenEffect(.init(curvature: 0.035))
        let display = Point2D(x: 20, y: 30)
        let target = renderer.scenePoint(fromDisplay: display)
        #expect(!box.contains(display) && box.contains(target))
        var hover: Point2D?, click: Point2D?
        var events: [PointerEvent] = []
        view.onPointerMove = { hover = $0 }
        view.onPointerTap = { click = $0; return true }
        view.onPointerEvent = { events.append($0); return true }
        func mouse(_ type: NSEvent.EventType, _ point: Point2D) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: .init(x: CGFloat(point.x), y: frame.height - CGFloat(point.y)),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0))
        }
        let oldCursor = NSCursor.current
        defer { oldCursor.set() }
        view.mouseMoved(with: try mouse(.mouseMoved, display))
        #expect(hover == target && NSCursor.current == .pointingHand)
        view.mouseDown(with: try mouse(.leftMouseDown, display))
        #expect(click == target && events.first?.location == target)
        let end = Point2D(x: 25, y: 39)
        let final = renderer.scenePoint(fromDisplay: end)
        view.mouseDragged(with: try mouse(.leftMouseDragged, end))
        #expect(events.last?.delta == Point2D(x: final.x - target.x, y: final.y - target.y))
        view.mouseUp(with: try mouse(.leftMouseUp, end))
        #expect(events.last?.location == final)
        renderer.setScreenEffect(.off)
        view.mouseMoved(with: try mouse(.mouseMoved, display))
        #expect(hover == display && NSCursor.current == .arrow)
    }

    @Test func envelopeWakesRenderer() throws {
        let renderer = try MetalBackgroundRenderer()
        renderer.setCRTEnvelope(.init(scaleY: 0.08))
        renderer.setCRTEnvelope(.identity)
        #expect(renderer.sentRevision == 2)
        renderer.beginUpdate()
        renderer.setCRTEnvelope(.init(scaleY: 0.08))
        renderer.setCRTEnvelope(.identity)
        #expect(renderer.sentRevision == 2)
        renderer.endUpdate()
        #expect(renderer.sentRevision == 3)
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

    @Test func trackingWidensRenderedGlyphSpan() async throws {
        let renderer = try MetalBackgroundRenderer()
        let frame = Rect2D(width: 160, height: 32)
        func span(_ tracking: Float) async throws -> Int {
            let font = FontSpec(family: "Menlo-Bold", size: 16, tracking: tracking)
            let scene = RenderScene(viewport: frame.size, scale: 2, clearColor: .clear,
                textRuns: [.init(text: "MMMMMM", frame: frame, font: font)])
            let pixels = Pixels(try await renderer.renderOffscreen(scene: scene))
            let columns = (0..<320).filter { pixels.ink($0..<($0 + 1), 0..<64) > 0 }
            let first = try #require(columns.first)
            let last = try #require(columns.last)
            return last - first
        }
        // Five gaps, two points per gap, two pixels per point.
        let delta = try await span(2) - span(0)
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

    @Test func aVacatedBezelLeavesTransparentPixelsAtEveryEdge() async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: .init(width: 160, height: 200), scale: 2, clearColor: .clear,
            primitives: [
                RenderPrimitive(frame: .init(x: 0, y: 0, width: 160, height: 200),
                                kind: .roundedRect, fill: ColorRGBA(hex: 0x090a15), borderColor: .cyan, borderWidth: 2),
                RenderPrimitive(frame: .init(x: 77, y: 89, width: 6, height: 6),
                                kind: .roundedRect, fill: .cyan)
            ], particleAttraction: ParticleAttraction(center: .init(x: 80, y: 92), protectedRadius: 15,
                                                    strength: 1, pulseStart: 0))
        let start = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 0))
        let peak = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 12))
        let end = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 22))
        for (x, y) in [(2,200), (318,200), (160,2), (160,398), (150,200)] {
            #expect(start.rgba(x,y) & 255 == 255)
            #expect(peak.rgba(x,y) == 0)
            #expect(end.rgba(x,y) == start.rgba(x,y))
        }
        #expect(peak.rgba(160,184) == start.rgba(160,184))

        var held = scene
        held.particleAttraction?.playback = .hold
        held.accessibilityNodes = [AccessibilityNode(id: 1, frame: .init(x: 4, y: 15, width: 45, height: 18),
                                                     focusID: "row")]
        let waiting = Pixels(try await renderer.renderOffscreen(scene: held, animationClock: 21))
        for time in [22.0, 44, 256, 3600] {
            let still = Pixels(try await renderer.renderOffscreen(scene: held, focusedID: "row", animationClock: time,
                                                            glassPointer: .init(x: 154, y: 100)))
            #expect(CFEqual(still.data, waiting.data))
            #expect(still.rgba(160,184) == start.rgba(160,184))
            for (x, y) in [(2,200), (318,200), (160,2), (160,398), (150,200), (22,44)] {
                #expect(still.rgba(x,y) == 0)
            }
        }
        held.particleAttraction?.pulseStart = GPUMotionClock.now() - 23
        renderer.submit(scene: held)
        #expect(!renderer.isAnimating)
    }

    @Test @MainActor func inclinedInfallSweepsAcrossTheAxisBeforeReachingTheOrbit() async throws {
        let renderer = try MetalBackgroundRenderer()
        // Start with a single white chip bank entirely to the right of the center line.
        var flow = ParticleAttraction(center: .init(x: 150, y: 150), protectedRadius: 10, strength: 1, pulseStart: 0)
        flow.playback = .orbit(commit: nil, release: nil)
        flow.focalDiameter = 9
        flow.vortex = .init(inclination: 1.04, roll: -0.24, turns: 1.36)
        let scene = RenderScene(viewport: .init(width: 300, height: 300), scale: 2, clearColor: .clear,
            primitives: [RenderPrimitive(frame: .init(x: 246, y: 133, width: 32, height: 34),
                                         kind: .roundedRect, fill: ColorRGBA(hex: 0xffffff))],
            particleAttraction: flow)
        func frame(_ t: Double) async throws -> Pixels {
            Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: t))
        }
        let first = try await frame(0)
        #expect(first.lit(486..<560, 260..<340) > 3500)
        #expect(first.lit(0..<280, 0..<600) == 0)
        var crossing = [Pixels]()
        for t in [11.0, 12, 13, 14, 15] { crossing.append(try await frame(t)) }
        #expect(crossing.map { $0.lit(20..<248, 190..<410) }.max() ?? 0 > 70)
        let settled = try await frame(23)
        #expect(settled.lit(0..<200, 0..<600) == 0)
        let resumed = try await frame(13)
        #expect(CFEqual(resumed.data, crossing[2].data))
    }

    @Test func reversingDiskInclinationExchangesTheNearAndFarArcs() async throws {
        let renderer = try MetalBackgroundRenderer()
        func coverage(_ inclination: Float) async throws -> Int {
            var flow = ParticleAttraction(center: .init(x: 150, y: 150), protectedRadius: 9, strength: 1, pulseStart: 0)
            flow.playback = .orbit(commit: nil, release: nil)
            flow.vortex = .init(inclination: inclination, roll: 0, turns: 1.36)
            let scene = RenderScene(viewport: .init(width: 300, height: 300), scale: 2, clearColor: .clear,
                primitives: [RenderPrimitive(frame: .init(x: 244, y: 134, width: 34, height: 32),
                                             kind: .roundedRect, fill: ColorRGBA(hex: 0xffffff))],
                particleAttraction: flow)
            let image = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 10.8))
            return image.lit(0..<600,0..<600)
        }
        let near = try await coverage(1.04), far = try await coverage(-1.04)
        #expect(far > 0 && near > 2 * far)
    }

    @Test func burstEmitterMovesBeforeReleaseWithoutLeavingInkInThePanel() async throws {
        let renderer = try MetalBackgroundRenderer()
        var scene = RenderScene(viewport: .init(width: 200, height: 200), scale: 2,
                                clearColor: .clear, primitives: [])
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 1, strength: 1, pulseStart: 256)
        flow.playback = .burst
        let point = ParticleAttraction.BurstPoint(from: [0, 4, 0], to: [0, 30, 0], diameter: 4, color: .cyan)
        flow.burstSource = .init(emitters: [point], surrounding: [])
        scene.particleAttraction = flow
        func frame(_ offset: Double) async throws -> Pixels {
            Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 256 + offset))
        }
        #expect(try await frame(-1.5).ink(0..<400, 0..<400) == 0)
        #expect(try await frame(-0.64).lit(190..<210, 204..<228) > 0)
        #expect(try await frame(-0.05).lit(190..<210, 254..<266) > 0)
        #expect(try await frame(3.16).ink(0..<400, 0..<400) == 0)
        await renderer.releaseResources(.allRecreatable)
        #expect(await renderer.resourceSnapshot().geometryBufferBytes == 0)
    }

    @Test func burstHasDirectionalPlumesAndLandsBeforeTheCutoff() async throws {
        let renderer = try MetalBackgroundRenderer()
        let panel = RenderScene(viewport: .init(width: 360, height: 360), scale: 2, clearColor: .clear, primitives: [
            RenderPrimitive(frame: .init(x: 0, y: 0, width: 360, height: 360), kind: .roundedRect,
                            fill: ColorRGBA(hex: 0x426482), borderColor: .cyan, borderWidth: 2)
        ])
        var scene = panel
        var flow = ParticleAttraction(center: .init(x: 180, y: 180), protectedRadius: 1, strength: 1, pulseStart: 4)
        flow.playback = .burst
        scene.particleAttraction = flow
        let shot = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 4.4))
        // On a uniform square, a circular wave would put nearly equal energy in each sector.
        var sectors = [Double](repeating: 0, count: 24)
        for y in 100..<620 {
            for x in 100..<620 {
                let dx = Double(x) - 359.5, dy = Double(y) - 359.5
                guard (112...251).contains(hypot(dx,dy)) else { continue }
                let angle = atan2(dy,dx) / (2 * Double.pi) + 0.5
                sectors[Int(angle * 24)] += Double(shot.rgba(x,y) & 255)
            }
        }
        let mean = sectors.reduce(0, +) / 24
        let variation = sqrt(sectors.reduce(0) { $0 + pow($1 / max(1, mean) - 1, 2) } / 24)
        #expect(mean > 0)
        #expect(variation > 0.23)
        let landed = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 7.15))
        let target = Pixels(try await renderer.renderOffscreen(scene: panel))
        #expect(CFEqual(landed.data, target.data))
    }

    @Test func orbitRetainsMotionAndTheBurstLandsOnTheReceivingScene() async throws {
        let renderer = try MetalBackgroundRenderer()
        let target = RenderScene(viewport: .init(width: 200, height: 200), scale: 2, clearColor: .clear,
            primitives: [
                RenderPrimitive(frame: .init(x: 0, y: 0, width: 200, height: 200),
                                kind: .roundedRect, fill: ColorRGBA(hex: 0x070810), borderColor: .cyan, borderWidth: 2),
                RenderPrimitive(frame: .init(x: 96, y: 96, width: 8, height: 8),
                                kind: .roundedRect, fill: ColorRGBA(hex: 0x178999))
            ])
        var scene = target
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 12, strength: 1, pulseStart: 0)
        flow.focalDiameter = 8
        flow.playback = .orbit(commit: nil, release: nil)
        func frame(_ time: Double) async throws -> Pixels {
            scene.particleAttraction = flow
            return Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: time))
        }
        let first = try await frame(0), held = try await frame(22), next = try await frame(22.5), wrap = try await frame(278)
        #expect(!CFEqual(held.data, next.data))
        #expect(CFEqual(held.data, wrap.data))
        #expect(held.lit(174..<226,174..<226) > first.lit(174..<226,174..<226))
        #expect((held.rgba(200,200) >> 8) & 255 > (first.rgba(200,200) >> 8) & 255)
        #expect(held.lit(0..<400,0..<400) == held.lit(148..<252,148..<252))
        #expect(held.lit(148..<252,148..<252) > held.lit(174..<226,174..<226))
        // A fresh renderer sees the same light field after a reboot. An absolute epoch
        // must retain the angular precision of the original subsecond time.
        let epoch = 3_200_000 * GPUMotionClock.wrapPeriod
        flow.pulseStart = epoch
        let fresh = try MetalBackgroundRenderer()
        scene.particleAttraction = flow
        let restored = Pixels(try await fresh.renderOffscreen(scene: scene, animationClock: epoch + 22.5))
        #expect(CFEqual(next.data, restored.data))
        let advanced = Pixels(try await fresh.renderOffscreen(scene: scene, animationClock: epoch + 22.516))
        #expect(!CFEqual(advanced.data, restored.data))
        flow.pulseStart = 0
        flow.playback = .orbit(commit: 1, release: 4)
        let compressed = try await frame(3)
        #expect(compressed.rgba(3,3) == 0)
        let departed = try await frame(4.7)
        #expect(departed.ink(0..<400,0..<400) == 0)
        flow.playback = .burst
        flow.pulseStart = 4
        let before = try await frame(3.99), flash = try await frame(4), halfway = try await frame(5.4)
        #expect(before.ink(0..<400,0..<400) == 0)
        #expect(flash.rgba(200,200) & 255 > 190)
        #expect(halfway.lit(0..<400,0..<400) > 0 && halfway.rgba(2,2) == 0)
        let finished = try await frame(4 + ParticleAttraction.burstDuration + 0.01)
        let ordinary = Pixels(try await renderer.renderOffscreen(scene: target))
        #expect(CFEqual(finished.data, ordinary.data))
        flow.pulseStart = epoch + 4
        let old = try await frame(epoch + 86_400)
        #expect(CFEqual(old.data, ordinary.data))
    }

    @Test func suctionStartsBesideTheAnchorAndSpeedsUpAsChipsApproach() async throws {
        let renderer = try MetalBackgroundRenderer()
        // Both patches lie on the same ray from an off-center sink.
        let scene = RenderScene(viewport: .init(width: 240, height: 160), scale: 2,
                                clearColor: ColorRGBA(hex: 0x000000), primitives: [
            RenderPrimitive(frame: .init(x: 120, y: 72, width: 12, height: 16),
                            kind: .roundedRect, fill: ColorRGBA(hex: 0xff0000)),
            RenderPrimitive(frame: .init(x: 220, y: 72, width: 12, height: 16),
                            kind: .roundedRect, fill: ColorRGBA(hex: 0x00ff00))
        ], particleAttraction: ParticleAttraction(center: .init(x: 83, y: 80), protectedRadius: 10,
                                                strength: 1, pulseStart: 0))
        func frame(_ t: Double) async throws -> Pixels {
            Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: t))
        }
        func nearX(_ p: Pixels) throws -> Double {
            var sum = 0, count = 0
            for y in 120..<200 {
                for x in 166..<310 where p.rgba(x, y) >> 24 > 48 {
                    sum += x
                    count += 1
                }
            }
            try #require(count > 40)
            return Double(sum) / Double(count)
        }
        let first = try await frame(0), near = try await frame(6), both = try await frame(11)
        let x0 = try nearX(first), x4 = try await nearX(frame(4))
        let x6 = try nearX(near), x8 = try await nearX(frame(8))
        #expect(abs(x4 - x0) < 2)
        #expect(x4 - x6 > 2)
        #expect(x6 - x8 > x4 - x6)
        #expect(near.lit(440..<464, 144..<176) == 24 * 32)
        #expect(both.lit(440..<464, 144..<176) < 24 * 32 / 2)
        #expect(both.lit(350..<440, 120..<200) > 80)
        #expect(both.lit(240..<264, 144..<176) == 0)
    }

    @Test func particlesTransferSceneColorsAndFollowTheVisibleAnchor() async throws {
        let renderer = try MetalBackgroundRenderer()
        var scene = RenderScene(viewport: .init(width: 200, height: 120), scale: 2, clearColor: ColorRGBA(hex: 0x000000),
                                primitives: [
                                    RenderPrimitive(frame: .init(x: 4, y: 0, width: 40, height: 120),
                                                    kind: .roundedRect, fill: ColorRGBA(hex: 0xff0000)),
                                    RenderPrimitive(frame: .init(x: 156, y: 0, width: 40, height: 120),
                                                    kind: .roundedRect, fill: ColorRGBA(hex: 0x00ff00))
                                ])
        var field = ParticleAttraction(center: .init(x: 100, y: 60), protectedRadius: 10,
                                       strength: 1, pulseStart: 255.5)
        field.protectedRegion = .init(x: 0, y: 0, width: 50, height: 20)
        field.protectedBottomInset = 16
        let baseline = Pixels(try await renderer.renderOffscreen(scene: scene))
        let reduced = CRTScreenEffect.cyberpunkCRT(reduceMotion: true)
        let still = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: reduced))
        scene.particleAttraction = field
        func render(_ t: Double, _ effect: CRTScreenEffect = .off) async throws -> Pixels {
            Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: effect, animationClock: t))
        }
        // Start either side of a 256-second clock wrap. A red or green
        // chip should take several seconds to get into the empty middle.
        let first = try await render(255.5)
        let early = try await render(256.5)
        let peeling = try await render(263.5)
        let halfway = try await render(267.5)
        let next = try await render(277.5)
        let middle = 100..<300
        #expect(first.lit(middle, 40..<200) == 0)
        #expect(early.lit(middle, 40..<200) == 0)
        #expect(next.lit(middle, 40..<200) == 0)
        var red = 0, green = 0, missing = 0, initial = 0
        for y in 80..<164 {
            for x in 100..<176 where halfway.rgba(x, y) >> 24 > 48 { red += 1 }
            for x in 224..<300 where (halfway.rgba(x, y) >> 16) & 255 > 48 { green += 1 }
            for x in 10..<70 {
                if halfway.rgba(x, y) >> 24 < 40 && halfway.rgba(x, y) & 255 < 140 { missing += 1 }
                if early.rgba(x, y) >> 24 < 40 { initial += 1 }
            }
        }
        // Require both physical vacancies and transport. A trail painted
        // over an intact source would leave every source pixel opaque.
        #expect(red > 250 && green > 250)
        #expect(missing > 3800 && initial < 500)
        let part = peeling.lit(10..<80, 80..<164)
        #expect(part > halfway.lit(10..<80, 80..<164))
        #expect(part < early.lit(10..<80, 80..<164))
        #expect(next.lit(10..<80, 80..<164) == first.lit(10..<80, 80..<164))
        #expect(halfway.lit(196..<204, 116..<124) == 0)
        #expect(halfway.rgba(18, 12) == baseline.rgba(18, 12))
        #expect(halfway.rgba(360, 228) == baseline.rgba(360, 228))
        #expect(try await render(267.5, reduced).data as Data == still.data as Data)
        #expect(try await render(267.5, .cyberpunkCRT()).lit(middle, 40..<200) > 50)
        let pointer = Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: 267.5,
                                                          glassPointer: .init(x: 20, y: 60)))
        scene.accessibilityNodes = [AccessibilityNode(id: 1, frame: .init(x: 6, y: 43, width: 28, height: 32),
                                                        focusID: "row")]
        let focused = Pixels(try await renderer.renderOffscreen(scene: scene, focusedID: "row", animationClock: 267.5))
        for image in [pointer, focused] {
            #expect(image.lit(24..<58, 98..<140) == 34 * 42)
            #expect(image.lit(336..<386, 88..<148) < 1750)
        }
        renderer.submit(scene: scene)
        #expect(renderer.isAnimating)
        renderer.setScreenEffect(reduced)
        #expect(!renderer.isAnimating)
        field.scrollGroup = 1
        scene.particleAttraction = field
        scene.scrollRegions = [.init(id: "device", groupId: 1, viewport: .init(width: 200, height: 100),
                                     contentSize: .init(width: 200, height: 320))]
        let away = try await renderer.renderOffscreen(scene: scene, animationClock: 267.5,
                                                scrollOffsets: ["device": .init(x: 0, y: 140)])
        #expect(Pixels(away).data as Data == baseline.data as Data)
        scene.primitives = []
        #expect(try await render(267.5).lit(0..<400, 0..<240) == 0)
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes > 0)
        await renderer.releaseResources(.allRecreatable)
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes == 0)
    }

    @Test func crtPostProcessCoverageAndBypass() async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: .init(width: 120, height: 80), scale: 2,
                                clearColor: ColorRGBA(hex: 0x808080).opacity(0.5))
        renderer.submit(scene: scene)
        let baseline = try await renderer.measureSubmittedFrame()
        renderer.setScreenEffect(.cyberpunkCRT())
        let crt = try await renderer.measureSubmittedFrame()
        #expect(crt.drawCallCount == baseline.drawCallCount + 1)
        #expect(try await renderer.measureSubmittedFrame(screenEffect: .off).drawCallCount == baseline.drawCallCount)
        let plain = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: .off))
        let glass = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: .cyberpunkCRT()))
        #expect(plain.rgba(0, 0) == plain.rgba(120, 80))
        #expect(glass.rgba(120, 80) != glass.rgba(120, 81))
        #expect(glass.rgba(120, 80) & 255 == plain.rgba(120, 80) & 255)
        let burst = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: .cyberpunkCRT(glitch: 1)))
        for x in [0, 239] {
            for y in [0, 159] {
                #expect(glass.rgba(x, y) == 0)
                #expect(burst.rgba(x, y) == 0)
            }
        }
    }

    @Test func launchTearsMoveCoverageBetweenSlices() async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: .init(width: 512, height: 180), scale: 1, clearColor: .clear,
                                primitives: [.init(frame: .init(x: 250, y: 0, width: 12, height: 180),
                                                   kind: .roundedRect, fill: ColorRGBA(hex: 0xffffff))])
        func edges(_ effect: CRTScreenEffect) async throws -> [Int] {
            let pixels = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: effect))
            return (10..<170).map { y in (220..<290).first { pixels.rgba($0, y) & 255 > 127 } ?? -1 }
        }
        let effect = CRTScreenEffect.cyberpunkCRT(glitch: 1, time: 0.23)
        let torn = try await edges(effect)
        #expect(torn.min()! > 220)
        #expect(torn.max()! - torn.min()! > 8)
        #expect(try await edges(effect) == torn)
        #expect(try await edges(.cyberpunkCRT(glitch: 1, time: 0.34)) != torn)
        #expect(try await edges(.cyberpunkCRT(glitch: 1, reduceMotion: true)) == edges(.cyberpunkCRT()))
    }

    @Test func crtEnvelopePixels() async throws {
        let renderer = try MetalBackgroundRenderer()
        let box = Rect2D(width: 120, height: 100)
        let scene = RenderScene(viewport: box.size, scale: 1, clearColor: .clear, primitives: [
            .init(frame: box, kind: .roundedRect, fill: ColorRGBA(hex: 0x102030), cornerRadius: 16)
        ])
        let normal = Pixels(try await renderer.renderOffscreen(scene: scene, crtEnvelope: .identity))
        #expect(normal.rgba(60, 50) == 0x102030ff)
        for x in [0, 119] {
            for y in [0, 99] { #expect(normal.rgba(x, y) == 0) }
        }
        let collapsed = CRTEnvelope(scaleX: 1, scaleY: 0.08, brightness: 1.8, alpha: 1, flash: 0.7)
        let line = Pixels(try await renderer.renderOffscreen(scene: scene, crtEnvelope: collapsed))
        let bytes = line.data as Data
        #expect(bytes.prefix(46 * line.stride).allSatisfy { $0 == 0 })
        #expect(bytes.suffix(46 * line.stride).allSatisfy { $0 == 0 })
        #expect(line.ink(16..<104, 46..<54) == 88 * 8)
        let center = line.rgba(60, 50)
        #expect((206...208).contains(center >> 24))
        #expect((center & 255) == 255)
        let narrow = Pixels(try await renderer.renderOffscreen(scene: scene, crtEnvelope: .init(scaleX: 0.5)))
        #expect(narrow.ink(0..<30, 0..<100) == 0)
        #expect(narrow.ink(30..<90, 49..<51) == 120)
        #expect(narrow.ink(90..<120, 0..<100) == 0)
        let off = Pixels(try await renderer.renderOffscreen(scene: scene, crtEnvelope: .init(alpha: 0, flash: 1)))
        #expect((off.data as Data).allSatisfy { $0 == 0 })
    }

    // The same phase probe used on NSGlassEffectView (2x) and UIGlassEffect (3x).
    // A flat tint changes amplitude but cannot fake the displacement of a sinusoid.
    @Test func glassPhaseResponse() async throws {
        let renderer = try MetalBackgroundRenderer()
        func probe(_ profile: GlassProfile, _ appearance: GlassAppearance = .light, scale: Int, height: Int, expected: [Double]) async throws {
            let width = 384
            let s = Float(scale)
            var panel = RenderPrimitive(frame: .init(x: 64, y: 0, width: 256, height: Float(height)),
                                        kind: .glassPanel, cornerRadius: 24)
            panel.glassProfile = profile
            panel.glassAppearance = appearance
            var phases = [Pixels]()
            for phase in 0..<4 {
                var bars = [RenderPrimitive]()
                for i in 0..<(width * scale) {
                    let x = Float(i) / s
                    let angle = (x + 0.5 / s) * .pi / 64 + Float(phase) * .pi / 2
                    let v = 0.5 + 0.26 * cos(angle)
                    bars.append(.init(frame: .init(x: x, y: 0, width: 1 / s, height: Float(height)),
                                      kind: .roundedRect, fill: .init(r: v, g: v, b: v)))
                }
                let scene = RenderScene(viewport: .init(width: Float(width), height: Float(height)),
                                        scale: s, clearColor: .black, primitives: bars + [panel])
                phases.append(Pixels(try await renderer.renderOffscreen(scene: scene)))
            }
            func shift(_ x: Int) -> Double {
                let v = phases.map { Double($0.rgba(x, height * scale / 2) >> 24) }
                let phase = atan2(v[3] - v[1], v[0] - v[2])
                let position = (Double(x) + 0.5) / Double(scale)
                return (phase * 64 / .pi - position).remainder(dividingBy: 128)
            }
            let center = phases.map { Double($0.rgba(width * scale / 2, height * scale / 2) >> 24) }
            let mean = center.reduce(0, +) / 4
            let contrast = hypot(center[0] - center[2], center[3] - center[1]) / 2
            if profile == .iOSClear {
                #expect(abs(mean - 153.5) < 5 && abs(contrast - 63.2) < 5)
            } else if profile == .iOSRegular {
                #expect(abs(mean - (appearance == .light ? 202 : 112)) < 10)
                #expect(abs(contrast - (appearance == .light ? 24 : 19)) < 5)
            } else {
                #expect(appearance == .dark ? mean < 130 : mean > 145)
            }
            for (depth, target) in zip([1, 4, 8, 12, 16, 20], expected) {
                let x = (64 + depth) * scale + (scale == 3 ? 1 : 0)
                let left = shift(x), right = -shift(width * scale - 1 - x)
                let sample = "\(profile) \(appearance), \(height)pt panel, inset ~\(depth)pt"
                #expect(abs(left - target) < 2, "\(sample) left")
                #expect(abs(right - target) < 2, "\(sample) right")
            }
        }
        try await probe(.macOSRegular, scale: 2, height: 140, expected: [30.9, 18.2, 9.3, 4.1, 1.2, 0.1])
        try await probe(.macOSClear, scale: 2, height: 140, expected: [39.4, 23.2, 13.2, 7.3, 3.5, 1.5])
        try await probe(.iOSRegular, scale: 3, height: 150, expected: [10.1, 6.6, 2.9, 1.1, 0.1, 0])
        try await probe(.iOSClear, scale: 3, height: 150, expected: [37.4, 22, 10.9, 4.3, 0.9, 0])
        try await probe(.macOSRegular, .dark, scale: 2, height: 140, expected: [32, 19.2, 9.6, 4.4, 0.9, 0])
        try await probe(.macOSClear, .dark, scale: 2, height: 140, expected: [39.4, 23.2, 13.3, 7.5, 3.5, 1.5])
        try await probe(.iOSRegular, .dark, scale: 3, height: 150, expected: [8.5, 6.3, 3.4, 1, 0, -0.3])
        try await probe(.iOSClear, .dark, scale: 3, height: 150, expected: [37.4, 22, 10.9, 4.3, 0.9, 0])
        try await probe(.macOSRegular, scale: 2, height: 48, expected: [12.2, 6.1, 2.3, 0.8, 0.3, -0.1])
        try await probe(.macOSClear, scale: 2, height: 48, expected: [19.6, 10.9, 4.9, 1.6, 0.1, -0.3])
        try await probe(.iOSRegular, scale: 3, height: 44, expected: [3.8, 1.4, 0.1, -0.1, -0.1, -0.1])
        try await probe(.iOSClear, scale: 3, height: 44, expected: [16.4, 8.6, 3.3, 0.7, 0, -0.1])
    }

    @Test func glassStepResponse() async throws {
        let renderer = try MetalBackgroundRenderer()
        let white = RenderPrimitive(frame: .init(x: 192, y: 0, width: 192, height: 140),
                                    kind: .roundedRect, fill: .white)
        var panel = RenderPrimitive(frame: .init(x: 64, y: 0, width: 256, height: 140), kind: .glassPanel)
        for (profile, target) in [(GlassProfile.macOSRegular, 27), (.macOSClear, 48)] {
            panel.glassProfile = profile
            let scene = RenderScene(viewport: .init(width: 384, height: 140), scale: 2, clearColor: .black,
                                    primitives: [white, panel])
            let image = Pixels(try await renderer.renderOffscreen(scene: scene))
            let row = (200...568).map { Double(image.rgba($0, 140) >> 24) }
            let span = row.last! - row.first!
            #expect(span > 100)
            let width = row.filter { (0.1...0.9).contains(($0 - row[0]) / span) }.count
            #expect(abs(width - 2 * target) <= 10)
        }
    }

    @Test func glassProfileBackdropLifetime() async throws {
        let renderer = try MetalBackgroundRenderer()
        var panel = RenderPrimitive(frame: .init(width: 192, height: 96), kind: .glassPanel, param0: 1)
        panel.glassProfile = .iOSClear
        var scene = RenderScene(viewport: .init(width: 192, height: 96), scale: 2, clearColor: .clear,
                                primitives: [panel])
        let empty = Pixels(try await renderer.renderOffscreen(scene: scene))
        #expect((empty.data as Data).allSatisfy { $0 == 0 })
        let stripe = RenderPrimitive(frame: .init(width: 96, height: 96), kind: .roundedRect, fill: .white)
        scene.primitives = [panel, stripe, panel]
        let clear = Pixels(try await renderer.renderOffscreen(scene: scene))
        panel.glassProfile = .iOSRegular
        scene.primitives[2] = panel
        let regular = Pixels(try await renderer.renderOffscreen(scene: scene))
        #expect((clear.rgba(205, 96) & 255) < 5)
        #expect((regular.rgba(205, 96) & 255) > 40)
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes > 0)
        await renderer.releaseResources(.allRecreatable)
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes == 0)
    }

    /// The levels that this glass reads are the picture that a blit and `generateMipmaps` give.
    @Test(arguments: [(192, 96), (193, 97), (75, 131), (1, 40)])
    func backdropPyramidMatchesABlit(_ width: Int, _ height: Int) async throws {
        let renderer = try MetalBackgroundRenderer()
        let size = (Float(width), Float(height))
        var primitives = [RenderPrimitive]()
        for i in 0..<24 {
            let color = ColorRGBA(r: Float(i % 3) / 2, g: Float(i % 5) / 4, b: Float(i % 7) / 6)
            let frame = Rect2D(x: Float(i * 37 % width), y: Float(i * 23 % height), width: 9, height: 7)
            primitives.append(.init(frame: frame, kind: .roundedRect, fill: color))
        }
        var scene = RenderScene(viewport: .init(width: size.0, height: size.1), scale: 1, clearColor: .black, primitives: primitives)
        let plain = Pixels(try await renderer.renderOffscreen(scene: scene))
        var panel = RenderPrimitive(frame: .init(width: size.0, height: size.1), kind: .glassPanel, param0: 1)
        panel.glassProfile = .iOSRegular
        scene.primitives.append(panel)
        _ = try await renderer.renderOffscreen(scene: scene)
        let (copy, last, differences) = try await pyramid(renderer.core)
        var wrong = 0, colors = Set<UInt32>()
        for y in 0..<height {
            for x in 0..<width {
                let i = 4 * (y * width + x)
                let color = UInt32(copy[i + 2]) << 24 | UInt32(copy[i + 1]) << 16 | UInt32(copy[i]) << 8 | UInt32(copy[i + 3])
                colors.insert(color)
                if color != UInt32(plain.rgba(x, y)) { wrong += 1 }
            }
        }
        #expect(wrong == 0 && colors.count > 3)
        #expect(last == min(6, Int.bitWidth - max(width, height).leadingZeroBitCount - 1))
        // Blurs of 5.9 and 16.05 points at 1x are between the levels 2 and 3, and 4 and 5.
        #expect((2...5).allSatisfy { differences[$0] ?? 9 <= 2 }, "\(differences)")
        // On the way to the first level that window glass reads, two steps are made at once.
        for first in 1...5 {
            var window = panel
            window.styleFlags |= RenderPrimitive.windowGlassBit
            window.param2 = 1.4 * Float(1 << first) / 1.2
            scene.primitives[scene.primitives.count - 1] = window
            await renderer.releaseResources(.allRecreatable)
            _ = try await renderer.renderOffscreen(scene: scene)
            let (_, _, differences) = try await pyramid(renderer.core)
            for level in [first, first + 1] where level <= last {
                #expect(differences[level] ?? 9 <= 2, "level \(level) of \(differences)")
            }
        }
    }

    /// A small panel reads its own parts of the levels. In a small picture the same panel reads whole levels.
    @Test(arguments: GlassProfile.allCases) func aSmallPanelReadsTheSameLevels(_ profile: GlassProfile) async throws {
        for (scale, appearance, corner, window, pointer) in [
            (1, .dark, 50, nil, nil), (2, .light, 50, nil, nil), (2, .dark, 0, nil, nil), (3, .dark, 50, nil, nil),
            (2, .dark, 40, 3, nil), (1, .dark, 40, 9, nil), (2, .dark, 40, 2, 160)
        ] as [(Float, GlassAppearance, Float, Float?, Float?)] {
            var primitives = mosaic(width: 390, height: 390)
            var panel = RenderPrimitive(frame: Rect2D(x: corner, y: corner, width: 100, height: 44), kind: .glassPanel, cornerRadius: 9, param0: 1)
            panel.glassProfile = profile
            panel.glassAppearance = appearance
            if let window {
                panel.styleFlags |= RenderPrimitive.windowGlassBit
                (panel.param2, panel.param3) = (window, 1.5)
            }
            primitives.append(panel)
            var pictures = [Pixels](), patches = [Bool]()
            for side: Float in [384, 192] {
                let renderer = try MetalBackgroundRenderer()
                let scene = RenderScene(viewport: .init(width: side, height: side), scale: scale, clearColor: .black, primitives: primitives)
                let image = try await renderer.renderOffscreen(scene: scene, glassPointer: pointer.map { Point2D(x: $0, y: 60) }, glassPressed: true)
                pictures.append(Pixels(image))
                patches.append(await hasPatch(renderer.core))
            }
            // At 1x this profile reads the picture itself, too.
            #expect(patches == [profile != .iOSClear || scale > 1 || window != nil, false])
            var worst = 0
            for y in 0..<Int(150 * scale) {
                for x in 0..<Int(150 * scale) {
                    let (a, b) = (pictures[0].rgba(x, y), pictures[1].rgba(x, y))
                    for shift in [0, 8, 16, 24] { worst = max(worst, abs(Int(a >> shift & 255) - Int(b >> shift & 255))) }
                }
            }
            #expect(worst <= 2, "\(appearance) at \(scale)x, window \(window ?? 0)")
        }
    }

    /// Boxes with gaps in many colors.
    private func mosaic(width: Int, height: Int) -> [RenderPrimitive] {
        stride(from: 0, to: height, by: 13).flatMap { y in
            stride(from: 0, to: width, by: 13).map { x in
                let i = y / 13 * 30 + x / 13
                return RenderPrimitive(frame: Rect2D(x: Float(x), y: Float(y), width: 12, height: 9), kind: .roundedRect,
                                       fill: ColorRGBA(r: Float(i % 3) / 2, g: Float(i % 5) / 4, b: Float(i % 7) / 6))
            }
        }
    }

    private func hasPatch(_ core: isolated RenderCore) -> Bool { core.frames.contains { $0.glassPatch != nil } }

    /// The parts of the levels are those of the picture that a blit and `generateMipmaps` give, also for odd sizes and at an edge.
    @Test(arguments: [(384, 384), (385, 387), (511, 257), (257, 639)]) func partsOfLevelsMatchABlit(_ width: Int, _ height: Int) async throws {
        for (x, y) in [(120, 90), (0, 0), (width - 30, height - 12)] {
            for radius: Float in [2.4, 5, 10, 21, 45] {
                let renderer = try MetalBackgroundRenderer()
                var panel = RenderPrimitive(frame: Rect2D(x: Float(x), y: Float(y), width: 30, height: 12), kind: .glassPanel, param0: 1, param2: radius)
                panel.glassProfile = .iOSRegular
                panel.styleFlags |= RenderPrimitive.windowGlassBit
                _ = try await renderer.renderOffscreen(scene: RenderScene(
                    viewport: .init(width: Float(width), height: Float(height)), scale: 1, clearColor: .black,
                    primitives: mosaic(width: width, height: height) + [panel]))
                let blur = try #require(GlassBlur(panel)), size = SIMD2(width, height)
                let part = try #require(blur.part(of: size, in: .identity, viewport: .init(width: Float(width), height: Float(height)),
                                                  pixelsPerPoint: 1...1, viewScale: 1))
                let patch = GlassPatch(part, of: size, levels: blur.levels(pixelsPerPoint: 1...1, last: 6), last: 6)
                let differences = try await self.differences(of: patch, renderer.core)
                #expect(differences.count >= 2 && differences.allSatisfy { $0 <= 2 }, "\(x) \(y) blur \(radius): \(differences)")
            }
        }
    }

    /// The largest difference of a colour byte for each part, and for the part of level 2 when there is one.
    private func differences(of patch: GlassPatch, _ core: isolated RenderCore) throws -> [Int] {
        let frame = try #require(core.frames.first { $0.glassPatch != nil })
        let picture = try #require(frame.intermediate), device = picture.device
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: picture.pixelFormat, width: picture.width, height: picture.height, mipmapped: true)
        let expected = try #require(device.makeTexture(descriptor: desc))
        let command = try #require(device.makeCommandQueue()?.makeCommandBuffer()), blit = try #require(command.makeBlitCommandEncoder())
        blit.copy(from: picture, sourceSlice: 0, sourceLevel: 0, to: expected, destinationSlice: 0, destinationLevel: 0, sliceCount: 1, levelCount: 1)
        blit.generateMipmaps(for: expected)
        func read(_ texture: MTLTexture, _ level: Int, at origin: SIMD2<Int>, _ size: SIMD2<Int>) throws -> MTLBuffer {
            let buffer = try #require(device.makeBuffer(length: size.x * size.y * 4, options: .storageModeShared))
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: level, sourceOrigin: MTLOrigin(x: origin.x, y: origin.y, z: 0),
                      sourceSize: MTLSize(width: size.x, height: size.y, depth: 1), to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: size.x * 4, destinationBytesPerImage: buffer.length)
            return buffer
        }
        var pairs = [(MTLBuffer, MTLBuffer)]()
        for (texture, parts) in [(frame.glassPatch, patch.parts), (frame.glassQuarter, patch.quarter.map { [$0] } ?? [])] {
            for part in parts {
                pairs.append((try read(try #require(texture), 0, at: part.place, part.size), try read(expected, part.level, at: part.origin, part.size)))
            }
        }
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        #expect(command.status == .completed)
        return pairs.map { drawn, expected in
            zip(UnsafeRawBufferPointer(start: drawn.contents(), count: drawn.length), UnsafeRawBufferPointer(start: expected.contents(), count: expected.length))
                .reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
        }
    }

    /// The bytes of the picture behind the last glass, and the largest difference of a colour byte for each smaller level.
    private func pyramid(_ core: isolated RenderCore) throws -> (picture: [UInt8], last: Int, differences: [Int: Int]) {
        let frame = try #require(core.frames.first { $0.glassLevels != nil })
        let texture = try #require(frame.intermediate), levels = try #require(frame.glassLevels)
        let last = GlassLevels.last(for: texture)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat, width: texture.width,
                                                            height: texture.height, mipmapped: true)
        desc.mipmapLevelCount = last + 1
        let expected = try #require(texture.device.makeTexture(descriptor: desc))
        let command = try #require(texture.device.makeCommandQueue()?.makeCommandBuffer())
        let blit = try #require(command.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, to: expected, destinationSlice: 0, destinationLevel: 0,
                  sliceCount: 1, levelCount: 1)
        blit.generateMipmaps(for: expected)
        func read(_ source: MTLTexture, _ level: Int) throws -> MTLBuffer {
            let size = MTLSize(width: max(1, texture.width >> level), height: max(1, texture.height >> level), depth: 1)
            let bytes = size.width * 4
            let buffer = try #require(texture.device.makeBuffer(length: bytes * size.height, options: .storageModeShared))
            blit.copy(from: source, sourceSlice: 0, sourceLevel: source === levels.texture ? level - levels.first : level, sourceOrigin: .init(), sourceSize: size,
                      to: buffer, destinationOffset: 0, destinationBytesPerRow: bytes, destinationBytesPerImage: bytes * size.height)
            return buffer
        }
        let picture = try read(texture, 0)
        let pairs = try (levels.first...last).map { (level: $0, drawn: try read(levels.texture, $0), expected: try read(expected, $0)) }
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        #expect(command.status == .completed)
        return ([UInt8](UnsafeRawBufferPointer(start: picture.contents(), count: picture.length)), last,
                Dictionary(uniqueKeysWithValues: pairs.map { level, drawn, expected in
                    (level, zip(UnsafeRawBufferPointer(start: drawn.contents(), count: drawn.length),
                                UnsafeRawBufferPointer(start: expected.contents(), count: expected.length))
                        .reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) })
                }))
    }

    @Test func glassBridgeRespondsToSpacingAndGroup() async throws {
        let renderer = try MetalBackgroundRenderer()
        func render(_ gap: Float, group: UInt32 = 1) async throws -> Pixels {
            var left = RenderPrimitive(frame: .init(x: 8, y: 8, width: 60, height: 60),
                                       kind: .glassPanel, fill: .white, cornerRadius: 30, param1: 1, param2: 5)
            left.glassGroup = 1
            var right = left
            right.frame.x = left.frame.maxX + gap
            right.glassGroup = group
            let scene = RenderScene(viewport: .init(width: 180, height: 76), scale: 1, clearColor: .clear,
                                    primitives: [left, right])
            return Pixels(try await renderer.renderOffscreen(scene: scene))
        }
        let near = try await render(8)
        let narrow = try await render(16)
        let apart = try await render(40)
        let independent = try await render(8, group: 2)
        #expect(near.rgba(72, 38) == 0xffffffff)
        #expect(near.ink(72..<73, 0..<76) > narrow.ink(76..<77, 0..<76))
        #expect(narrow.ink(76..<77, 0..<76) > 0)
        #expect(apart.rgba(88, 38) == 0)
        #expect(independent.rgba(72, 38) == 0)
    }

    /// A particle batch, an image and a sparkline are no shapes. Glass that is merged after them keeps its contours.
    @Test func mergedGlassKeepsItsContoursAfterAMorph() async throws {
        func render(before: Int, between: Int) async throws -> Pixels {
            var left = RenderPrimitive(frame: .init(x: 8, y: 8, width: 60, height: 60),
                                       kind: .glassPanel, fill: .white, cornerRadius: 30, param1: 1, param2: 5)
            left.glassGroup = 1
            var right = left
            right.frame.x = left.frame.maxX + 8
            // The second pair has its own contours.
            var others = [left, right]
            for i in others.indices {
                others[i].frame.y = 84
                others[i].glassGroup = 2
            }
            var morph = RenderPrimitive(frame: .init(x: 150, y: 150, width: 20, height: 20), kind: .circle)
            morph.styleFlags |= RenderPrimitive.morphBit
            let batches = [RenderPrimitive](repeating: morph, count: before), later = [RenderPrimitive](repeating: morph, count: between)
            var scene = RenderScene(viewport: .init(width: 180, height: 180), scale: 1, clearColor: .clear,
                                    primitives: batches + [left, right] + later + others)
            scene.particleMorphs = [ParticleMorph(from: ParticleCloud(points: [[0, 0]]), to: ParticleCloud(points: [[0, 0]]), startTime: 0)]
            return Pixels(try await MetalBackgroundRenderer().renderOffscreen(scene: scene))
        }
        let plain = try await render(before: 0, between: 0)
        // The bridge between the two circles of each pair.
        #expect(plain.rgba(72, 38) == 0xffffffff && plain.rgba(72, 114) == 0xffffffff)
        for (before, between) in [(1, 0), (0, 1), (2, 3)] {
            #expect(try await render(before: before, between: between).differences(from: plain, 0..<148, 0..<148) == 0)
        }
    }

    /// The view shows an item in a space that the scene does not declare, as if it had no space.
    @Test(arguments: [false, true]) func anUnknownSpaceIsTheView(_ hasGroup: Bool) async throws {
        let stream = GPURingStream(capacity: 8), number = GPUNumericStream(initial: "42%", maxSlots: 4)
        for value: Float in [0, 1, 0.3, 0.8] { stream.push(value) }
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())), key: TextureKey = "unknown.space"
        let bitmap = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        #expect(try context.textures.register(try #require(bitmap.makeImage()), for: key))
        let places = (0..<7).map { Rect2D(x: 8 + 56 * Float($0), y: 8, width: 48, height: 40) }
        func inner(_ index: Int) -> Rect2D { Rect2D(x: places[index].x + 8, y: 16, width: 32, height: 24) }
        func render(_ group: UInt32, only: Int? = nil, others: UInt32 = 0) async throws -> Pixels {
            func space(_ index: Int) -> UInt32 { only == nil || only == index ? group : others }
            var morph = RenderPrimitive(frame: places[3], kind: .circle, scrollGroup: space(3))
            morph.styleFlags |= RenderPrimitive.morphBit
            var glass = RenderPrimitive(frame: inner(2), kind: .glassPanel, param0: 1, scrollGroup: space(2))
            glass.glassProfile = .macOSRegular
            var scene = RenderScene(viewport: .init(width: 400, height: 56), scale: 2, clearColor: .black, primitives: [
                .init(frame: places[0], kind: .roundedRect, fill: .cyan, cornerRadius: 9, scrollGroup: space(0)),
                .init(frame: places[1], kind: .image, fill: .white, streamID: key.id, scrollGroup: space(1)),
                .init(frame: places[2], kind: .roundedRect, fill: .cyan), glass, morph,
                .init(frame: places[4], kind: .sparklineSlot, fill: .white, param0: 2, streamID: stream.id, scrollGroup: space(4))
            ], textRuns: [.init(text: "Word", frame: places[5], scrollGroup: space(5))])
            scene.numericTextSlots = [NumericTextSlot(streamID: number.id, frame: places[6], scrollGroup: space(6), maxSlots: 4)]
            let cloud = ParticleCloud(points: [[0, 0], [0.5, 0.5]])
            var effect = ParticleMorph(from: cloud, to: cloud, startTime: 0)
            effect.radius = 6
            scene.particleMorphs = [effect]
            scene.accessibilityNodes = [AccessibilityNode(id: 1, frame: Rect2D(x: 3, y: 3, width: 394, height: 50), scrollGroup: space(7), focusID: "box")]
            if hasGroup {
                scene.transformRegions = [TransformRegionInfo(id: "group", groupId: 1, frame: Rect2D(width: 400, height: 56),
                                                              declared: GroupTransform(scale: 0.5))]
            }
            return Pixels(try await MetalBackgroundRenderer(context: context).renderOffscreen(scene: scene, streams: [stream], numericStreams: [number],
                                                                                              focusedID: "box"))
        }
        let view = try await render(0)
        for place in places { #expect(view.lit(2 * Int(place.x)..<2 * Int(place.maxX), 16..<96) > 20, "\(place)") }
        for group: UInt32 in hasGroup ? [2, 3, 900, 0xFFFF, .max] : [1, 3, 900, 0xFFFF, .max] {
            #expect(try await render(group).differences(from: view, 0..<800, 0..<112) == 0, "space \(group)")
        }
        // Item 7 is the box around the focus.
        #expect(view.lit(20..<780, 4..<12) > 700)
        for index in 0...places.count {
            #expect(try await render(3, only: index).differences(from: view, 0..<800, 0..<112) == 0, "item \(index)")
        }
        guard hasGroup else { return }
        #expect(try await render(1).differences(from: view, 0..<800, 0..<112) > 1000)
        // The items of a known space stay there.
        for index in [0, 5, 6] {
            let mixed = try await render(0, only: index, others: 1)
            #expect(try await render(3, only: index, others: 1).differences(from: mixed, 0..<800, 0..<112) == 0, "item \(index)")
        }
    }

    /// The same is true for a particle field and for the focused item that it leaves in place.
    @Test func aParticleFieldInAnUnknownSpaceIsOnTheView() async throws {
        let renderer = try MetalBackgroundRenderer()
        func render(field: UInt32?, focus: UInt32? = nil) async throws -> Pixels {
            var scene = RenderScene(viewport: .init(width: 200, height: 120), scale: 2, clearColor: .black, primitives: [
                RenderPrimitive(frame: .init(x: 4, y: 0, width: 40, height: 120), kind: .roundedRect, fill: ColorRGBA(hex: 0xff0000))
            ])
            if let field {
                scene.particleAttraction = ParticleAttraction(center: .init(x: 100, y: 60), protectedRadius: 10, strength: 1, pulseStart: 255.5)
                scene.particleAttraction?.scrollGroup = field
            }
            if let focus {
                scene.accessibilityNodes = [AccessibilityNode(id: 1, frame: Rect2D(x: 8, y: 44, width: 28, height: 32), scrollGroup: focus, focusID: "box")]
            }
            return Pixels(try await renderer.renderOffscreen(scene: scene, focusedID: focus == nil ? nil : "box", animationClock: 267.5))
        }
        let still = try await render(field: nil), view = try await render(field: 0), kept = try await render(field: 0, focus: 0)
        #expect(view.differences(from: still, 0..<400, 0..<240) > 1000)
        #expect(kept.differences(from: view, 24..<64, 96..<144) > 500)
        for group: UInt32 in [1, 900, .max] {
            #expect(try await render(field: group).differences(from: view, 0..<400, 0..<240) == 0)
            #expect(try await render(field: 0, focus: group).differences(from: kept, 0..<400, 0..<240) == 0)
        }
    }

    @Test func glassPointerFollowsPressAtRetinaScale() async throws {
        let renderer = try MetalBackgroundRenderer()
        let panel = RenderPrimitive(frame: .init(x: 20, y: 10, width: 220, height: 100),
                                    kind: .glassPanel, param0: 1, param2: 6)
        let scene = RenderScene(viewport: .init(width: 260, height: 120), scale: 2, clearColor: .black,
                                primitives: [panel])
        func draw(_ x: Float?, pressed: Bool = false) async throws -> Pixels {
            let pointer = x.map { Point2D(x: $0, y: 60) }
            return Pixels(try await renderer.renderOffscreen(scene: scene, glassPointer: pointer, glassPressed: pressed))
        }
        let idle = try await draw(nil)
        let hover = try await draw(60)
        let press = try await draw(60, pressed: true)
        let drag = try await draw(200, pressed: true)
        #expect(idle.rgba(120, 120) < hover.rgba(120, 120))
        #expect(hover.rgba(120, 120) < press.rgba(120, 120))
        #expect(drag.rgba(400, 120) > drag.rgba(120, 120))
        #expect(press.rgba(10, 120) == idle.rgba(10, 120))
    }

    @Test func overlappingGlassUsesLatestBackdrop() async throws {
        let renderer = try MetalBackgroundRenderer()
        let panel = RenderPrimitive(frame: .init(width: 64, height: 64), kind: .glassPanel, param2: 6)
        let scene = RenderScene(viewport: .init(width: 64, height: 64), scale: 2, clearColor: .clear,
            primitives: [
                panel,
                .init(frame: .init(width: 32, height: 64), kind: .roundedRect, fill: .white),
                panel
            ])
        let image = Pixels(try await renderer.renderOffscreen(scene: scene))
        let edge = image.rgba(64, 64)
        #expect((1...254).contains(edge & 255))
        #expect(edge >> 24 == edge & 255)
        #expect(image.rgba(90, 64) == 0)
    }

    @Test func glassSamplesOnlyEarlierContent() async throws {
        let renderer = try MetalBackgroundRenderer()
        func render(_ blur: Float, _ displacement: Float) async throws -> Pixels {
            let scene = RenderScene(viewport: .init(width: 80, height: 60), scale: 1, clearColor: .black,
                primitives: [
                    .init(frame: .init(x: 24, y: 0, width: 16, height: 60), kind: .roundedRect, fill: .white),
                    .init(frame: .init(x: 20, y: 10, width: 50, height: 40), kind: .glassPanel,
                          cornerRadius: 8, param2: blur, param3: displacement),
                    .init(frame: .init(x: 53, y: 20, width: 2, height: 20), kind: .roundedRect, fill: .white)
                ])
            return Pixels(try await renderer.renderOffscreen(scene: scene))
        }
        let flat = try await render(0, 0)
        let blur = try await render(8, 0)
        let lens = try await render(0, 6)
        #expect(flat.rgba(40, 30) == 0x000000ff)
        #expect((1...254).contains(blur.rgba(40, 30) >> 24))
        #expect(blur.rgba(40, 5) == 0x000000ff)
        #expect(blur.rgba(53, 30) == 0xffffffff)
        #expect(blur.rgba(52, 30) == 0x000000ff)
        #expect(flat.rgba(21, 30) == 0x000000ff)
        #expect(lens.rgba(21, 30) == 0xffffffff)
        #expect(lens.rgba(40, 30) == flat.rgba(40, 30))
    }

    @Test func composite() async throws {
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
        let image = try await renderer.renderOffscreen(scene: scene)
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
        #expect(await renderer.metrics.drawCallCount == 3)
        #expect(await renderer.metrics.glyphCount == 11)
        #expect(pixels.rgba(310,112) == 0xff0000ff)
        stream.push(0)
        let updated = Pixels(try await renderer.renderOffscreen(scene: scene))
        #expect(updated.rgba(310,112) == 0)
        #expect(updated.rgba(265,112) == 0xff0000ff)
        #expect(await renderer.metrics.frameCounter == 2)
    }

    @Test func paintOrderAndContinuousBar() async throws {
        let renderer = try MetalBackgroundRenderer()
        let box = Rect2D(width: 60, height: 20)
        let scene = RenderScene(viewport: box.size, scale: 1, clearColor: .black, primitives: [
            .init(frame: box, kind: .circle, fill: .white, zIndex: 1),
            .init(frame: box, kind: .roundedRect, fill: .yellow),
            .init(frame: box, kind: .heatBar, fill: .cyan, borderColor: .green, param0: 0.5,
                  clipRect: .init(width: 25, height: 20), zIndex: 1)
        ])
        let pixels = Pixels(try await renderer.renderOffscreen(scene: scene))
        #expect(pixels.rgba(23,10) == 0x35f6ffff)
        #expect(pixels.rgba(28,10) == 0xffffffff)
        #expect(pixels.rgba(52,10) == 0xfcee09ff)
        #expect(await renderer.metrics.drawCallCount == 1)
    }

    @Test func tenThousand() async throws {
        let renderer = try MetalBackgroundRenderer()
        let items = (0..<10_000).map { i in
            RenderPrimitive(frame: Rect2D(x: Float(i % 100) * 10, y: Float(i / 100) * 10,
                                          width: 9, height: 9),
                            kind: i.isMultiple(of: 2) ? .roundedRect : .chamferRect,
                            fill: .cyan, borderColor: .surface, borderWidth: 1, cornerRadius: 2)
        }
        let scene = RenderScene(viewport: Size2D(width: 1000, height: 1000), scale: 1, primitives: items)
        let stats = try await renderer.benchmarkOffscreen(scene: scene, iterations: 30)
        print(String(format: "Metal 10000 x %d draws=%d CPU avg/p95 %.4f/%.4f ms GPU avg/p95 %.4f/%.4f ms wall %.4f ms/frame",
                     stats.iterations, stats.drawCallCount, stats.averageCPUEncodeMS, stats.p95CPUEncodeMS,
                     stats.averageGPUMS, stats.p95GPUMS, stats.averageFrameMS))
        #expect(await renderer.metrics.primitiveCount == 10_000)
        #expect(stats.drawCallCount == 1)
        #expect(stats.averageGPUMS > 0)
        #expect(stats.averageFrameMS < 16)
        #expect(stats.p95CPUEncodeMS + stats.p95GPUMS < 16)
    }

    @Test func atlasRepackingPreservesEarlierGlyphs() async throws {
        let renderer = try MetalBackgroundRenderer()
        let text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let runs = text.enumerated().map { index, letter in
            TextRun(text: String(letter), frame: .init(x: Float(index % 6) * 220,
                y: Float(index / 6) * 240, width: 220, height: 240),
                font: .init(size: 184, weight: .bold), alignment: .center)
        }
        let scene = RenderScene(viewport: .init(width: 1320, height: 1200), scale: 2,
                                clearColor: .clear, textRuns: runs)
        let pixels = Pixels(try await renderer.renderOffscreen(scene: scene))
        #expect(pixels.ink(0..<440, 0..<480) > 5000)
        #expect(pixels.ink(440..<880, 1920..<2400) > 5000)
        #expect(await renderer.metrics.glyphCount == 26)
        #expect(await renderer.metrics.drawCallCount == 1)
    }

    @Test func growingBuffers() async throws {
        let renderer = try MetalBackgroundRenderer()
        let tile = Rect2D(width: 3, height: 3)
        let item = RenderPrimitive(frame: tile, kind: .roundedRect, fill: .green)
        var scene = RenderScene(viewport: Size2D(width: 1600, height: 1000), scale: 1, primitives: [item])
        _ = try await renderer.renderOffscreen(scene: scene)
        scene.primitives = (0..<100_000).map { i in
            var next = item
            next.frame.x = Float(i % 400) * 4
            next.frame.y = Float(i / 400) * 4
            return next
        }
        let pixels = Pixels(try await renderer.renderOffscreen(scene: scene))
        #expect(pixels.rgba(1,1) == 0x39ffaaff)
        #expect(pixels.rgba(1597,997) == 0x39ffaaff)
        #expect(await renderer.metrics.drawCallCount == 1)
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
        #expect(await renderer.metrics.frameCounter == 0)
        #expect(await renderer.render(to: layer))
        for _ in 0..<200 where await renderer.metrics.frameCounter == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await renderer.metrics.frameCounter == 1)
        #expect(await renderer.metrics.drawCallCount == 1)
    }

    @Test @MainActor func concurrentSubmissions() async throws {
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
                        await renderer.submit(scene: update)
                        await renderer.setCRTEnvelope(.init(scaleY: Float(i) / 500))
                        stream.push(Float(i % 10) / 10)
                        _ = await renderer.metrics
                    }
                }
            }
            for _ in 0..<3 {
                group.addTask {
                    let stats = try await renderer.benchmarkOffscreen(scene: scene, iterations: 20)
                    #expect(stats.drawCallCount == 1)
                }
            }
            try await group.waitForAll()
        }
        #expect(await renderer.metrics.frameCounter == 69)
        #expect(stream.generation == 4001)
    }

    @Test func glyphAtlasCachesBatchesShapedRunsAndFonts() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let specA = FontSpec(family: "Menlo-Bold", size: 12, tracking: 0.5)
        let specB = FontSpec(family: "Menlo-Bold", size: 12, tracking: 1.5)
        let caches = TextCaches()
        let fontA = caches.resolveFont(specA).font
        let fontB = caches.resolveFont(specB).font
        #expect(fontA === fontB)

        let atlas = GlyphAtlas()
        let runs: [TextRun] = [
            .init(text: "CPU", frame: Rect2D(x: 0, y: 0, width: 40, height: 14), font: specA, alignment: .center),
            .init(text: "42%", frame: Rect2D(x: 0, y: 14, width: 40, height: 16), font: specB, alignment: .center)
        ]
        let first = try atlas.prepare(runs, scale: 2, device: device)
        #expect(first.changed && !first.quads.isEmpty)
        #expect(atlas.shapeMissCount == 2)

        // Identical runs hit the batch fast path with zero re-shaping.
        let second = try atlas.prepare(runs, scale: 2, device: device)
        #expect(!second.changed && second.quads.count == first.quads.count)
        #expect(atlas.shapeMissCount == 2)

        // Updating one label re-shapes only that label while reusing the unchanged run.
        var updated = runs
        updated[1].text = "43%"
        let third = try atlas.prepare(updated, scale: 2, device: device)
        #expect(third.changed)
        #expect(atlas.shapeMissCount == 3)

        // Scale change invalidates the batch and raster atlas while preserving shaped-line cache.
        let rescaled = try atlas.prepare(updated, scale: 1, device: device)
        #expect(rescaled.changed && rescaled.quads.count == third.quads.count)
        #expect(atlas.shapeMissCount == 3)

        // Rendered pixels stay identical when only non-text primitives change.
        let renderer = try MetalBackgroundRenderer()
        let baseScene = RenderScene(viewport: Size2D(width: 80, height: 40), scale: 2, clearColor: .clear,
                                    primitives: [.init(frame: Rect2D(x: 60, y: 4, width: 10, height: 10),
                                                       kind: .roundedRect, fill: .cyan)],
                                    textRuns: runs)
        let movedScene = RenderScene(viewport: Size2D(width: 80, height: 40), scale: 2, clearColor: .clear,
                                     primitives: [.init(frame: Rect2D(x: 60, y: 20, width: 10, height: 10),
                                                        kind: .roundedRect, fill: .cyan)],
                                     textRuns: runs)
        let img1 = Pixels(try await renderer.renderOffscreen(scene: baseScene))
        let img2 = Pixels(try await renderer.renderOffscreen(scene: movedScene))
        #expect(img1.ink(0..<80, 0..<60) > 0)
        #expect(img1.ink(0..<80, 0..<60) == img2.ink(0..<80, 0..<60))
    }

    @Test func gpuMotionLayoutAlignmentParityAndContinuity() async throws {
        #expect(MemoryLayout<Instance>.stride == 128)
        #expect(MemoryLayout<GlyphQuad>.stride == 80)
        #expect(MemoryLayout<MetalBackgroundRenderer.Uniforms>.stride == 64)

        // Seamless wrap across 256s boundary and phase continuity across rebase/freeze.
        let r0 = GPURotor().rebased(rate: 0.85, at: 10.25)
        let angleBefore = r0.cycles(at: 12.5)
        let r1 = r0.rebased(rate: 1.92, at: 12.5)
        let angleAfter = r1.cycles(at: 12.5)
        #expect(abs(angleBefore - angleAfter) < 1e-5)

        let frozen = r1.frozen(at: 13.75)
        #expect(!frozen.isSpinning)
        #expect(abs(frozen.cycles(at: 13.75) - r1.cycles(at: 13.75)) < 1e-5)
        #expect(abs(frozen.cycles(at: 99.0) - frozen.cycles(at: 13.75)) < 1e-6)

        let wrapPre = r1.cycles(at: 255.999)
        let wrapPost = r1.cycles(at: 256.001)
        let expectedStep = Double(r1.rate) * 0.002
        var actualStep = wrapPost - wrapPre
        if actualStep < 0 { actualStep += 1 }
        #expect(abs(actualStep - expectedStep) < 1e-4)

        // Pixel parity: GPU-rotated segment matches CPU-rotated segment.
        let renderer = try MetalBackgroundRenderer()
        let viewport = Size2D(width: 80, height: 80)
        let pivot = Point2D(x: 40, y: 40)
        let a = Point2D(x: 48, y: 40)
        let b = Point2D(x: 68, y: 46)
        let rate: Float = 0.5 // 0.5 cycles/s
        let clock: Double = 0.375 // angle = 0.1875 cycles = 67.5 deg
        let rad = Float(clock * Double(rate) * 2 * .pi)
        func cpuSpin(_ p: Point2D) -> Point2D {
            let dx = p.x - pivot.x, dy = p.y - pivot.y
            return Point2D(x: pivot.x + dx * cos(rad) - dy * sin(rad),
                           y: pivot.y + dx * sin(rad) + dy * cos(rad))
        }
        let ca = cpuSpin(a), cb = cpuSpin(b)
        let cpuScene = RenderScene(viewport: viewport, scale: 2, clearColor: .clear, primitives: [
            RenderPrimitive(frame: Rect2D(x: 0, y: 0, width: 80, height: 80), kind: .lineSegment,
                            fill: .cyan, borderColor: .cyan, borderWidth: 2,
                            param0: ca.x, param1: ca.y, param2: cb.x, param3: cb.y)
        ])
        let gpuScene = RenderScene(viewport: viewport, scale: 2, clearColor: .clear, primitives: [
            RenderPrimitive(frame: Rect2D(x: 0, y: 0, width: 80, height: 80), kind: .lineSegment,
                            fill: .cyan, borderColor: .cyan, borderWidth: 2,
                            param0: a.x, param1: a.y, param2: b.x, param3: b.y,
                            motion: PrimitiveMotion(pivot: pivot, rate: rate, phase: 0))
        ])
        let cpuImg = Pixels(try await renderer.renderOffscreen(scene: cpuScene))
        let gpuImg = Pixels(try await renderer.renderOffscreen(scene: gpuScene, animationClock: clock))
        var maxDiff = 0
        var litPixels = 0
        for y in 0..<160 {
            for x in 0..<160 {
                let p1 = cpuImg.rgba(x, y), p2 = gpuImg.rgba(x, y)
                if (p1 & 255) > 64 { litPixels += 1 }
                for shift in [0, 8, 16, 24] {
                    let c1 = Int((p1 >> shift) & 255)
                    let c2 = Int((p2 >> shift) & 255)
                    maxDiff = max(maxDiff, abs(c1 - c2))
                }
            }
        }
        #expect(litPixels > 30)
        #expect(maxDiff <= 3)

        // Scene-serial reuse observability & FrameRatePolicy checks on a clean renderer.
        let obsRenderer = try MetalBackgroundRenderer()
        obsRenderer.submit(scene: gpuScene)
        #expect(obsRenderer.isAnimating)
        for i in 0..<15 {
            let m = try await obsRenderer.measureSubmittedFrame(animationClock: Double(i) / 60.0)
            #expect(m.animatedPrimitiveCount == 1)
        }
        let metrics = await obsRenderer.metrics
        #expect(metrics.gpuOnlyFrames == 14)
        #expect(metrics.layoutDrivenFrames == 1)
        #expect(metrics.slotRebuilds <= 3)
        #expect((metrics.gpuOnlyRatio ?? 0) >= 0.90)
        #expect(SwiftalProcessProbe.sample() != nil)

        #expect(FrameRatePolicy.automatic.effectiveFPS(lowPowerMode: false) == 60)
        #expect(FrameRatePolicy.automatic.effectiveFPS(lowPowerMode: true) == 15)
        #expect(FrameRatePolicy.capped(30).effectiveFPS(lowPowerMode: true) == 30)
        #expect(FrameRatePolicy.adaptive(maximum: 60, lowPower: 20).effectiveFPS(lowPowerMode: true) == 20)
        #expect(FrameRatePolicy.onDemand.effectiveFPS(lowPowerMode: false) == 0)
    }
}

/// `RunLoop.run` is unavailable in asynchronous functions.
@MainActor func runMainLoop(for seconds: Double) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
}

/// Call this before a test opens a window. After the first `nextEvent`, AppKit stops the innermost main run loop for each
/// event, also for one that comes after the window is closed. That ended the main run loop of the runner, and the process
/// exited with status 0 in the middle of the run. The loop that starts here takes the stop in its place.
@MainActor func startApplication() async {
    _ = NSApplication.shared
    await innerMainLoop.value
}

@MainActor private let innerMainLoop = Task {
    await withCheckedContinuation { started in
        let timer = Timer(timeInterval: 0, repeats: false) { _ in
            started.resume()
            while true { CFRunLoopRunInMode(.defaultMode, 1e9, false) }
        }
        RunLoop.main.add(timer, forMode: .default)
    }
}

/// Runs the main run loop until `isDone`, for at most two seconds. The main actor never suspends here.
@MainActor func runMainLoop(until isDone: () -> Bool) -> Bool {
    for _ in 0..<200 where !isDone() {
        // The SwiftPM test runner has no NSApplication event loop to process occlusion changes.
        _ = NSApp.nextEvent(matching: [], until: .distantPast, inMode: .default, dequeue: false)
        runMainLoop(for: 0.01)
    }
    return isDone()
}

/// Waits until the view of `core` has the wanted resources. The answer comes through a stream, which any thread can read.
@MainActor func runMainLoop(until core: RenderCore, _ isReady: @escaping @Sendable (MetalResourceSnapshot) -> Bool) -> Bool {
    let answer = GPURingStream(capacity: 1)
    let watch = Task.detached(executorPreference: core.taskExecutor) {
        while !Task.isCancelled {
            if let now = await core.resources(), isReady(now) { return answer.push(1) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    defer { watch.cancel() }
    return runMainLoop { answer.generation > 0 }
}

extension RenderCore {
    /// Replaces the page while commands that read the old one are in flight.
    fileprivate func repack(_ runs: [TextRun], scale: Float) throws {
        _ = try atlas.prepare(runs, scale: scale, device: context.device)
    }

    fileprivate func textCounts() -> (shaped: UInt64, drawn: UInt64) { (atlas.shapeMissCount, atlas.glyphRasterMissCount) }

    fileprivate struct Texts: Equatable {
        let page: ObjectIdentifier?
        let lines: Int
    }
    fileprivate func texts() -> Texts { Texts(page: atlas.page?.lease.texture, lines: atlas.keptLines) }
}

extension SwiftalMetalTests {
    private var motionScene: RenderScene {
        let box = Rect2D(width: 100, height: 60)
        return RenderScene(viewport: box.size, scale: 2, primitives: [
            .init(frame: .init(x: 40, y: 24, width: 20, height: 12), kind: .roundedRect,
                  fill: .green, motion: .init(pivot: .init(x: 50, y: 30), rate: 1))
        ], textRuns: [.init(text: "CPU", frame: box)])
    }

    @Test func sharedPrecompiledContext() async throws {
        let context = try SwiftalMetalContext.shared()
        let a = try MetalBackgroundRenderer()
        let b = try MetalBackgroundRenderer(device: nil)
        let c = try MetalBackgroundRenderer(context: context)
        #expect(a.context === context && b.context === context && c.context === context)
        #expect(a.device === b.device)
        #expect(a.context.commands === b.context.commands)
        #expect(a.context.shaders.library === c.context.shaders.library)
        #expect(a.context.shaders.crt === b.context.shaders.crt)
        #expect(a.context.shaders.shapes === c.context.shaders.shapes)
        let snapshot = await context.resourceSnapshot()
        #expect(snapshot.usedPrecompiledLibrary && snapshot.pipelineCount == 5)
        #expect(snapshot.activeRendererCount >= 3)
    }

    @Test func viewsShareAStreamAndReuseItsUploads() async throws {
        let stream = GPURingStream(capacity: 3)
        let a = try MetalBackgroundRenderer()
        let b = try MetalBackgroundRenderer()
        a.registerStream(stream)
        b.registerStream(stream)
        stream.push(contentsOf: [0, 1, 0])
        var scene = motionScene
        scene.primitives.append(.init(frame: .init(width: 100, height: 60), kind: .sparklineSlot,
                                      fill: .white, param0: 2, streamID: stream.id))
        for renderer in [a, b] {
            renderer.submit(scene: scene)
            _ = try await renderer.measureSubmittedFrame()
            #expect(await renderer.frameTimingSnapshot().streamUploadBytes > 0)
        }
        b.unregisterStream(stream)
        for i in 1...10 {
            let stats = try await a.measureSubmittedFrame(animationClock: Double(i) / 60)
            let timing = await a.frameTimingSnapshot()
            #expect(timing.streamUploadBytes == 0)
            #expect(abs(stats.cpuEncodeMS * 1000 - timing.encodeUS - timing.commitUS) < 0.001)
        }
        stream.push(0.5)
        _ = try await a.measureSubmittedFrame()
        #expect(await a.frameTimingSnapshot().streamUploadBytes == 12)
        stream.replace(with: [])
        #expect(try await a.measureSubmittedFrame().drawCallCount == 2)
    }

    @Test func eachViewOwnsItsGlyphPages() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let first = try MetalBackgroundRenderer(context: context), second = try MetalBackgroundRenderer(context: context)
        await texts(of: first, reach: second)
        for renderer in [first, second] {
            renderer.submit(scene: motionScene)
            _ = try await renderer.measureSubmittedFrame()
            #expect(await renderer.metrics.shapedLineMisses == 1)
        }
        #expect(await context.resourceSnapshot().atlasPageCount == 2)
        #expect(await first.resourceSnapshot().atlasPageCount == 1)
        #expect(await first.resourceSnapshot().atlasBytes == 256 * 256)
        await second.releaseResources(.allRecreatable)
        #expect(await second.resourceSnapshot().atlasPageCount == 0)
        #expect(await context.resourceSnapshot().atlasPageCount == 1)
        #expect(await first.resourceSnapshot().atlasPageCount == 1)
    }

    /// A new view gets the texts of the open ones. After this it has them: the thread of the open view starts the task,
    /// answers and sends the answer, and each thread runs its jobs in order.
    private func texts(of open: MetalBackgroundRenderer, reach new: MetalBackgroundRenderer) async {
        for renderer in [open, open, open, new] { _ = await renderer.core.input }
    }

    @Test func aNewViewStartsWithTheTextsOfAnOpenOne() async throws {
        func scene(_ texts: [String], scale: Float = 2) -> RenderScene {
            let runs = texts.enumerated().map { i, text in
                TextRun(text: text, frame: Rect2D(x: 4, y: Float(4 + 24 * i), width: 192, height: 20), font: FontSpec(size: 14), color: .white)
            }
            return RenderScene(viewport: Size2D(width: 200, height: 100), scale: scale, clearColor: .black, textRuns: runs)
        }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let old = scene(["anchor 0123", "beacon 4567"]), changed = scene(["anchor 0123", "QUARTZ 89 xyz"])
        let alone = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        let expected = (Pixels(try await alone.renderOffscreen(scene: old)), Pixels(try await alone.renderOffscreen(scene: changed)))

        let context = try SwiftalMetalContext(device: device)
        let first = try MetalBackgroundRenderer(context: context)
        #expect(Pixels(try await first.renderOffscreen(scene: old)).differences(from: expected.0, 0..<400, 0..<200) == 0)
        let second = try MetalBackgroundRenderer(context: context)
        await texts(of: first, reach: second)
        #expect(await second.core.texts() == first.core.texts())
        #expect(await context.resourceSnapshot().atlasPageCount == 1)
        #expect(Pixels(try await second.renderOffscreen(scene: old)).differences(from: expected.0, 0..<400, 0..<200) == 0)
        var counts = await second.core.textCounts()
        #expect(counts.shaped == 0 && counts.drawn == 0)
        #expect(await context.resourceSnapshot().atlasPageCount == 1)

        // New glyphs go to a copy, so the page of the first view stays as it was.
        #expect(Pixels(try await second.renderOffscreen(scene: changed)).differences(from: expected.1, 0..<400, 0..<200) == 0)
        counts = await second.core.textCounts()
        #expect(counts.shaped == 1 && counts.drawn > 0)
        #expect(await context.resourceSnapshot().atlasPageCount == 2)
        #expect(await second.resourceSnapshot().atlasPageCount == 1)
        #expect(Pixels(try await first.renderOffscreen(scene: old)).differences(from: expected.0, 0..<400, 0..<200) == 0)

        // The lines also fit another scale, the glyphs do not.
        let third = try MetalBackgroundRenderer(context: context)
        await texts(of: first, reach: third)
        await texts(of: second, reach: third)
        #expect(await third.core.texts().page != nil)
        #expect(Pixels(try await third.renderOffscreen(scene: scene(["anchor 0123", "beacon 4567"], scale: 1)))
            .differences(from: Pixels(try await alone.renderOffscreen(scene: scene(["anchor 0123", "beacon 4567"], scale: 1))), 0..<200, 0..<100) == 0)
        counts = await third.core.textCounts()
        #expect(counts.shaped == 0 && counts.drawn > 0)

        // An answer that comes after the first frame or after a release changes nothing.
        let many = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        _ = try await many.renderOffscreen(scene: scene((0..<9).map { "label \($0) abcdefghijklmnop" }))
        let late = try #require(await many.core.sharedTexts())
        for renderer in [first, second] {
            let before = await renderer.core.texts()
            await renderer.core.adopt(late)
            #expect(await renderer.core.texts() == before)
        }
        let released = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        await released.releaseResources(.allRecreatable)
        await released.core.adopt(late)
        #expect(await released.core.texts() == .init(page: nil, lines: 0))
        // Without the release it takes them, and a scene without text drops them.
        let shapes = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        await shapes.core.adopt(late)
        #expect(await shapes.core.texts() == many.core.texts())
        #expect(await shapes.core.texts().lines == 9)
        // A smaller answer does not replace a larger one.
        await shapes.core.adopt(try #require(await first.core.sharedTexts()))
        #expect(await shapes.core.texts() == many.core.texts())
        _ = try await shapes.renderOffscreen(scene: scene([]))
        #expect(await shapes.core.texts() == .init(page: nil, lines: 0))
        #expect(await shapes.resourceSnapshot().atlasPageCount == 0)
    }

    /// The first color glyph starts a new page, which must not have the size of the page of another view.
    @Test func aSmallViewDoesNotTakeTheSizeOfALargePage() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), context = try SwiftalMetalContext(device: device)
        func scene(_ text: String, size: Float) -> RenderScene {
            let box = Rect2D(width: 600, height: 300)
            return RenderScene(viewport: box.size, scale: 2, textRuns: [TextRun(text: text, frame: box, font: FontSpec(size: size), color: .white)])
        }
        let large = try MetalBackgroundRenderer(context: context)
        _ = try await large.renderOffscreen(scene: scene("abcdefghijklmnopqrstuvwxyz", size: 60))
        #expect(await large.resourceSnapshot().atlasBytes > 256 * 256)
        let small = try MetalBackgroundRenderer(context: context)
        await texts(of: large, reach: small)
        #expect(await small.core.texts().page != nil)
        _ = try await small.renderOffscreen(scene: scene("🙂", size: 12))
        #expect(await small.resourceSnapshot().atlasBytes == 256 * 256 * 4)
        // A page with colors stays with its view, its lines do not.
        let other = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        await other.core.adopt(try #require(await small.core.sharedTexts()))
        #expect(await other.core.texts() == .init(page: nil, lines: small.core.texts().lines))
    }

    /// The first frame comes without the answer of a busy view, and the thread of a closed view ends without it.
    @Test func aNewViewDoesNotWaitForABusyOne() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let open = try MetalBackgroundRenderer(context: context), gate = GPURingStream(capacity: 1)
        _ = try await open.renderOffscreen(scene: motionScene)
        open.core.thread.post { for _ in 0..<10_000 where gate.generation == 0 { usleep(1000) } }
        weak var thread: RunLoopExecutor?
        do {
            let new = try MetalBackgroundRenderer(context: context)
            thread = new.core.thread
            _ = try await new.renderOffscreen(scene: motionScene)
            #expect(await new.core.textCounts().shaped == 1)
        }
        for _ in 0..<800 where thread != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(thread == nil)
        gate.push(1)
    }

    @Test func aLateOrSkippedFrameDoesNotMoveThePresentedClock() async throws {
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        // Seven frames, the last one skipped (time 0) and the one before it late.
        for time in [1.0, 2, 3, 5, 4, 0] { await renderer.core.presented(at: time, clock: 10 * time) }
        #expect(await renderer.lastPresentedClock == 50)
        #expect(await renderer.frameTimingSnapshot().presentationIntervalUS == 2e6)
    }

    @Test func quietPostsRunInOrderBeforeALaterJob() async throws {
        let core = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))).core
        let (values, sink) = AsyncStream<Int>.makeStream()
        let quietPost = await core.quietPost
        for value in 1...3 { quietPost { sink.yield(value) } }
        try await Task.sleep(for: .milliseconds(5))
        core.thread.post { sink.finish() }
        var seen = [Int]()
        for await value in values { seen.append(value) }
        #expect(seen == [1, 2, 3])
    }

    /// The statistics cost a frame nothing: nothing is sent, the getters ask each open view.
    @Test func theContextSumsItsOpenViews() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        #expect(await context.frameTimingSnapshot() == FrameTimingSnapshot())
        #expect(await context.resourceSnapshot().activeRendererCount == 0)
        let first = try MetalBackgroundRenderer(context: context)
        first.submit(scene: motionScene)
        _ = try await first.measureSubmittedFrame()
        // Something can still hold the core of a closed view.
        let closed: RenderCore
        do {
            let second = try MetalBackgroundRenderer(context: context)
            second.submit(scene: motionScene)
            _ = try await second.measureSubmittedFrame()
            let one = await second.resourceSnapshot(), both = await context.resourceSnapshot()
            #expect(one.activeRendererCount == 1 && both.activeRendererCount == 2)
            #expect(one.glyphBufferBytes > 0 && both.glyphBufferBytes == 2 * one.glyphBufferBytes)
            #expect(both.pipelineCount == one.pipelineCount)
            // The newest frame of all views.
            #expect(await context.frameTimingSnapshot() == second.frameTimingSnapshot())
            _ = try await first.measureSubmittedFrame()
            #expect(await context.frameTimingSnapshot() == first.frameTimingSnapshot())
            _ = try await second.measureSubmittedFrame()
            closed = second.core
        }
        for _ in 0..<200 {
            if await context.resourceSnapshot().activeRendererCount == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await context.resourceSnapshot() == first.resourceSnapshot())
        #expect(await context.frameTimingSnapshot() == first.frameTimingSnapshot())
        withExtendedLifetime(closed) {}
    }

    /// The number of frames between two repacks decides, so a view that draws something else for a second keeps its small page.
    @Test func aViewWithTextsThatTakeTurnsGetsALargerPage() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let renderer = try MetalBackgroundRenderer(context: context)
        func draw(_ letters: String) async throws -> Int {
            var scene = motionScene
            scene.textRuns = [TextRun(text: letters, frame: Rect2D(width: 4000, height: 120), font: .init(size: 80))]
            renderer.submit(scene: scene)
            _ = try await renderer.measureSubmittedFrame()
            return await renderer.resourceSnapshot().atlasBytes
        }
        _ = try await draw("ABCDEFGHIJKLM")
        for _ in 0..<60 { #expect(try await draw("NOPQRSTUVWXYZ") == 512 * 512) }
        #expect(try await draw("ABCDEFGHIJKLM") == 512 * 512)
        #expect(try await draw("NOPQRSTUVWXYZ") == 1024 * 1024)
        #expect(try await draw("ABCDEFGHIJKLM") == 1024 * 1024)
    }

    /// Labels on screen are never shaped twice, however many other texts came and went.
    @Test(arguments: [40, 700]) func textsOnScreenStayShaped(labels: Int) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let atlas = GlyphAtlas()
        let fixed = (0..<labels).map { TextRun(text: "Row \($0)", frame: Rect2D(width: 80, height: 14)) }
        _ = try atlas.prepare(fixed, scale: 1, device: device)
        for value in 0..<1000 {
            _ = try atlas.prepare(fixed + [TextRun(text: "\(value) ms", frame: Rect2D(width: 80, height: 14))], scale: 1, device: device)
        }
        #expect(atlas.shapeMissCount == UInt64(labels) + 1000)
    }

    @Test func aGlyphThatFitsNoPageLeavesTheNextPageSmall() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let atlas = GlyphAtlas(), frame = Rect2D(width: 40000, height: 40000)
        #expect(throws: MetalRenderError.self) {
            try atlas.prepare([TextRun(text: "W", frame: frame, font: .init(size: 9000))], scale: 2, device: device)
        }
        _ = try atlas.prepare([TextRun(text: "W", frame: frame)], scale: 2, device: device)
        #expect(atlas.page?.texture.width == 256)
        // A view that never drew a text keeps none of another view.
        let new = GlyphAtlas()
        new.adopt(try #require(atlas.share()))
        #expect(throws: MetalRenderError.self) {
            try new.prepare([TextRun(text: "W", frame: frame, font: .init(size: 9000))], scale: 2, device: device)
        }
        #expect(new.page == nil && new.keptLines == 0)
        atlas.release()
        #expect(atlas.page == nil && atlas.keptLines == 1)
    }

    /// A page with colors stays with its view, so the lines and the page can come from two views.
    @Test(arguments: [false, true]) func theLargestTablesOfAllViewsStay(isReversed: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), frame = Rect2D(width: 200, height: 20)
        func atlas(_ texts: [String]) throws -> GlyphAtlas {
            let atlas = GlyphAtlas()
            _ = try atlas.prepare(texts.map { TextRun(text: $0, frame: frame) }, scale: 2, device: device)
            return atlas
        }
        let colors = try atlas(["🙂"] + (0..<9).map { "a\($0)" }), plain = try atlas(["abc"]), new = GlyphAtlas()
        let answers = try [colors, plain, atlas(["a"])].map { try #require($0.share()) }
        for answer in isReversed ? answers.reversed() : answers { new.adopt(answer) }
        #expect(new.page?.texture === plain.page?.texture && new.keptLines == 10)
        // An answer that waits does not keep the old page in the count of its view.
        _ = try plain.prepare([TextRun(text: "xyz", frame: frame)], scale: 2, device: device)
        withExtendedLifetime(answers) { #expect(plain.livePages.count == 1) }
    }

    /// The first texts of a view do not fit on the page of another one. Then nothing of that page stays, also not its size.
    @Test func aFullPageOfAnotherViewDoesNotMakeThisOneLarge() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        func atlas(_ text: Substring) throws -> GlyphAtlas {
            let atlas = GlyphAtlas()
            _ = try atlas.prepare([run(text)], scale: 1, device: device)
            return atlas
        }
        func run(_ text: Substring) -> TextRun {
            TextRun(text: String(text), frame: Rect2D(width: 40000, height: 300), font: .init(size: 200))
        }
        let letters = "ABCDEFGHKLMNOPQRSTUVWXYZabcdefghkmnopqrsuvwxyz0123456789"
        var open = try atlas(letters.prefix(1)), count = 1
        while count < letters.count, case let next = try atlas(letters.prefix(count + 1)), next.page?.texture.width ?? 0 <= 1024 { (open, count) = (next, count + 1) }
        #expect(open.page?.texture.width == 1024)
        let new = GlyphAtlas()
        new.adopt(try #require(open.share()))
        #expect(new.page?.texture === open.page?.texture)
        _ = try new.prepare([run(letters.dropFirst(count).prefix(1))], scale: 1, device: device)
        #expect(new.page?.texture.width == 256)
    }

    /// A space has no place on the page, so nothing has to stay beside it when the page grows.
    @Test func aSpaceDoesNotMakeThePageLarger() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        for text in ["EF", " EF"] {
            let atlas = GlyphAtlas()
            _ = try atlas.prepare([TextRun(text: text, frame: Rect2D(width: 4000, height: 600), font: .init(size: 380))], scale: 1, device: device)
            #expect(atlas.page?.texture.width == 512)
        }
    }

    /// Both texts are equal strings with equal ranges, but only one shows a bold X.
    @Test func boldRangesFollowTheFormOfTheText() throws {
        let runs = ["**\u{E9}X**", "**e\u{301}**X"].map { source in
            let markdown = Markdown(source)
            var run = TextRun(text: markdown.text, frame: Rect2D(width: 200, height: 20))
            run.spans = markdown.spans
            return run
        }
        #expect(runs[0].text == runs[1].text && runs[0].spans == runs[1].spans)
        let atlas = GlyphAtlas()
        _ = try atlas.prepare(runs, scale: 2, device: #require(MTLCreateSystemDefaultDevice()))
        #expect(atlas.shapeMissCount == 2)
    }

    /// Each reference draws one part alone, so its page never grows.
    @Test func aGrownPageShowsTheSamePixels() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        func draw(_ runs: [TextRun], _ slots: [NumericTextSlot], _ streams: [GPUNumericStream]) async throws -> (Pixels, Int) {
            let renderer = try MetalBackgroundRenderer(context: context)
            let scene = RenderScene(viewport: Size2D(width: 700, height: 300), scale: 2, clearColor: .black,
                                    textRuns: runs, numericTextSlots: slots)
            let image = try await renderer.renderOffscreen(scene: scene, numericStreams: streams)
            return (Pixels(image), await renderer.resourceSnapshot().atlasBytes)
        }
        let rows = ["ABCDEFGHIJKLM", "NOPQRSTUVWXYZ", "abcdefghijklm", "nopqrstuvwxyz"]
        let runs = rows.enumerated().map { row, text in
            TextRun(text: text, frame: Rect2D(x: 0, y: Float(row) * 50, width: 700, height: 50), font: .init(size: 30))
        }
        // The font of the second slot makes the page grow after the table of the first one is made.
        let streams = ["12.5%", "678"].map { GPUNumericStream(initial: $0, maxSlots: 6) }
        let slots = zip(streams, [Float(30), 60]).enumerated().map { index, slot in
            NumericTextSlot(streamID: slot.0.id, frame: Rect2D(x: Float(index) * 350, y: 200, width: 350, height: 100),
                            font: .init(size: slot.1), color: .white, maxSlots: 6)
        }
        let (all, bytes) = try await draw(runs, slots, streams)
        #expect(bytes == 1024 * 1024)
        for (row, run) in runs.enumerated() {
            let (alone, bytes) = try await draw([run], [], [])
            #expect(bytes == 256 * 256)
            #expect(alone.lit(0..<1400, row * 100..<(row + 1) * 100) > 0)
            #expect(alone.differences(from: all, 0..<1400, row * 100..<(row + 1) * 100) == 0)
        }
        for (index, slot) in slots.enumerated() {
            let (alone, _) = try await draw([], [slot], [streams[index]])
            #expect(alone.lit(index * 700..<(index + 1) * 700, 400..<600) > 0)
            #expect(alone.differences(from: all, index * 700..<(index + 1) * 700, 400..<600) == 0)
        }
    }

    /// A page of 256 holds only a few of these glyphs. The next ones go beside them.
    @Test func aGrownPageUsesTheSpaceBesideItsOldPart() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let atlas = GlyphAtlas()
        let texts = "ABCDEFGHKLNOPQRSTUVX".map { TextRun(text: String($0), frame: Rect2D(width: 200, height: 100), font: .init(size: 66)) }
        func pixels(_ quads: some Sequence<GlyphQuad>, side: Int = 512) throws -> [[UInt8]] {
            let texture = try #require(atlas.page?.texture)
            try #require(texture.width == side)
            return quads.map { quad in
                let place = quad.uv * Float(side), width = Int(place.z), height = Int(place.w)
                var bytes = [UInt8](repeating: 0, count: width * height)
                texture.getBytes(&bytes, bytesPerRow: width, from: MTLRegionMake2D(Int(place.x), Int(place.y), width, height), mipmapLevel: 0)
                return bytes
            }
        }
        let small = try pixels(atlas.prepare(Array(texts.prefix(3)), scale: 2, device: device).quads, side: 256)
        #expect(small.allSatisfy { $0.contains { $0 > 0 } })
        // The last glyphs are beside the old part. The next batch copies the page while the shelf is still higher than the old part.
        let first = try pixels(atlas.prepare(Array(texts.prefix(8)), scale: 2, device: device).quads)
        #expect(Array(first.prefix(3)) == small)
        #expect(first.allSatisfy { $0.contains { $0 > 0 } })
        let quads = try atlas.prepare(texts, scale: 2, device: device).quads
        #expect(try pixels(quads.prefix(8)) == first)
        #expect(quads.count == texts.count)
        #expect(quads.contains { $0.uv.x >= 0.5 && $0.uv.y < 0.1 })
        for (i, a) in quads.enumerated() {
            for b in quads[(i + 1)...] {
                #expect(a.uv.x + a.uv.z <= b.uv.x || b.uv.x + b.uv.z <= a.uv.x || a.uv.y + a.uv.w <= b.uv.y || b.uv.y + b.uv.w <= a.uv.y)
            }
        }
    }

    @Test func newGlyphsOfOneFontShareADrawCall() throws {
        let atlas = GlyphAtlas(), text = TextRun(text: "abcdefghijklmnopqrstuvwxyz", frame: Rect2D(width: 400, height: 20))
        _ = try atlas.prepare([text], scale: 2, device: #require(MTLCreateSystemDefaultDevice()))
        #expect(atlas.glyphRasterMissCount == 26 && atlas.glyphDrawCallCount == 1)
    }

    /// The second batch starts on a shelf that already has glyphs, and fills several more.
    @Test func newGlyphsAreUploadedByShelfAndKeepTheOlderOnes() throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas()
        // They fit on a page of 256, so all new ones are one part, which starts right of the older ones and is as wide as the page.
        let texts = (0..<69).map { TextRun(text: String(UnicodeScalar(0xAC00 + $0 * 28)!), frame: Rect2D(width: 40, height: 20), font: .init(size: 11)) }
        func pixels(_ quads: some Sequence<GlyphQuad>) throws -> [[UInt8]] {
            let texture = try #require(atlas.page?.texture)
            return quads.map { quad in
                let place = (quad.uv * Float(texture.width)).rounded(.toNearestOrEven), width = Int(place.z), height = Int(place.w)
                var bytes = [UInt8](repeating: 0, count: width * height)
                texture.getBytes(&bytes, bytesPerRow: width, from: MTLRegionMake2D(Int(place.x), Int(place.y), width, height), mipmapLevel: 0)
                return bytes
            }
        }
        let olderQuads = try atlas.prepare(Array(texts.prefix(5)), scale: 2, device: device).quads
        let older = try pixels(olderQuads), published = try #require(atlas.page?.texture)
        func bytes(of texture: MTLTexture) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 256 * 256)
            texture.getBytes(&bytes, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 256, 256), mipmapLevel: 0)
            return bytes
        }
        try #require(published.width == 256)
        let publishedBytes = bytes(of: published)
        let uploads = atlas.glyphUploadCount, draws = atlas.glyphDrawCallCount
        let quads = try atlas.prepare(texts, scale: 2, device: device).quads
        let all = try pixels(quads), shelves = Set(quads.dropFirst(5).map(\.uv.y))
        #expect(all.count == texts.count && Array(all.prefix(5)) == older)
        #expect(all.allSatisfy { $0.contains { $0 > 0 } })
        #expect(atlas.page?.texture.width == 256 && atlas.glyphDrawCallCount - draws == 1)
        #expect(shelves.count > 2 && shelves.contains(quads[4].uv.y))
        #expect(atlas.glyphUploadCount - uploads == UInt64(shelves.count))
        // The GPU can still read the published page.
        #expect(atlas.page?.texture !== published && bytes(of: published) == publishedBytes)
        // Each glyph has the pixels that it has alone on a page.
        for index in 5..<texts.count {
            let alone = GlyphAtlas(), quad = try alone.prepare([texts[index]], scale: 2, device: device).quads[0]
            let texture = try #require(alone.page?.texture), place = (quad.uv * Float(texture.width)).rounded(.toNearestOrEven)
            var bytes = [UInt8](repeating: 0, count: Int(place.z * place.w))
            texture.getBytes(&bytes, bytesPerRow: Int(place.z), from: MTLRegionMake2D(Int(place.x), Int(place.y), Int(place.z), Int(place.w)), mipmapLevel: 0)
            #expect(bytes == all[index])
        }
    }

    @Test(arguments: [(64, UInt64(1)), (65, 2)]) func aBatchDrawsAfter64NewGlyphs(count: Int, draws: UInt64) throws {
        let atlas = GlyphAtlas()
        let texts = (0..<count).map { TextRun(text: String(UnicodeScalar(0xAC00 + $0 * 13)!), frame: Rect2D(width: 40, height: 20), font: .init(size: 11)) }
        _ = try atlas.prepare(texts, scale: 2, device: #require(MTLCreateSystemDefaultDevice()))
        #expect(atlas.page?.texture.width == 256 && atlas.glyphRasterMissCount == UInt64(count))
        #expect(atlas.glyphDrawCallCount == draws)
    }

    /// The page has space for 64 new glyphs, but not for the large one after them. It starts again before anything is drawn.
    @Test func aFullPageIsNotDrawnBeforeItStartsAgain() throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas()
        func texts(_ range: Range<Int>) -> [TextRun] {
            range.map { TextRun(text: String(UnicodeScalar(0xAC00 + $0 * 13)!), frame: Rect2D(width: 40, height: 20), font: .init(size: 11)) }
        }
        _ = try atlas.prepare(texts(0..<340), scale: 2, device: device)
        try #require(atlas.page?.texture.width == 512)
        let draws = atlas.glyphDrawCallCount, misses = atlas.glyphRasterMissCount
        let large = TextRun(text: "한", frame: Rect2D(width: 200, height: 200), font: .init(size: 130))
        #expect(try atlas.prepare(texts(340..<404) + [large], scale: 2, device: device).quads.count == 65)
        // All 65 were placed twice: the page did start again.
        #expect(atlas.page?.texture.width == 512 && atlas.glyphRasterMissCount - misses == 130)
        #expect(atlas.glyphDrawCallCount - draws == 2)
    }

    /// A batch draws after every 64 new glyphs. Before it ends, the page can grow, start again because it is full, or need colors.
    @Test(arguments: [("grows", 0, 200, 512, 4), ("full", 420, 300, 512, 0), ("colors", 0, 100, 256, 0)])
    func aLargeBatchIsDrawnInParts(name: String, older: Int, count: Int, side: Int, draws: UInt64) throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas(), reference = GlyphAtlas()
        func text(_ string: String) -> TextRun { TextRun(text: string, frame: Rect2D(width: 40, height: 20), font: .init(size: 11)) }
        func syllables(_ range: Range<Int>) -> [TextRun] { range.map { text(String(UnicodeScalar(0xAC00 + $0 * 13)!)) } }
        func pixels(_ atlas: GlyphAtlas, _ quads: [GlyphQuad]) throws -> [[UInt8]] {
            let texture = try #require(atlas.page?.texture), size = texture.pixelFormat == .rgba8Unorm ? 4 : 1
            return quads.map { quad in
                let place = (quad.uv * Float(texture.width)).rounded(.toNearestOrEven), width = Int(place.z), height = Int(place.w)
                var bytes = [UInt8](repeating: 0, count: width * height * size)
                texture.getBytes(&bytes, bytesPerRow: width * size, from: MTLRegionMake2D(Int(place.x), Int(place.y), width, height), mipmapLevel: 0)
                return bytes
            }
        }
        if older > 0 { _ = try atlas.prepare(syllables(0..<older), scale: 2, device: device) }
        let runs = syllables(older..<(older + count)) + (name == "colors" ? [text("🙂")] : [])
        let before = atlas.glyphDrawCallCount, drawn = try pixels(atlas, atlas.prepare(runs, scale: 2, device: device).quads)
        #expect(atlas.page?.texture.width == side)
        #expect(atlas.glyphDrawCallCount - before >= draws)
        // Here every batch has one new glyph.
        for index in runs.indices.reversed() { _ = try reference.prepare(Array(runs[index...]), scale: 2, device: device) }
        let alone = try pixels(reference, reference.prepare(runs, scale: 2, device: device).quads)
        #expect(drawn.count == runs.count && alone.allSatisfy { $0.contains { $0 > 0 } })
        #expect(drawn == alone)
    }

    /// Each glyph of a batch has the same pixels as a glyph that is drawn alone.
    @Test(arguments: [Float(1), 2, 3]) func glyphsDrawnTogetherLookAsIfDrawnAlone(scale: Float) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // The emoji makes the page a color page, and the large letters make parts of their own.
        func run(_ text: String, size: Float) -> TextRun {
            TextRun(text: text, frame: Rect2D(width: 400, height: 200), font: .init(size: size), alignment: .center)
        }
        let letters = "ABWjQfÅ가힣뷁あ漢g@_|".map(String.init)
        let runs = (0..<12).map { run(String(UnicodeScalar(0x1F600 + $0)!), size: 13) }
            + letters.map { run($0, size: 13) } + letters.map { run($0, size: 80) }
        let atlas = GlyphAtlas(), fonts = TextCaches()
        let quads = try atlas.prepare(runs, scale: scale, device: device).quads
        try #require(quads.count == runs.count)
        let texture = try #require(atlas.page?.texture)
        #expect(texture.pixelFormat == .rgba8Unorm)
        for (run, quad) in zip(runs, quads) {
            // The quad is in points, so a third of a pixel can leave a rounding error.
            let place = (quad.uv * Float(texture.width)).rounded(.toNearestOrEven), width = Int(place.z), height = Int(place.w)
            var drawn = [UInt8](repeating: 0, count: width * height * 4)
            texture.getBytes(&drawn, bytesPerRow: width * 4, from: MTLRegionMake2D(Int(place.x), Int(place.y), width, height), mipmapLevel: 0)

            let units = Array(run.text.utf16)
            let font = CTFontCreateForString(fonts.resolveFont(run.font).font, run.text as CFString, CFRange(location: 0, length: units.count))
            var glyphs = [CGGlyph](repeating: 0, count: units.count), origin = CGPoint.zero
            #expect(CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count))
            let box = CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, nil, 1), pixel = CGFloat(scale)
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setAllowsFontSmoothing(false)
            context.setFillColor(gray: 1, alpha: 1)
            context.translateBy(x: 1 - floor(box.minX * pixel), y: 1 - floor(box.minY * pixel))
            context.scaleBy(x: pixel, y: pixel)
            CTFontDrawGlyphs(font, glyphs, &origin, 1, context)
            let alone = Array(UnsafeRawBufferPointer(start: try #require(context.data), count: drawn.count))
            #expect(drawn == alone && alone.contains { $0 > 0 }, "\(run.text) \(run.font.size)")
        }
    }

    @Test func twoSetsOfLinesStayAndALargeDocumentDoesNot() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let atlas = GlyphAtlas()
        func rows(_ range: Range<Int>) -> [TextRun] { range.map { TextRun(text: "Row \($0)", frame: Rect2D(width: 80, height: 14)) } }
        for _ in 0..<4 {
            _ = try atlas.prepare(rows(0..<256), scale: 1, device: device)
            _ = try atlas.prepare(rows(256..<512), scale: 1, device: device)
        }
        #expect(atlas.shapeMissCount == 512)
        _ = try atlas.prepare(rows(1000..<4000), scale: 1, device: device)
        _ = try atlas.prepare(rows(0..<1), scale: 1, device: device)
        #expect(atlas.keptLines <= 1024)
    }

    @Test func slotsShareTheAtlasOfTheirView() throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let atlas = GlyphAtlas()
        let slots = (0..<3).map { _ in FrameBuffers() }
        var scene = motionScene
        for slot in slots {
            _ = try slot.prepare(scene, serial: 1, spaceCount: 1, device: context.device, atlas: atlas)
        }
        #expect(slots.allSatisfy { $0.page != nil && $0.page === slots[0].page })
        #expect(atlas.shapeMissCount == 1)
        #expect(atlas.livePages.count == 1)
        #expect(atlas.livePages[0].bytes == 256 * 256)

        // A command that still reads the old page keeps it in the count.
        var lease = slots[0].page?.lease
        weak let old = slots[0].page
        scene.textRuns[0].font = .init(size: 480)
        _ = try slots[0].prepare(scene, serial: 2, spaceCount: 1, device: context.device, atlas: atlas)
        #expect(old == nil && slots[1].page == nil && slots[0].page != nil)
        #expect(atlas.livePages.count == 2)
        #expect(lease?.bytes == 256 * 256)
        lease = nil
        #expect(atlas.livePages.count == 1)
        scene.scale = 1
        _ = try slots[0].prepare(scene, serial: 3, spaceCount: 1, device: context.device, atlas: atlas)
        #expect(atlas.livePages.count == 1)
        scene.textRuns = []
        _ = try slots[0].prepare(scene, serial: 4, spaceCount: 1, device: context.device, atlas: atlas)
        #expect(atlas.livePages.count == 0)
    }

    /// Two sets of texts that do not fit on one 512 page take turns.
    @Test(arguments: [(59, 1024), (60, 512), (61, 512)])
    func atlasGrowsOnlyWhenItFillsUpWithin60Frames(frames: UInt64, side: Int) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let atlas = GlyphAtlas()
        func texts(_ letters: String) -> [TextRun] {
            [TextRun(text: letters, frame: Rect2D(width: 4000, height: 120), font: .init(size: 80))]
        }
        let first = texts("ABCDEFGHIJKLM"), second = texts("NOPQRSTUVWXYZ")
        func prepare(_ runs: [TextRun], frame: UInt64) throws -> Int {
            atlas.frame = frame
            _ = try atlas.prepare(runs, scale: 2, device: device)
            return try #require(atlas.page).texture.width
        }
        #expect(try prepare(first, frame: 100) == 512)
        #expect(try prepare(second, frame: 101) == 512)
        #expect(try prepare(first, frame: 101 + frames) == side)
        let misses = atlas.glyphRasterMissCount
        _ = try prepare(second, frame: 102 + frames)
        _ = try prepare(first, frame: 103 + frames)
        // The larger page kept the glyphs of the smaller one, and it holds both sets.
        if side == 1024 { #expect(atlas.glyphRasterMissCount == misses) }
        // A page for another scale starts small again.
        _ = try atlas.prepare(motionScene.textRuns, scale: 1, device: device)
        #expect(atlas.page?.texture.width == 256)
    }

    @Test func digitsFollowThePageOfAnotherSlot() throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let atlas = GlyphAtlas()
        let slots = (0..<2).map { _ in FrameBuffers() }
        let stream = GPUNumericStream(initial: "42%", maxSlots: 4)
        let box = Rect2D(width: 200, height: 40)
        var scene = RenderScene(viewport: box.size, scale: 2, textRuns: [.init(text: "CPU", frame: box)], numericTextSlots: [
            .init(streamID: stream.id, frame: box, font: .readout, color: .white, maxSlots: 4)
        ])
        func update(_ slot: FrameBuffers) throws -> Int {
            try slot.numeric.update(slot.numericSlots, tables: slot.numericTables, streams: [stream.id: stream], device: context.device)
            return slot.numeric.uploadBytes
        }
        _ = try slots[0].prepare(scene, serial: 1, spaceCount: 1, device: context.device, atlas: atlas)
        #expect(try update(slots[0]) > 0)
        #expect(try update(slots[0]) == 0)
        scene.textRuns[0].font = .init(size: 480)
        _ = try slots[1].prepare(scene, serial: 2, spaceCount: 1, device: context.device, atlas: atlas)
        #expect(try update(slots[1]) > 0)
        // The slots of the scene did not change, but the digits moved.
        _ = try slots[0].prepare(scene, serial: 2, spaceCount: 1, device: context.device, atlas: atlas, sharing: slots[1])
        #expect(slots[0].page === slots[1].page && slots[0].numericTables[0] === slots[1].numericTables[0])
        #expect(try update(slots[0]) > 0)
    }

    /// Times that are exact in binary, so the test compares them directly.
    @Test func aPreviewKeepsItsRateAndRemembersAMissedFrame() {
        /// For each time: nil when the client gets the frame, else the time until it can get the one it missed.
        func waits(_ pacer: PreviewPacer, _ times: Double..., busyAt: Double? = nil) -> [Double?] {
            var pacer = pacer
            return times.map {
                _ = pacer.accepts(at: $0, isFree: $0 != busyAt)
                return pacer.retry(at: $0)
            }
        }
        let quarter = PreviewPacer(interval: 0.25)
        // The third frame is late and does not move the plan. After the pause the plan starts again, so no burst follows.
        #expect(waits(quarter, 10, 10.125, 10.375, 10.4375, 10.5, 20, 20.125) == [nil, 0.125, nil, 0.0625, nil, nil, 0.125])
        // A busy client waits for its own end, not for a time.
        #expect(waits(quarter, 10, 20, 20.125, busyAt: 20) == [nil, 0, nil])
        #expect(waits(PreviewPacer(interval: 0.25, tolerance: 0.0625), 10, 10.125, 10.1875, 10.375, 10.4375) == [nil, 0.125, nil, 0.125, nil])
        #expect(waits(PreviewPacer(interval: 0), 10, 10) == [nil, nil])
        var missed = quarter
        for time in [10, 10.125] { _ = missed.accepts(at: time, isFree: true) }
        let answers = [10.125, 11, 11].map { missed.retry(at: $0) }
        #expect(answers == [0.125, 0, nil])
    }

    /// One image at a time reaches the client. A busy client misses frames, and nothing comes after nil.
    @MainActor @Test(.timeLimit(.minutes(1))) func aPreviewClientGetsPresentedPixels() async throws {
        let renderer = try MetalBackgroundRenderer()
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)
        func draw(_ color: ColorRGBA) async throws {
            renderer.submit(scene: RenderScene(viewport: Size2D(width: 8, height: 4), scale: 1, clearColor: color))
            for _ in 0..<200 {
                if await renderer.render(to: layer) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("No drawable")
        }
        func firstPixel(_ image: CGImage) throws -> [UInt8] {
            let data = try #require(image.dataProvider?.data as Data?)
            return Array(data.prefix(4))
        }
        let (images, sink) = AsyncStream<CGImage>.makeStream()
        renderer.setPreviewFrameHandler { sink.yield($0) }
        var next = images.makeAsyncIterator()
        try await draw(.white)
        let white = try #require(await next.next())
        #expect(white.width == 8 && white.height == 4 && white.bytesPerRow == 32)
        #expect(try firstPixel(white) == [255, 255, 255, 255])
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes > 0)
        // 1/15 s after the last image the client can get the next one. The buffer is free again.
        try await Task.sleep(for: .milliseconds(80))
        try await draw(.black)
        #expect(try firstPixel(#require(await next.next())) == [0, 0, 0, 255])

        renderer.setPreviewFrameHandler(nil)
        try await Task.sleep(for: .milliseconds(80))
        try await draw(.white)
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes == 0)
        try await Task.sleep(for: .milliseconds(50))
        sink.finish()
        #expect(await next.next() == nil)
    }

    /// The frame is on its way when the client leaves. No sleep before that, so the client gets it in most rounds without the cancel.
    @MainActor @Test(.timeLimit(.minutes(1))) func noPreviewImageComesAfterNil() async throws {
        let renderer = try MetalBackgroundRenderer()
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 800, height: 400)
        renderer.submit(scene: RenderScene(viewport: Size2D(width: 800, height: 400), scale: 1, clearColor: .white))
        let images = GPURingStream(capacity: 1)
        for _ in 0..<10 {
            renderer.setPreviewFrameHandler { _ in images.push(1) }
            while await !renderer.render(to: layer) { try await Task.sleep(for: .milliseconds(5)) }
            renderer.setPreviewFrameHandler(nil)
            let count = images.generation
            try await Task.sleep(for: .milliseconds(20))
            #expect(images.generation == count)
        }
    }

    /// Nothing wakes the thread of the view when the GPU ends, so the tap asks again after a short time.
    @Test(.timeLimit(.minutes(1))) func aBusyPixelBufferClientIsAskedAgain() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let context = try SwiftalMetalContext(device: device)
        let pipeline = try SwiftalShaders.Extras(context.shaders).copyScene.get()
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 8, height: 8, mipmapped: false)
        let target = try #require(device.makeTexture(descriptor: descriptor))
        let tap = PreviewSurfaceTap(PreviewSurfaceClient(maxFPS: 0, inFlightLimit: 1) { _ in })
        let command = try #require(context.commands.makeCommandBuffer())
        tap.deliver(try #require(tap.reserve(target) { pipeline }), after: command, timestamp: 0)
        #expect(tap.retry(at: CACurrentMediaTime()) == nil)
        #expect(tap.reserve(target) { pipeline } == nil)
        #expect(tap.retry(at: CACurrentMediaTime()) == 0.01)
        #expect(tap.retry(at: 0) ?? 0 > 1)
        let (ended, end) = AsyncStream<Never>.makeStream()
        command.addCompletedHandler { _ in end.finish() }
        command.commit()
        for await _ in ended {}
        #expect(tap.retry(at: CACurrentMediaTime()) == 0)
        #expect(tap.reserve(target) { pipeline } != nil)
    }

    @MainActor @Test func threeOutstandingCommandsRetireTheirAtlas() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let renderer = try MetalBackgroundRenderer(context: context)
        let scene = motionScene
        renderer.submit(scene: scene)
        let layers = (0..<3).map { _ in
            let layer = CAMetalLayer()
            layer.device = context.device
            layer.drawableSize = CGSize(width: 200, height: 120)
            return layer
        }
        // Reserve the first queue position so none of the three real draws can
        // finish before the repack. No busy wait or GPU-side spin loop.
        let gate = try #require(context.commands.makeCommandBuffer())
        gate.enqueue()
        do {
            defer { gate.commit() }
            for layer in layers {
                let bytes = await renderer.resourceSnapshot().glyphBufferBytes
                for _ in 0..<200 {
                    if await renderer.render(to: layer) { break }
                    try await Task.sleep(for: .milliseconds(1))
                }
                for _ in 0..<200 {
                    if await renderer.resourceSnapshot().glyphBufferBytes > bytes { break }
                    try await Task.sleep(for: .milliseconds(1))
                }
                try #require(await renderer.resourceSnapshot().glyphBufferBytes > bytes)
            }
            #expect(await renderer.metrics.frameCounter == 0)
            #expect(await context.resourceSnapshot().atlasPageCount == 1)
            #expect(await context.resourceSnapshot().atlasBytes == 256 * 256)
            var runs = scene.textRuns
            runs[0].font = .init(size: 480)
            try await renderer.core.repack(runs, scale: scene.scale)
            #expect(await context.resourceSnapshot().atlasPageCount == 2)
        }
        await renderer.releaseResources(.allRecreatable)
        #expect(await renderer.metrics.frameCounter == 3)
        #expect(await context.resourceSnapshot().atlasPageCount == 0)
        #expect(await context.resourceSnapshot().glyphBufferBytes == 0)
    }

    @Test func releaseAndReopen() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let renderer = try MetalBackgroundRenderer(context: context)
        let scene = motionScene
        let before = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: .cyberpunkCRT()))
        let live = await renderer.resourceSnapshot()
        #expect(live.intermediateTextureBytes > 0 && live.geometryBufferBytes > 0 && live.glyphBufferBytes > 0)
        await renderer.releaseResources(.allRecreatable)
        let empty = await context.resourceSnapshot()
        #expect(empty.intermediateTextureBytes == 0 && empty.geometryBufferBytes == 0)
        #expect(empty.glyphBufferBytes == 0 && empty.atlasBytes == 0)
        let after = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: .cyberpunkCRT()))
        #expect(CFEqual(before.data, after.data))
        _ = try await renderer.renderOffscreen(scene: scene)
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes == 0)
    }

    /// Times in refreshes, taken from measured runs: when the link calls, and when the frame ends.
    @Test(arguments: [
        ("steady", [(0, 0.3), (1, 1.4), (2, 2.9), (3, 3.2)], [0, 1, 2, 3]),
        ("one missed refresh", [(0, 1.64), (1, 1.9), (2, 2.1), (3, 3.2)], [0, 2, 3]),
        ("two missed, the link keeps its next call", [(2, 4.18), (4.181, 4.6), (5, 5.6), (6, 6.7), (7, 7.7)], [2, 4.181, 6, 7]),
        ("two missed, the link drops its next call", [(4, 6.28), (6.281, 6.8), (8, 8.3), (9, 9.4)], [4, 6.281, 8, 9]),
        ("a resumed link calls at once", [(0, 0.2), (7.3, 7.5), (8, 8.2), (9, 9.2)], [0, 7.3, 8, 9])
    ] as [(String, [(Double, Double)], [Double])])
    func onlyOneFramePerRefresh(_ name: String, _ ticks: [(due: Double, end: Double)], _ drawn: [Double]) {
        let refresh = 1 / 60.0
        #expect(paced(ticks.map { ((100 + $0.due) * refresh, refresh, (100 + $0.end) * refresh) })
                == drawn.map { (100 + $0) * refresh }, "\(name)")
    }

    /// The link of a display with a variable rate reports a new interval with a call at the usual time. In milliseconds.
    @Test(arguments: [
        ("120 to 80 Hz after a slow frame", [(0, 8.33, 16.5), (16.67, 8.33, 18), (25, 12.5, 27), (37.5, 12.5, 40)], [0, 16.67, 25, 37.5]),
        ("30 to 120 Hz after a late frame", [(0, 33.33, 66.6), (66.67, 33.33, 70), (75, 8.33, 77), (83.33, 8.33, 85)], [0, 66.67, 75, 83.33]),
        ("60 to 30 Hz after a late frame", [(0, 16.67, 40.2), (40.21, 16.67, 45), (50, 33.33, 52), (83.33, 33.33, 85)], [0, 40.21, 83.33])
    ] as [(String, [(Double, Double, Double)], [Double])])
    func aNewRefreshRateDropsNoRefresh(_ name: String, _ ticks: [(due: Double, interval: Double, end: Double)], _ drawn: [Double]) {
        #expect(paced(ticks.map { (1 + $0.due / 1000, $0.interval / 1000, 1 + $0.end / 1000) }) == drawn.map { 1 + $0 / 1000 }, "\(name)")
    }

    private func paced(_ ticks: [(due: Double, interval: Double, end: Double)]) -> [Double] {
        var pacer = FramePacer(), result = [Double]()
        for tick in ticks where pacer.accepts(due: tick.due, target: tick.due + tick.interval) {
            pacer.drew(due: tick.due, target: tick.due + tick.interval, start: tick.due + 0.005 * tick.interval, end: tick.end)
            result.append(tick.due)
        }
        return result
    }

    @Test func aViewThatGoesAwayKeepsTheNewerViewRunning() throws {
        let renderer = try MetalBackgroundRenderer()
        let view = SwiftalMetalView(frame: .init(x: 0, y: 0, width: 10, height: 10), renderer: renderer)
        let old = RenderSurface(view: view, layer: CAMetalLayer(), core: renderer.core)
        let new = RenderSurface(view: view, layer: CAMetalLayer(), core: renderer.core)
        renderer.attach(old, size: CGSize(width: 10, height: 10))
        renderer.attach(new, size: CGSize(width: 10, height: 10))
        let revision = renderer.sentRevision
        renderer.detach(old)
        renderer.setPolicy(visible: false, fps: 0, for: old)
        renderer.resize(old, to: CGSize(width: 20, height: 20))
        #expect(renderer.sentRevision == revision)
        renderer.detach(new)
        #expect(renderer.sentRevision == revision + 1)
    }

    @Test func offscreenRequestsDoNotShareASlot() async throws {
        let renderer = try MetalBackgroundRenderer()
        let box = Rect2D(width: 64, height: 64)
        let plain = RenderScene(viewport: box.size, scale: 1, primitives: [.init(frame: box, kind: .roundedRect, fill: .white)])
        var text = plain
        text.textRuns = [.init(text: "CPU", frame: box)]
        let expected = Pixels(try await renderer.renderOffscreen(scene: text))
        async let a = renderer.benchmarkOffscreen(scene: plain, iterations: 40, reuseScene: true)
        async let b = renderer.benchmarkOffscreen(scene: text, iterations: 40, reuseScene: true)
        async let image = renderer.renderOffscreen(scene: text)
        async let release: Void = renderer.releaseResources(.transient)
        let (plainDraws, textDraws) = try await (a.drawCallCount, b.drawCallCount)
        #expect(plainDraws == 1 && textDraws == 2)
        #expect(CFEqual(Pixels(try await image).data, expected.data))
        await release
    }

    @Test func aCancelledCallerStillGetsItsImage() async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = motionScene
        let task = Task { try await renderer.renderOffscreen(scene: scene) }
        task.cancel()
        #expect(try await task.value.width == 200)
        await renderer.releaseResources()
        #expect(await renderer.resourceSnapshot().geometryBufferBytes == 0)
    }

    @Test func anEffectThatEndsAtOnceStillFreesItsTextures() async throws {
        let renderer = try MetalBackgroundRenderer()
        renderer.submit(scene: motionScene)
        _ = try await renderer.measureSubmittedFrame(screenEffect: .cyberpunkCRT())
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes > 0)
        renderer.setScreenEffect(.cyberpunkCRT())
        renderer.setScreenEffect(.off)
        _ = await renderer.frameSerials()
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes == 0)
        // The effect is off already, but an offscreen frame used one.
        _ = try await renderer.renderOffscreen(scene: motionScene, screenEffect: .cyberpunkCRT())
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes > 0)
        renderer.setScreenEffect(.off)
        _ = await renderer.frameSerials()
        #expect(await renderer.resourceSnapshot().intermediateTextureBytes == 0)
    }

    /// The main thread never suspends while the window is open: a late `CFRunLoopStop` of AppKit would end the main run
    /// loop of the runner, and the process would exit with status 0 in the middle of the run.
    @MainActor @Test func displayDriverSurvivesMainActorStall() async throws {
        await startApplication()
        let renderer = try MetalBackgroundRenderer()
        let core = renderer.core, executor = renderer.core.taskExecutor
        let rect = NSRect(x: 100, y: 100, width: 100, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let view = SwiftalMetalView(frame: rect, renderer: renderer)
        view.frameRatePolicy = .capped(60)
        window.contentView = view
        window.orderFrontRegardless()
        view.submit(scene: motionScene)
        CATransaction.flush()
        let drawn = runMainLoop(until: core) { $0.geometryBufferBytes > 0 }
        // The observers run on the render thread, which must work while the main thread sleeps.
        let stall = Task.detached(executorPreference: executor) {
            try await Task.sleep(for: .milliseconds(50))
            let before = await core.currentMetrics().frameCounter
            try await Task.sleep(for: .milliseconds(150))
            let after = await core.currentMetrics().frameCounter
            // A busy window server shows the first frames late.
            for _ in 0..<60 {
                if await core.currentTiming().presentationIntervalUS > 0 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            return (before, after, await core.currentTiming())
        }
        usleep(600_000)
        view.frameRatePolicy = .onDemand
        let pause = Task.detached(executorPreference: executor) {
            try await Task.sleep(for: .milliseconds(100))
            let paused = await core.currentMetrics().frameCounter
            try await Task.sleep(for: .milliseconds(80))
            return (paused, await core.currentMetrics().frameCounter)
        }
        usleep(300_000)
        renderer.setCRTEnvelope(.init(scaleY: 0.5))
        let change = Task.detached(executorPreference: executor) {
            try await Task.sleep(for: .milliseconds(150))
            return await core.currentMetrics().frameCounter
        }
        usleep(250_000)
        window.orderOut(nil)
        window.contentView = nil
        runMainLoop(for: 0.05)

        try #require(drawn)
        let (before, after, timing) = try await stall.value
        print("[SwiftalMetalTests] 150ms MainActor stall: \(after - before) completed, \(timing.mainActorCallbacks) main callbacks, presentation interval \(timing.presentationIntervalUS) us")
        #expect(after - before >= 3)
        #expect(timing.presentationIntervalUS > 0)
        #expect(timing.schedulingDelayUS > 0)
        #expect(timing.mainActorCallbacks == 0)
        #expect(timing.sceneRebuilds == 1)
        let (paused, later) = try await pause.value
        #expect(later == paused)
        #expect(try await change.value == paused + 1)
    }
}

extension SwiftalMetalTests {
    /// On an iPhone two views that asked for 15 to 60 and 15 to 120 got 40 and 80 fps.
    @Test @MainActor func aViewAsksForOneRateAndNotForARange() async throws {
        await startApplication()
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let rect = NSRect(x: 100, y: 100, width: 100, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let view = SwiftalMetalView(frame: rect, renderer: renderer)
        view.frameRatePolicy = .capped(40)
        window.contentView = view
        window.orderFrontRegardless()
        view.submit(scene: motionScene)
        CATransaction.flush()
        let answer = GPURingStream(capacity: 1)
        // A new scene asks for 120 until its first frame, the animation then for 40.
        let watch = Task.detached(executorPreference: core.taskExecutor) {
            defer { answer.push(1) }
            for _ in 0..<800 {
                if let range = await core.input.surface?.link.preferredFrameRateRange, range.maximum == 40 { return range.minimum }
                try await Task.sleep(for: .milliseconds(5))
            }
            return 0
        }
        _ = runMainLoop { answer.generation > 0 }
        window.orderOut(nil)
        window.contentView = nil
        runMainLoop(for: 0.05)
        watch.cancel()
        #expect(try await watch.value == 40)
    }

    @Test @MainActor func closedRenderersGiveTheirBellBack() async throws {
        var bells = Set<ObjectIdentifier>()
        for _ in 0..<40 {
            var renderer: MetalBackgroundRenderer? = try MetalBackgroundRenderer()
            bells.insert(ObjectIdentifier(renderer!.core.bell))
            renderer = nil
            try await Task.sleep(for: .milliseconds(5))
        }
        // The process keeps each bell, so the same few come back.
        #expect(bells.count < 20)
    }

    /// The last change comes right after an image, so the client cannot get it yet. When the scene rests, the client still gets it.
    /// After that, or when the last scene is empty, the view draws nothing more.
    /// The main thread never suspends while the window is open, as in `displayDriverSurvivesMainActorStall`.
    @MainActor @Test(arguments: [false, true], [false, true])
    func aPreviewClientGetsTheLastChange(asPixelBuffer: Bool, endsEmpty: Bool) async throws {
        await startApplication()
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let shades = GPURingStream(capacity: 64)
        if asPixelBuffer {
            renderer.setPreviewPixelBufferHandler(maxFPS: 15) { frame in
                CVPixelBufferLockBaseAddress(frame.buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(frame.buffer, .readOnly) }
                guard let first = CVPixelBufferGetBaseAddress(frame.buffer) else { return }
                shades.push(Float(first.load(as: UInt8.self)) / 255)
            }
        } else {
            renderer.setPreviewFrameHandler { image in
                guard let data = image.dataProvider?.data as Data?, let first = data.first else { return }
                shades.push(Float(first) / 255)
            }
        }
        let rect = NSRect(x: 340, y: 100, width: 100, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let view = SwiftalMetalView(frame: rect, renderer: renderer)
        window.contentView = view
        window.orderFrontRegardless()
        func show(_ shade: Float, width: Float = 100) {
            view.submit(scene: RenderScene(viewport: Size2D(width: width, height: 60), scale: 2,
                                           clearColor: ColorRGBA(r: shade, g: shade, b: shade, a: 1)))
            CATransaction.flush()
        }
        show(0)
        let began = runMainLoop { shades.generation > 0 }
        show(1)
        if endsEmpty {
            runMainLoop(for: 0.02)
            show(0.5, width: 0)
            runMainLoop(for: 0.1)
        }
        let arrived = endsEmpty || runMainLoop { shades.snapshotNormalized().values.last == 1 }
        // The delay before a frame changes whenever a tick draws or tries to.
        let rest = Task.detached(executorPreference: core.taskExecutor) {
            try await Task.sleep(for: .milliseconds(100))
            let before = (await core.currentTiming().schedulingDelayUS, shades.generation)
            try await Task.sleep(for: .milliseconds(150))
            return (await core.currentTiming().schedulingDelayUS, shades.generation) == before
        }
        usleep(300_000)
        window.orderOut(nil)
        window.contentView = nil
        runMainLoop(for: 0.05)
        #expect(began && arrived)
        #expect(try await rest.value)
    }

    /// The main thread never suspends while the window is open, as in `displayDriverSurvivesMainActorStall`.
    @MainActor @Test func aRestingViewGivesMemoryBack() async throws {
        await startApplication()
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let rect = NSRect(x: 460, y: 100, width: 100, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let view = SwiftalMetalView(frame: rect, renderer: renderer), layer = try #require(view.layer as? CAMetalLayer)
        view.frameRatePolicy = .capped(60)
        window.contentView = view
        window.orderFrontRegardless()
        func show(_ shade: Float, motion: Bool = false) {
            var panel = RenderPrimitive(frame: .init(width: 100, height: 60), kind: .glassPanel, param0: 1)
            panel.glassProfile = .macOSRegular
            var scene = motion ? motionScene : RenderScene(viewport: Size2D(width: 100, height: 60), scale: 2)
            scene.clearColor = ColorRGBA(r: shade, g: shade, b: shade, a: 1)
            scene.primitives.append(panel)
            view.submit(scene: scene)
            CATransaction.flush()
        }
        func state() -> (frames: UInt64, textures: Int, size: CGSize) {
            let answer = GPUNumericStream(initial: "", maxSlots: 40)
            Task.detached(executorPreference: core.taskExecutor) {
                let frames = await core.currentMetrics().frameCounter
                answer.set("\(frames) \(await core.resources()?.intermediateTextureBytes ?? -1)")
            }
            usleep(50_000)
            let numbers = answer.currentText.split(separator: " ").compactMap { Int($0) }
            return (UInt64(numbers.first ?? 0), numbers.last ?? -1, layer.drawableSize)
        }
        let scale = window.backingScaleFactor, small = CGSize(width: 1, height: 1)
        show(0)
        let drawn = runMainLoop(until: core) { $0.geometryBufferBytes > 0 }
        usleep(300_000)
        let first = state()
        usleep(1_100_000)
        let rested = state()
        show(1)
        usleep(200_000)
        let second = state()
        usleep(1_200_000)
        let restedAgain = state()
        view.setFrameSize(NSSize(width: 120, height: 70))
        CATransaction.flush()
        usleep(200_000)
        let resized = state()
        // The rest that began before the motion must not end in the middle of it.
        show(0, motion: true)
        usleep(300_000)
        let began = Task.detached(executorPreference: core.taskExecutor) { await self.backdrops(core) }
        usleep(1_200_000)
        let moving = state()
        let kept = Task.detached(executorPreference: core.taskExecutor) { await self.backdrops(core) }
        usleep(50_000)
        window.contentView = nil
        CATransaction.flush()
        usleep(50_000)
        let gone = state()
        window.orderOut(nil)
        runMainLoop(for: 0.05)

        try #require(drawn)
        let full = CGSize(width: 100 * scale, height: 60 * scale)
        #expect(first.size == full && first.textures > 0)
        #expect(rested.size == small && rested.textures == 0 && rested.frames == first.frames)
        #expect(second.size == full && second.textures > 0 && second.frames == first.frames + 1)
        #expect(restedAgain.size == small && restedAgain.textures == 0 && restedAgain.frames == second.frames)
        #expect(resized.size == CGSize(width: 120 * scale, height: 70 * scale) && resized.textures > 0)
        #expect(moving.size == resized.size && moving.textures > 0 && moving.frames > resized.frames + 20)
        #expect(gone.size == small && gone.textures == 0)
        let (old, new) = await (began.value.textures, kept.value.textures)
        // Slow frames can use a second and a third set of buffers later, so those start without a texture.
        #expect(old.contains { !$0.isEmpty })
        #expect(zip(old, new).allSatisfy { old, new in old.allSatisfy { texture in new.contains { $0 === texture } } })
    }

    /// Holds the textures, so a new one cannot get the address of an old one.
    private struct Backdrops: @unchecked Sendable {
        let textures: [[any MTLTexture]]
    }

    /// Each glass panel but the last one swaps the first two.
    private func backdrops(_ core: isolated RenderCore) -> Backdrops {
        Backdrops(textures: core.frames.map { [$0.intermediate, $0.backdrop, $0.glassLevels?.texture].compactMap { $0 } })
    }

    /// The main thread never suspends while the window is open, as in `displayDriverSurvivesMainActorStall`.
    @MainActor @Test func streamsDrawWithoutTheMainThreadAndOnlyWhenTheyChange() async throws {
        await startApplication()
        let stream = GPURingStream(capacity: 8), number = GPUNumericStream(initial: "0", maxSlots: 4)
        stream.push(contentsOf: [0, 1])
        let renderer = try MetalBackgroundRenderer()
        let core = renderer.core, executor = renderer.core.taskExecutor
        let rect = NSRect(x: 220, y: 100, width: 100, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let view = SwiftalMetalView(frame: rect, renderer: renderer)
        window.contentView = view
        window.orderFrontRegardless()
        renderer.registerStream(stream)
        renderer.registerNumericStream(number)
        let box = Rect2D(width: 100, height: 60)
        view.submit(scene: RenderScene(viewport: box.size, scale: 2, primitives: [
            .init(frame: box, kind: .sparklineSlot, fill: .white, param0: 2, streamID: stream.id)
        ]))
        CATransaction.flush()
        let drawn = runMainLoop(until: core) { $0.streamBufferBytes > 0 }
        /// Calls `write` on the shared pool and counts the frames from its start until all is quiet again.
        func frames(_ write: @escaping @Sendable () async throws -> Void) -> Task<UInt64, any Error> {
            Task.detached(executorPreference: executor) {
                try await Task.sleep(for: .milliseconds(150))
                let before = await core.currentMetrics().frameCounter
                try await Task.detached { try await write() }.value
                try await Task.sleep(for: .milliseconds(150))
                return await core.currentMetrics().frameCounter - before
            }
        }
        let idle = frames { try await Task.sleep(for: .milliseconds(100)) }
        usleep(450_000)
        let single = frames { stream.push(0.5) }
        usleep(400_000)
        let text = frames { number.set("1") }
        usleep(400_000)
        let sameText = frames { number.set("1") }
        usleep(400_000)
        let many = frames {
            for i in 0..<200 {
                stream.push(Float(i % 10) / 10)
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        usleep(800_000)
        renderer.unregisterStream(stream)
        usleep(100_000)
        let unregistered = frames { stream.push(0.5) }
        usleep(400_000)
        window.orderOut(nil)
        window.contentView = nil
        runMainLoop(for: 0.05)

        try #require(drawn)
        #expect(try await idle.value == 0)
        #expect(try await single.value == 1)
        #expect(try await text.value == 1)
        #expect(try await sameText.value == 0)
        let count = try await many.value
        print("[SwiftalMetalTests] 200 writes while the main thread sleeps: \(count) frames")
        #expect(count >= 8)
        #expect(try await unregistered.value == 0)
    }

    @Test func scrollingSlotsShareImmutableGeometryUntilWrite() throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let atlas = GlyphAtlas(), first = FrameBuffers(), next = FrameBuffers()
        var scene = motionScene
        scene.scrollViewport = Rect2D(origin: .zero, size: scene.viewport)
        scene.scrollContentHeight = scene.viewport.height * 3
        _ = try first.prepare(scene, serial: 1, spaceCount: 1, device: context.device, atlas: atlas)
        let shared = try next.prepare(scene, serial: 1, spaceCount: 1, device: context.device, atlas: atlas, sharing: first)
        #expect(!shared.rebuilt)
        #expect(first.glyphs === next.glyphs && first.shapes === next.shapes)
        scene.textRuns[0].text = "Replaced"
        _ = try first.prepare(scene, serial: 2, spaceCount: 1, device: context.device, atlas: atlas)
        #expect(first.glyphs !== next.glyphs && first.shapes !== next.shapes)
        #expect(next.serial == 1)
    }
}

// MARK: - 0.6.1 Cyberpsychosis VFX

extension SwiftalMetalTests {
    private static let vfxKinds: [GPUProceduralEffect] = [.arc, .ember, .shockwave, .jitterOutline]

    private func vfxScene(_ descriptor: GPUEffectDescriptor) -> RenderScene {
        RenderScene(viewport: .init(width: 120, height: 80), scale: 2, clearColor: .clear, primitives: [
            RenderPrimitive(frame: .init(x: 12, y: 10, width: 96, height: 60), kind: .roundedRect,
                            fill: .cyan, effect: descriptor)
        ])
    }

    private func bytes(_ image: CGImage) -> Data { image.dataProvider!.data! as Data }

    @Test func vfxStridesPackingAndCodableCompatibility() throws {
        #expect(MemoryLayout<Instance>.stride == 128)
        #expect(MemoryLayout<MetalBackgroundRenderer.Uniforms>.stride == 64)
        #expect(MemoryLayout<GlyphQuad>.stride == 80)
        #expect(MemoryLayout<MetalBackgroundRenderer.CRTControls>.stride == 64)
        #expect(try SwiftalMetalContext.shared().shaders.usedPrecompiledLibrary)

        #expect(GPUProceduralEffect.pulse.rawValue == 5)
        #expect(Self.vfxKinds.map(\.rawValue) == [6, 7, 8, 9])
        #expect(CRTTransitionKind.impact.rawValue == 3)

        let vfx = GPUEffectDescriptor(kind: .arc, parameters: .init(-30, 0, 30, 4), seed: 0x1_2345,
                                      secondaryColor: .magenta, glow: 6, intensity: 1.5,
                                      staticUnderReduceMotion: true)
        let packed = Instance(RenderPrimitive(frame: .init(width: 80, height: 40), kind: .roundedRect,
                                              fill: .cyan, effect: vfx))
        #expect(packed.info.y == 7)
        #expect(packed.info.z == 0x2345 | 192 << 16 | 1 << 24)
        #expect(packed.border == ColorRGBA.magenta.simd)
        #expect(packed.style.z == 6)
        #expect(packed.params == vfx.parameters)

        // Pre-0.6.1 kinds keep the full seed and their own border and glow.
        let legacy = Instance(RenderPrimitive(frame: .init(width: 80, height: 40), kind: .roundedRect,
                                              fill: .cyan, borderColor: .yellow, glowRadius: 2,
                                              effect: .init(kind: .sparks, seed: 70_000, secondaryColor: .magenta, glow: 9)))
        #expect(legacy.info.z == 70_000)
        #expect(legacy.border == ColorRGBA.yellow.simd)
        #expect(legacy.style.z == 2)

        // A 0.6.0 payload decodes with VFX defaults, and new fields round-trip.
        let old = #"{"kind":4,"parameters":[1,2,3,4],"speed":2,"phase":0.25,"seed":9,"startTime":1.5,"duration":0}"#
        let decoded = try JSONDecoder().decode(GPUEffectDescriptor.self, from: Data(old.utf8))
        #expect(decoded == GPUEffectDescriptor(kind: .sparks, parameters: .init(1, 2, 3, 4), speed: 2,
                                               phase: 0.25, seed: 9, startTime: 1.5))
        #expect(decoded.secondaryColor == .clear && decoded.glow == 0 && decoded.intensity == 1)
        #expect(!decoded.staticUnderReduceMotion)
        let trip = try JSONDecoder().decode(GPUEffectDescriptor.self, from: JSONEncoder().encode(vfx))
        #expect(trip == vfx)
    }

    @Test(arguments: [GPUProceduralEffect.arc, .ember, .shockwave, .jitterOutline])
    func additiveVFXAnimateOnGPUWithoutLayout(_ kind: GPUProceduralEffect) async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = vfxScene(.init(kind: kind, seed: 37, secondaryColor: .danger, glow: 4))
        func frame(_ t: Double) async throws -> Pixels { Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: t)) }
        let clocks = [0.1, 0.35, 0.6]
        var frames = [Data]()
        for t in clocks { frames.append(bytes(try await renderer.renderOffscreen(scene: scene, animationClock: t))) }
        #expect(Set(frames).count == clocks.count)
        #expect(try await bytes(renderer.renderOffscreen(scene: scene, animationClock: 0.35)) == frames[1])
        for t in clocks { #expect(try await frame(t).lit(0..<240, 0..<160) > 20) }

        let live = try MetalBackgroundRenderer()
        live.submit(scene: scene)
        #expect(live.isAnimating)
        for i in 0..<6 {
            let metrics = try await live.measureSubmittedFrame(animationClock: 0.1 + Double(i) / 30)
            #expect(metrics.animatedPrimitiveCount == 1)
        }
        // One scene build, then pure GPU frames: zero layout passes while the effect moves.
        #expect(await live.metrics.layoutDrivenFrames == 1)
        #expect(await live.metrics.gpuOnlyFrames == 5)
    }

    @Test func arcCoreSaturatesToWhiteAndReduceMotionFreezes() async throws {
        let renderer = try MetalBackgroundRenderer()
        let hot = Pixels(try await renderer.renderOffscreen(scene: vfxScene(.init(kind: .arc, seed: 5,
                                                                              secondaryColor: .danger)),
                                                      animationClock: 0.2))
        var whiteHot = 0
        for y in 0..<160 {
            for x in 0..<240 {
                let p = hot.rgba(x, y)
                if p >> 8 == 0xFFFFFF && p & 255 < 255 { whiteHot += 1 }
            }
        }
        // Pure-white RGB above its alpha proves the min(rgb, alpha) clamp is bypassed.
        #expect(whiteHot > 10)

        for kind in Self.vfxKinds {
            let frozen = vfxScene(.init(kind: kind, phase: 0.3, seed: 11, secondaryColor: .danger,
                                        staticUnderReduceMotion: true))
            let a = try await bytes(renderer.renderOffscreen(scene: frozen, animationClock: 0.1))
            #expect(try await bytes(renderer.renderOffscreen(scene: frozen, animationClock: 7.9)) == a)
            #expect(Pixels(try await renderer.renderOffscreen(scene: frozen, animationClock: 0.1)).lit(0..<240, 0..<160) > 20)
            let idle = try MetalBackgroundRenderer()
            idle.submit(scene: frozen)
            #expect(!idle.isAnimating)
            #expect(try await idle.measureSubmittedFrame().animatedPrimitiveCount == 0)
        }
    }

    @Test func oneShotShockwaveFadesToBlank() async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = vfxScene(.init(kind: .shockwave, seed: 3, startTime: 300.5, duration: 0.5,
                                   secondaryColor: .danger))
        func ink(_ t: Double) async throws -> Int {
            Pixels(try await renderer.renderOffscreen(scene: scene, animationClock: t)).lit(0..<240, 0..<160)
        }
        func blank(_ t: Double) async throws -> Bool {
            try await bytes(renderer.renderOffscreen(scene: scene, animationClock: t)).allSatisfy { $0 == 0 }
        }
        #expect(try await blank(300.4))
        #expect(try await ink(300.55) > 20)
        #expect(try await !blank(300.9))
        #expect(try await bytes(renderer.renderOffscreen(scene: scene, animationClock: 300.6))
                != bytes(await renderer.renderOffscreen(scene: scene, animationClock: 300.8)))
        #expect(try await blank(301.01))
        #expect(try await blank(420))
    }

    @Test func cyberpsychosisScreenEffectsRespectReduceMotion() async throws {
        let renderer = try MetalBackgroundRenderer()
        let size = Size2D(width: 200, height: 120)
        let scene = RenderScene(viewport: size, scale: 1, clearColor: ColorRGBA(hex: 0x404040), primitives: [
            .init(frame: .init(x: 60, y: 40, width: 20, height: 40), kind: .roundedRect, fill: .white)
        ])
        func render(_ effect: CRTScreenEffect) async throws -> Pixels {
            Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: effect))
        }
        func row(_ p: Pixels, _ y: Int) -> [UInt32] { (0..<200).map { p.rgba($0, y) } }
        let base = try await render(.init(curvature: 0))

        // Fury: rim only, heartbeat animates, Reduce Motion holds a constant tint.
        let peak: Float = 0.08 / 0.6015625, trough: Float = 0.6 / 0.6015625
        let furyPeak = try await render(.init(curvature: 0, time: peak, strain: 1, furyVignette: 1))
        let furyTrough = try await render(.init(curvature: 0, time: trough, strain: 1, furyVignette: 1))
        #expect(furyPeak.rgba(100, 60) == base.rgba(100, 60))
        #expect(furyPeak.rgba(1, 60) != base.rgba(1, 60))
        #expect(furyPeak.rgba(1, 60) != furyTrough.rgba(1, 60))
        let stillPeak = try await render(.init(curvature: 0, time: peak, strain: 1, furyVignette: 1, reduceMotion: true))
        let stillTrough = try await render(.init(curvature: 0, time: trough, strain: 1, furyVignette: 1, reduceMotion: true))
        #expect(stillPeak.rgba(1, 60) == stillTrough.rgba(1, 60))
        #expect(stillPeak.rgba(1, 60) != base.rgba(1, 60))

        // Blackwall: strictly the top/bottom 2.5% rim, crawling unless Reduce Motion.
        let wall = try await render(.init(curvature: 0, blackwall: 1))
        #expect(row(wall, 1) != row(base, 1) && row(wall, 118) != row(base, 118))
        for y in 4..<116 { #expect(row(wall, y) == row(base, y)) }
        let crawled = try await render(.init(curvature: 0, time: 0.5, blackwall: 1))
        #expect(row(crawled, 1) != row(wall, 1))
        let frozenA = try await render(.init(curvature: 0, blackwall: 1, reduceMotion: true))
        let frozenB = try await render(.init(curvature: 0, time: 0.5, blackwall: 1, reduceMotion: true))
        #expect(row(frozenA, 1) == row(frozenB, 1) && row(frozenA, 1) != row(base, 1))

        // Sandevistan: a spatial trail to the right of the bar, disabled by Reduce Motion.
        let trail = try await render(.init(curvature: 0, sandevistan: 1))
        #expect(trail.rgba(84, 60) != base.rgba(84, 60))
        #expect(trail.rgba(30, 60) == base.rgba(30, 60))
        let calm = try await render(.init(curvature: 0, sandevistan: 1, reduceMotion: true))
        for y in stride(from: 0, to: 120, by: 7) { #expect(row(calm, y) == row(base, y)) }
    }

    @Test func tearRectConfinesShearToItsRegion() async throws {
        let renderer = try MetalBackgroundRenderer()
        let scene = RenderScene(viewport: .init(width: 512, height: 180), scale: 1, clearColor: .clear, primitives: [
            .init(frame: .init(x: 122, y: 0, width: 12, height: 180), kind: .roundedRect, fill: .white),
            .init(frame: .init(x: 378, y: 0, width: 12, height: 180), kind: .roundedRect, fill: .white)
        ])
        func edges(_ effect: CRTScreenEffect, _ xs: Range<Int>) async throws -> [Int] {
            let pixels = Pixels(try await renderer.renderOffscreen(scene: scene, screenEffect: effect))
            return (30..<150).map { y in xs.first { pixels.rgba($0, y) & 255 > 127 } ?? -1 }
        }
        func spread(_ e: [Int]) -> Int { e.max()! - e.min()! }
        let left = SIMD4<Float>(0.05, 0.1, 0.45, 0.9)
        var global = CRTScreenEffect.cyberpunkCRT(glitch: 1, time: 0.23)
        global.curvature = 0
        #expect(spread(try await edges(global, 330..<440)) > 8)
        global.tearRect = left
        let inside = try await edges(global, 70..<180), outside = try await edges(global, 330..<440)
        #expect(spread(inside) > 8)
        #expect(spread(outside) <= 2)
        global.reduceMotion = true
        #expect(spread(try await edges(global, 70..<180)) <= 2)
    }

    @Test func impactTransitionIsSingleSoftFlash() async throws {
        let renderer = try MetalBackgroundRenderer()
        let box = Rect2D(width: 80, height: 60)
        let scene = RenderScene(viewport: box.size, scale: 1, clearColor: .clear, primitives: [
            .init(frame: box, kind: .roundedRect, fill: ColorRGBA(hex: 0x305070))
        ])
        let impact = CRTTransition(kind: .impact, timeline: .init(startTime: 255.75, duration: 0.25))
        func center(_ t: Double, _ transition: CRTTransition? = impact) async throws -> UInt32 {
            Pixels(try await renderer.renderOffscreen(scene: scene, transition: transition, animationClock: 255.75 + t)).rgba(40, 30)
        }
        let plain = try await center(0, nil)
        let peak = try await center(0.125), shoulder = try await center(0.05)
        func red(_ p: UInt32) -> Int { Int(p >> 24) }
        #expect(red(peak) > red(shoulder) && red(shoulder) > red(plain))
        // Peak gain 0.28 on an opaque fill: 0x30 + 0.28 * 255 ≈ 119.
        #expect((115...123).contains(red(peak)))
        #expect(peak & 255 == 255)
        #expect(try await center(0.3) == plain)
        renderer.submit(scene: scene)
        let baseline = try await renderer.measureSubmittedFrame()
        renderer.playCRTTransition(impact)
        #expect(try await renderer.measureSubmittedFrame(animationClock: 255.8).drawCallCount == baseline.drawCallCount)
    }
}

@Test func colorGlyphPageUpgradeAndStyledCacheIdentity() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let atlas = GlyphAtlas()
    let frame = Rect2D(x: 0, y: 0, width: 220, height: 48)
    var label = TextRun(text: "Hello", frame: frame)
    _ = try atlas.prepare([label], scale: 2, device: device)
    let gray = try #require(atlas.page)
    #expect(gray.texture.pixelFormat == .r8Unorm)
    label.spans = Markdown("**Hello**").spans
    let styled = try atlas.prepare([label], scale: 2, device: device)
    #expect(styled.changed && atlas.shapeMissCount == 2)

    let emoji = TextRun(text: "👩🏽‍💻", frame: frame)
    let mixed = try atlas.prepare([label, emoji], scale: 2, device: device)
    let color = try #require(atlas.page)
    #expect(color !== gray && color.texture.pixelFormat == .rgba8Unorm)
    #expect(mixed.runEnds == [5, 6])
    #expect(mixed.quads.map(\.intrinsicColor) == [0, 0, 0, 0, 0, 1])
    let extended = try atlas.prepare([label, emoji, TextRun(text: "新", frame: frame)], scale: 2, device: device)
    #expect(atlas.page !== color)
    #expect(extended.quads[5].uv == mixed.quads[5].uv)
    #expect(extended.runEnds == [5, 6, 7])

    // Plain text on a new page needs one channel only.
    atlas.release()
    _ = try atlas.prepare([label], scale: 2, device: device)
    #expect(atlas.page?.texture.pixelFormat == .r8Unorm)
}
