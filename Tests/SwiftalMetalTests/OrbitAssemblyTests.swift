import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct OrbitAssemblyTests {
    @Test func convergenceUsesTheHoldClockWithLongQuietIntervals() throws {
        var c = ParticleAttraction.Convergence(offsets: [[1,2],[3,4]], radius: 10, length: 100)
        let starts = [3.6, 29.6, 45.6, 73.6, 91.6, 112.6, 135.6]
        for (i,t) in starts.enumerated() {
            #expect(c.event(at: t - 0.01) == nil)
            let active = try #require(c.event(at: t + 1.32))
            #expect(abs(active.age - 1.32) < 0.001)
            #expect(active.offset == c.offsets[i % 2])
            #expect(active.spin == (i.isMultiple(of: 2) ? 1 : -1))
            #expect(c.event(at: t + 1.61) == nil)
        }
        #expect(c.event(at: .infinity) == nil)
        #expect(c.event(at: .nan) == nil)
        c.radius = .nan
        #expect(c.event(at: 4) == nil)
        c.radius = 8
        c.offsets = []
        #expect(c.event(at: 4) == nil)
    }

    @Test func stationaryLightRepeatsOnTheHoldClockWithoutJoiningAConvergence() throws {
        let sites: [SIMD2<Float>] = [[24,-19],[-32,-4],[27,8],[-14,6]]
        var glow = ParticleAttraction.Afterglow(offsets: sites, length: 75)
        let cluster = ParticleAttraction.Convergence(offsets: [.zero], radius: 30, length: 80)
        #expect(glow.sample(at: 0) == nil)
        let first = try #require(glow.sample(at: 1.42))
        #expect(first.offset == sites[0] && abs(first.age - 1.2) < 0.001)
        #expect(glow.sample(at: 3.5) == nil)
        #expect(glow.sample(at: 11.4)?.offset == sites[1])
        #expect(glow.sample(at: 133.42)?.offset == sites[1])
        #expect(glow.sample(at: 265.42)?.offset == sites[2])
        let overlaps = (0..<5280).contains { i in
            let t = Double(i)/10
            return glow.sample(at: t) != nil && cluster.event(at: t) != nil
        }
        #expect(!overlaps)
        #expect(glow.sample(at: .infinity) == nil)
        #expect(glow.sample(at: .nan) == nil)
        glow.offsets = []
        #expect(glow.sample(at: 1.42) == nil)
        glow.offsets = [[0,.nan]]
        #expect(glow.sample(at: 1.42) == nil)
        glow.offsets = sites
        glow.length = -1
        #expect(glow.sample(at: 1.42) == nil)
    }

    private func stage() async -> RenderScene {
        let view = Viewport3D(id: "stage", depthBuffer: .enabled) {
            Scene3D(id: "letters") { _ in
                var mesh = Mesh3D.box(center: [100, 100, 0], size: [120, 120, 4],
                                      color: ColorRGBA(hex: 0xff0000), emissive: 1)
                for i in mesh.vertices.indices { mesh.vertices[i].isUnlit = true }
                var ink = ReliefInk(pattern: .counterflow, center: [100, 100], unit: 6,
                                    amount: 1, animated: true)
                ink.glyphOverlay = true
                mesh.reliefInk = ink
                return mesh
            }
        }
        var scene = await SwiftalEngine(root: view, viewport: .init(width: 200, height: 200), scale: 1).buildScene()
        scene.clearColor = .clear
        // A solid green cube face in the band above the red glyphs makes
        // incorrect compositing observable independently of the mesh shading.
        scene.primitives = [
            RenderPrimitive(frame: .init(x: 0, y: 0, width: 200, height: 200), kind: .roundedRect,
                            fill: ColorRGBA(hex: 0x0000ff), zIndex: -1),
            RenderPrimitive(frame: .init(x: 90, y: 90, width: 20, height: 20), kind: .roundedRect,
                            fill: ColorRGBA(hex: 0x00ff00), zIndex: 1)
        ]
        return scene
    }

    @Test func glassAndExposureAreOptInAndStopOnCommitOrReducedMotion() async throws {
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        var fixture = await stage()
        fixture.meshes3D[0].mesh.reliefInk = .anchoredGlyphs(center: [100,100], unit: 6)
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 12, strength: 1, pulseStart: 0)
        flow.foregroundMeshID = "letters"
        flow.focalDiameter = 17
        flow.playback = .orbit(commit: nil, release: nil)
        flow.orbitLight = .init(ambient: .init(hex: 0xff0033), emission: .init(hex: 0x00caff))
        let peak = ParticleAttraction.absorptionDuration + 4.92
        func image(_ field: ParticleAttraction, time: Double = ParticleAttraction.absorptionDuration + 4.92, reduce: Bool = false) async throws -> Data {
            var scene = fixture
            scene.particleAttraction = field
            var fx = CRTScreenEffect.off
            fx.reduceMotion = reduce
            let frame = try await renderer.renderOffscreen(scene: scene, screenEffect: fx, animationClock: time)
            return try #require(frame.dataProvider?.data) as Data
        }
        let ordinary = try await image(flow, time: peak)
        let accessible = try await image(flow, reduce: true)
        flow.orbitLight?.prism = .init(side: 12, axis: .zero, orientation: [0,0,0,1], rate: 0.2, focalDistance: 54)
        #expect(try await image(flow) == ordinary)
        flow.orbitLight?.prism?.axis = [1,2,3]
        let glass = try await image(flow)
        #expect(glass != ordinary)
        let dormant = try await image(flow, time: peak - 2)
        flow.convergence = .init(offsets: [.zero], radius: 27, length: 96)
        #expect(try await image(flow) != glass)
        #expect(try await image(flow, time: peak - 2) == dormant)
        #expect(try await image(flow, reduce: true) == accessible)
        flow.afterglow = .init(offsets: [[34, -20]], length: 64)
        let hold = ParticleAttraction.absorptionDuration + 1.42
        let bright = try await image(flow, time: hold)
        let reduced = try await image(flow, time: hold, reduce: true)
        var plain = flow
        plain.afterglow = nil
        #expect(try await image(plain, time: hold) != bright)
        #expect(try await image(plain, time: hold, reduce: true) == reduced)
        flow.playback = .orbit(commit: hold - 0.05, release: hold + 2)
        plain.playback = flow.playback
        #expect(try await image(plain, time: hold) == image(flow, time: hold))
        flow.playback = .orbit(commit: peak - 0.1, release: peak + 2)
        let leaving = try await image(flow)
        flow.convergence = nil
        #expect(try await image(flow) == leaving)
    }

    @Test func plasmaCollectsBeforeBothLayersLeaveTheSamePoint() async throws {
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        var fixture = await stage()
        fixture.meshes3D[0].mesh.reliefInk = .anchoredGlyphs(center: [100,100], unit: 6)
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 45, strength: 1, pulseStart: 0)
        flow.foregroundMeshID = "letters"
        flow.focalDiameter = 20
        flow.playback = .orbit(commit: nil, release: nil)
        flow.timing.absorption = 8
        func sample(_ t: Double, _ plasma: Bool = true, reduce: Bool = false) async throws -> [UInt32] {
            var scene = fixture
            scene.particleAttraction = flow
            scene.particleAttraction?.plasmaFormation = plasma
            var effect = CRTScreenEffect.off
            effect.reduceMotion = reduce
            let image = try await renderer.renderOffscreen(scene: scene, screenEffect: effect, animationClock: t)
            let data = try #require(image.dataProvider?.data) as Data
            try #require(image.bytesPerRow == 4 * image.width)
            return data.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        }
        func distanceSquared(_ i: Int) -> Int {
            let x = i % 200 - 100, y = i / 200 - 100
            return x*x + y*y
        }
        let initial = try await sample(0)
        #expect(try await initial.elementsEqual(sample(0, false)))
        let compressed = try await sample(6.4)
        let core = compressed.indices.filter { compressed[$0] != 0 }
        #expect(core.count > 50 && core.allSatisfy { distanceSquared($0) < 29*29 })
        #expect(compressed[20100] >> 24 > 200)
        #expect(core.allSatisfy { (compressed[$0] & 255) >= ((compressed[$0] >> 16) & 255) })
        let opening = try await sample(6.91)
        // Wait until the blue core has relinquished the center. During its
        // overlap even a landed texel can still carry blue light.
        let growing = try await sample(7.38)
        let seated = try await sample(7.94)
        let held = try await sample(8)
        let spots = held.indices.filter { held[$0] == 0xffff0000 || held[$0] == 0xff00ff00 }
        let inFlight = opening.indices.filter { distanceSquared($0) > 24*24 && opening[$0] != 0 && held[$0] == 0 }
        #expect(!inFlight.isEmpty)
        for pigment: UInt32 in [0xff00ff00, 0xffff0000] {
            let targets = spots.filter { held[$0] == pigment }
            let landed = targets.filter { growing[$0] == pigment }
            #expect(!landed.isEmpty)
            #expect(landed.count < targets.count)
            #expect(targets.filter { seated[$0] == pigment }.count > landed.count)
        }
        #expect(try await held.elementsEqual(sample(8, false)))
        #expect(try await sample(6.4, reduce: true).elementsEqual(sample(6.4, false, reduce: true)))
    }

    @Test func prismMaskIsIndependentOfSceneLightingAndKeepsTheGlyphCutout() async throws {
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        var fixture = await stage()
        fixture.meshes3D[0].mesh.reliefInk = .anchoredGlyphs(center: [100,100], unit: 6, animated: false)
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 12, strength: 1, pulseStart: 0)
        flow.foregroundMeshID = "letters"
        flow.focalDiameter = 12
        flow.playback = .orbit(commit: nil, release: nil)
        flow.orbitLight = .init(ambient: .init(hex: 0xff0000), emission: .init(hex: 0x00caff))
        func image() async throws -> Data {
            fixture.particleAttraction = flow
            let frame = try await renderer.renderOffscreen(scene: fixture, animationClock: 23.25)
            return try #require(frame.dataProvider?.data) as Data
        }
        let unlit = try await image()
        flow.orbitLight?.prism = .init(side: 10, axis: [1,2,3], orientation: [0,0,0,1], rate: 0.2, focalDistance: 45)
        let exposed = try await image()
        var mesh = fixture.meshes3D[0].mesh
        for i in mesh.vertices.indices { mesh.vertices[i].receivesPrismLight = false }
        #expect(mesh.vertices.allSatisfy { $0.isUnlit && !$0.receivesPrismLight })
        var vertex = mesh.vertices[0]
        vertex.isUnlit = false
        #expect(!vertex.receivesPrismLight && !vertex.isUnlit)
        vertex.receivesPrismLight = true
        #expect(vertex.receivesPrismLight && !vertex.isUnlit)
        fixture.meshes3D[0].mesh = mesh
        let masked = try await image()
        let band = stride(from: 4*200*40, to: 4*200*70, by: 4)
        #expect(band.contains { exposed[$0] > unlit[$0] })
        #expect(band.allSatisfy { masked[$0] == unlit[$0] && masked[$0+3] == exposed[$0+3] })
    }

    @Test func orbitSeparatesTheScreenFromTheOverlayAndFollowingBand() async throws {
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        let scene = await stage()
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 12, strength: 1, pulseStart: 0)
        flow.focalDiameter = 20
        flow.foregroundMeshID = "letters"
        flow.playback = .orbit(commit: nil, release: nil)
        func pixels(_ source: RenderScene, _ field: ParticleAttraction?, _ time: Double) async throws -> [UInt32] {
            var frame = source
            frame.particleAttraction = field
            let image = try await renderer.renderOffscreen(scene: frame, animationClock: time)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                (0..<image.height).flatMap { y in
                    let row = UnsafeRawPointer(bytes + y * image.bytesPerRow)
                    return (0..<image.width).map { row.loadUnaligned(fromByteOffset: 4 * $0, as: UInt32.self) }
                }
            }
        }

        var screen = scene
        screen.meshes3D.removeAll()
        screen.primitives.removeLast()
        let background = try await pixels(screen, nil, 0)
        let initial = try await pixels(scene, flow, 0)
        #expect(initial.elementsEqual(background))
        let splitting = try await pixels(scene, flow, 2)
        #expect(splitting.contains { $0 >> 24 < 250 })
        #expect(splitting.contains(0xff0000ff))

        // The mesh is stationary during assembly. Landed strokes occupy
        // their final coordinates, with no cube or miniature of the mesh.
        let firstWave = try await pixels(scene, flow, 13)
        let secondWave = try await pixels(scene, flow, 17)
        let settled = try await pixels(scene, flow, 21)
        let strokes = settled.indices.filter { settled[$0] == 0xffff0000 }
        let early = strokes.filter { firstWave[$0] == settled[$0] }
        let later = strokes.filter { secondWave[$0] == settled[$0] }
        #expect(!early.isEmpty && early.count < later.count && later.count < strokes.count)
        #expect(!settled.contains(0xff00ff00))
        let held = try await pixels(scene, flow, 24)
        let plate = held.indices.filter { (55..<145).contains($0 % 200) && (55..<145).contains($0 / 200) }
        #expect(plate.contains { held[$0] == 0xffff0000 })
        #expect(plate.contains { held[$0] == 0 })
        #expect(held[100 * 200 + 100] == 0xff00ff00)
        #expect(!held.contains(0xff0000ff))

        flow.playback = .burst
        var ordinary = flow
        ordinary.foregroundMeshID = nil
        let expanding = try await pixels(scene, flow, 0.7)
        let reference = try await pixels(scene, ordinary, 0.7)
        #expect(expanding.elementsEqual(reference))
        let landed = try await pixels(scene, flow, 4)
        let destination = try await pixels(scene, nil, 4)
        #expect(landed.elementsEqual(destination))
        flow.pulseStart = 263
        let deadline = 263 + ParticleAttraction.burstDuration
        #expect(!flow.isAnimating(at: deadline))
        let exact = try await pixels(scene, flow, deadline)
        let plain = try await pixels(scene, nil, deadline)
        #expect(exact.elementsEqual(plain))
    }
}

