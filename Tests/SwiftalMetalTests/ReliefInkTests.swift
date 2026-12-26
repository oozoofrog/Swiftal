import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct ReliefInkTests {
    private let material = ReliefInk(pattern: .descending, center: [64, 64], unit: 8, amount: 1, animated: true)

    private func scene(_ ink: ReliefInk? = nil, weight: Float = 1) async -> RenderScene {
        let view = Viewport3D(id: "stage", depthBuffer: .enabled) {
            Scene3D(id: "plate") { _ in
                var mesh = Mesh3D.box(center: [64, 64, 0], size: [104, 104, 4],
                                      color: ColorRGBA(hex: 0x356699), emissive: weight)
                for i in mesh.vertices.indices { mesh.vertices[i].isUnlit = true }
                mesh.reliefInk = ink
                return mesh
            }
        }
        return await SwiftalEngine(root: view, viewport: .init(width: 128, height: 128), scale: 1).buildScene()
    }

    private func renderer() throws -> MetalBackgroundRenderer {
        try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
    }

    @Test func materialReachesMeshUniforms() async throws {
        let original = await scene()
        #expect(original.meshes3D.first?.mesh.reliefInk == nil)
        func uniforms(_ scene: RenderScene, reduced: Bool = false) throws -> MeshUniforms {
            let spaces = scene.resolveSpaces(scrollOffset: { _ in .zero }, transform: { $0.declared })
            let mesh = try #require(scene.resolveMeshes(spaces: spaces, spatial: { _, t in t },
                                                        camera: { $0.camera }).first)
            return MeshUniforms(mesh, reduceMotion: reduced)
        }
        #expect(try uniforms(original).inkMode == .zero)
        for (index, pattern) in ReliefInk.Pattern.allCases.enumerated() {
            var ink = material
            ink.pattern = pattern
            let values = try await uniforms(scene(ink))
            #expect(values.ink == [64, 64, 8, 1])
            #expect(values.inkMode == [Float(index + 1), 1, 0, 0])
            #expect(try await uniforms(scene(ink), reduced: true).inkMode.y == 0)
        }
        var invalid = material
        invalid.unit = .nan
        #expect(try await uniforms(scene(invalid)).inkMode == .zero)
    }

    @Test func particlesOnlyLeavesHolesAndRevealsObjectsBehindThePlate() async throws {
        let renderer = try renderer()
        var ink = material
        ink.particlesOnly = true
        let cutout = await scene(ink)
        let plateIndex = try #require(cutout.meshes3D.firstIndex { $0.id == "plate" })
        var back = cutout.meshes3D[plateIndex]
        back.id = "back"
        back.mesh.reliefInk = nil
        for i in back.mesh.vertices.indices {
            back.mesh.vertices[i].position.z -= 12
            back.mesh.vertices[i].color = [0, 1, 0, 1]
        }
        var layered = cutout
        layered.meshes3D.append(back)
        var bare = cutout
        bare.meshes3D = [back]
        func pixels(_ scene: RenderScene) async throws -> [UInt32] {
            let image = try await renderer.renderOffscreen(scene: scene, animationClock: 1)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                (0..<(96 * 96)).map { i in
                    let p = bytes + (16 + i / 96) * image.bytesPerRow + 4 * (16 + i % 96)
                    return UnsafeRawPointer(p).loadUnaligned(as: UInt32.self)
                }
            }
        }
        let drawn = try await pixels(layered)
        let background = try await pixels(bare)
        let holes = zip(drawn, background).filter { $0 == $1 }.count
        #expect(holes > 0 && holes < drawn.count)
        for i in layered.meshes3D[plateIndex].mesh.vertices.indices {
            layered.meshes3D[plateIndex].mesh.vertices[i].color.w = 0
        }
        let empty = try await pixels(layered)
        #expect(empty.elementsEqual(background))
    }

    @Test func glyphOverlayUsesOnlyTheNearestSurfaceAndPreservesUnmarkedPixels() async throws {
        let renderer = try renderer()
        var ink = material
        ink.glyphOverlay = true
        ink.pattern = .counterflow
        var plate = await scene(ink)
        plate.clearColor = ColorRGBA(hex: 0x334455)
        for i in plate.meshes3D[0].mesh.vertices.indices {
            let front = plate.meshes3D[0].mesh.vertices[i].normal.z > 0
            plate.meshes3D[0].mesh.vertices[i].color = front ? [1, 0, 0, 1] : [0, 1, 0, 1]
            plate.meshes3D[0].mesh.vertices[i].emissive = front ? 0.5 : 1
        }
        func draw(_ source: RenderScene, _ time: Double, reduced: Bool = false) async throws -> [UInt32] {
            let fx = CRTScreenEffect(enabled: false, reduceMotion: reduced)
            let image = try await renderer.renderOffscreen(scene: source, screenEffect: fx, animationClock: time)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                (0..<(96 * 96)).map { i in
                    let p = bytes + (16 + i / 96) * image.bytesPerRow + 4 * (16 + i % 96)
                    return UnsafeRawPointer(p).loadUnaligned(as: UInt32.self)
                }
            }
        }
        var bare = plate
        bare.meshes3D.removeAll()
        let background = try await draw(bare, 0)
        let marks = try await draw(plate, 0)
        #expect(marks.contains(0xffff0000) && marks.contains(background[0]))
        #expect(marks.allSatisfy { $0 == background[0] || $0 == 0xffff0000 })
        #expect(try await draw(plate, 0.25) != marks)
        #expect(try await draw(plate, 256) == marks)
        #expect(try await draw(plate, 0.25, reduced: true) == marks)
        for i in plate.meshes3D[0].mesh.vertices.indices where plate.meshes3D[0].mesh.vertices[i].normal.z > 0 {
            plate.meshes3D[0].mesh.vertices[i].color.w = 0
        }
        #expect(try await draw(plate, 0) == background)
        plate.meshes3D[0].mesh.indices.reverse()
        #expect(try await draw(plate, 0) == background)
    }

    @Test func requestsFramesOnlyForAnimatedVisibleInk() async throws {
        let renderer = try renderer()
        await renderer.submit(scene: scene())
        #expect(!renderer.isAnimating)
        await renderer.submit(scene: scene(material, weight: 0))
        #expect(!renderer.isAnimating)
        var ink = material
        ink.amount = 0
        await renderer.submit(scene: scene(ink))
        #expect(!renderer.isAnimating)
        ink.amount = 1
        ink.animated = false
        await renderer.submit(scene: scene(ink))
        #expect(!renderer.isAnimating)
        await renderer.submit(scene: scene(material))
        #expect(renderer.isAnimating)
        renderer.setDebugDepthBuffer(true, forViewport: "stage")
        #expect(!renderer.isAnimating)
        renderer.setDebugDepthBuffer(false, forViewport: "stage")
        #expect(renderer.isAnimating)
        var reduced = CRTScreenEffect.off
        reduced.reduceMotion = true
        renderer.setScreenEffect(reduced)
        #expect(!renderer.isAnimating)
        renderer.setScreenEffect(.off)
        #expect(renderer.isAnimating)
        await renderer.submit(scene: scene())
        #expect(!renderer.isAnimating)
    }

    @Test func patternsAnimateWithoutAffectingDepthOrZeroWeight() async throws {
        let renderer = try renderer()
        func pixels(_ scene: RenderScene, _ time: Double, depth: Bool = false, reduced: Bool = false) async throws -> Data {
            var fx = CRTScreenEffect.off
            fx.reduceMotion = reduced
            let image = try await renderer.renderOffscreen(scene: scene, screenEffect: fx, animationClock: time,
                                                     debugDepthViewports: depth ? ["stage"] : [])
            return image.dataProvider!.data! as Data
        }
        let base = try await pixels(scene(), 0)
        #expect(try await pixels(scene(material, weight: 0), 3) == base)
        #expect(try await pixels(scene(material), 3, depth: true) == pixels(scene(), 0, depth: true))
        var seen = Set<Data>()
        for pattern in ReliefInk.Pattern.allCases {
            var ink = material
            ink.pattern = pattern
            let target = await scene(ink)
            let first = try await pixels(target, 0)
            #expect(first != base)
            #expect(seen.insert(first).inserted)
            #expect(try await pixels(target, 0.75) != first)
            #expect(try await pixels(target, 256) == first)
            #expect(try await pixels(target, 0.75, reduced: true) == first)
            ink.animated = false
            #expect(try await pixels(scene(ink), 0.75) == first)
        }
    }
}

extension ReliefInkTests {
    /// The front face is parallel to the viewport. Exclude its silhouette so
    /// that static edges cannot dominate the motion estimate. Y grows down.
    @Test(arguments: [false, true]) func inkMovesInTheDeclaredVerticalDirection(particlesOnly: Bool) async throws {
        let renderer = try renderer()
        func intensity(_ scene: RenderScene, at time: Double) async throws -> [Double] {
            let image = try await renderer.renderOffscreen(scene: scene, animationClock: time)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                (0..<128*128).map { index in
                    let p = bytes + (index / 128) * image.bytesPerRow + (index % 128) * 4
                    return Double(p[0]) + Double(p[1]) + Double(p[2])
                }
            }
        }
        for pattern in ReliefInk.Pattern.allCases {
            var ink = material
            ink.pattern = pattern
            ink.unit = 2
            ink.particlesOnly = particlesOnly
            let plate = await scene(ink)
            let first = try await intensity(plate, at: 0)
            let next = try await intensity(plate, at: 0.25)
            // Each strip can move at a different speed. Compare normalized
            // correlation at 8...19 units/s (4...9.5 pt) with ±1 pt lateral drift.
            func bestMatch(_ column: Int, sign: Int) -> Double {
                var best = -1.0
                for dy in 4...10 {
                    for dx in -1...1 {
                        var a = 0.0, b = 0.0, aa = 0.0, bb = 0.0, ab = 0.0
                        for y in 28..<100 {
                            for x in column..<(column + 4) {
                                let index = 128*y + x
                                let u = first[index], v = next[index + sign*dy*128 + dx]
                                a += u
                                b += v
                                aa += u*u
                                bb += v*v
                                ab += u*v
                            }
                        }
                        let count = 72.0 * 4
                        let variance = (aa - a*a/count) * (bb - b*b/count)
                        if variance > 0 {
                            best = max(best, (ab - a*b/count) / variance.squareRoot())
                        }
                    }
                }
                return best
            }
            var down = 0, up = 0
            for x in stride(from: 20, to: 108, by: 4) {
                let forward = bestMatch(x, sign: 1), backward = bestMatch(x, sign: -1)
                guard max(forward, backward) > 0.15 else { continue }
                if forward > backward + 0.03 { down += 1 }
                if backward > forward + 0.03 { up += 1 }
            }
            switch pattern {
            case .descending: #expect(down >= 4 && down > up)
            case .ascending: #expect(up >= 4 && up > down)
            case .counterflow: #expect(up >= 2 && down >= 2)
            }
        }
    }
}