extension OrbitAssemblyTests {
    @Test func morphBatchesRespectTheOrbitForegroundBoundary() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        let point = ParticleCloud(points: [[0, 0]])
        func batch(_ color: ColorRGBA) -> ParticleMorph {
            var effect = ParticleMorph(from: point, to: point, startTime: 0)
            effect.color = color
            effect.accent = color
            effect.radius = 100
            return effect
        }
        let blue = batch(.init(hex: 0x0000ff)), green = batch(.init(hex: 0x00ff00))
        let canvas = Canvas { frame, out in
            out.particleMorph(blue, in: frame)
            out.particleMorph(green, in: .init(x: 90, y: 90, width: 20, height: 20))
        }
        let layers = await SwiftalEngine(root: canvas, viewport: .init(width: 200, height: 200), scale: 1).buildScene()
        var scene = await stage()
        scene.primitives = layers.primitives
        scene.particleMorphs = layers.particleMorphs
        try #require(scene.primitives.count == 2)
        scene.primitives[0].zIndex = -1
        scene.primitives[1].zIndex = 1
        scene.meshes3D[0].mesh.reliefInk = .anchoredGlyphs(center: [100, 100], unit: 6, animated: false)
        var flow = ParticleAttraction(center: .init(x: 100, y: 100), protectedRadius: 12, strength: 1, pulseStart: 0)
        flow.foregroundMeshID = "letters"
        flow.playback = .orbit(commit: nil, release: nil)
        scene.particleAttraction = flow

        func sample(_ time: Double) async throws -> [UInt32] {
            let image = try await renderer.renderOffscreen(scene: scene, animationClock: time)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                (0..<10000).map { i in
                    let p = bytes + (50 + i / 100) * image.bytesPerRow + 4 * (50 + i % 100)
                    return UnsafeRawPointer(p).loadUnaligned(as: UInt32.self)
                }
            }
        }
        let start = try await sample(0)
        #expect(start.allSatisfy { $0 == 0xff0000ff })
        let held = try await sample(24)
        #expect(held[5050] == 0xff00ff00)
        #expect(held.contains(0xffff0000) && held.contains(0))
        #expect(!held.contains(0xff0000ff))
        // The orbit pass magnifies the center. Check the exact source clip
        // without that pass, keeping the same depth and draw bands.
        scene.particleAttraction = nil
        let plain = try await sample(24)
        let greenPixels = plain.indices.filter { plain[$0] == 0xff00ff00 }
        #expect(greenPixels.count == 400)
        #expect(greenPixels.allSatisfy { (40..<60).contains($0 % 100) && (40..<60).contains($0 / 100) })
    }
}
