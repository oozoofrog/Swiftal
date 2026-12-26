import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
import SwiftalMetal
import Testing

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires Metal"))
@MainActor struct DepthCrossingRenderTests {
    private let crossing = SIMD4<Float>(0.60, 0.94, -12, 12)

    // Keep lazy 3D pipelines out of the shared 2D context.
    private func makeRenderer() throws -> MetalBackgroundRenderer {
        let device = try #require(MTLCreateSystemDefaultDevice())
        return try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
    }

    // Both plates have the same pigment and silhouette. Swapping their depths
    // distinguishes a depth-driven reveal from a fixed screen-space sweep.
    private func scene(leftZ: Float = 9, scale: Float = 1) async -> RenderScene {
        let stage = Viewport3D(id: "stage", depthBuffer: .enabled) {
            Scene3D(id: "plates") { _ in
                var mesh = Mesh3D()
                for sign: Float in [-1, 1] {
                    mesh.append(.box(center: [120 + sign * 60, 80, -sign * leftZ],
                                     size: [52, 72, 1], color: .init(hex: 0xff0000), emissive: 1))
                }
                for i in mesh.vertices.indices {
                    mesh.vertices[i].isUnlit = true
                    mesh.vertices[i].receivesPrismLight = false
                }
                mesh.reliefInk = .anchoredGlyphs(center: [120, 80], unit: 4, animated: false)
                return mesh
            }
        }
        var scene = await SwiftalEngine(root: stage, viewport: .init(width: 240, height: 160),
                                        scale: scale, clearColor: .clear).buildScene()
        var flow = ParticleAttraction(center: .init(x: 120, y: 80), protectedRadius: 10,
                                      strength: 1, pulseStart: 0)
        flow.foregroundMeshID = "plates"
        flow.playback = .orbit(commit: nil, release: nil)
        flow.timing.absorption = 10
        flow.prismTransition = .init(extent: 180, contacts: [-36, 18, 36, 18])
        flow.orbitLight = .init(ambient: .init(hex: 0xff0000), emission: .init(hex: 0x00caff))
        flow.orbitLight?.prism = .init(side: 10, axis: [1, 2, 3], orientation: [0, 0, 0, 1],
                                       rate: 0.2, focalDistance: 54)
        scene.particleAttraction = flow
        return scene
    }

    private func pixels(_ renderer: MetalBackgroundRenderer, _ scene: RenderScene, at time: Double,
                        window: SIMD4<Float>?, wake: Bool = false, reduced: Bool = false) async throws -> Data {
        var sample = scene
        sample.particleAttraction?.prismTransition?.depthCrossing = window
        sample.particleAttraction?.prismTransition?.contactWake = wake
        var screen = CRTScreenEffect.off
        screen.reduceMotion = reduced
        let image = try await renderer.renderOffscreen(scene: sample, screenEffect: screen, animationClock: time)
        try #require(image.bytesPerRow == image.width * 4)
        return try #require(image.dataProvider?.data) as Data
    }

    // Count sharp red marks, ignoring the cyan prism and dim traces.
    private func marks(_ data: Data, left: Bool, scale: Float = 1) -> Int {
        let width = 240 * Int(scale)
        var count = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            let x = (i / 4) % width
            guard left ? x < width * 2 / 5 : x >= width * 3 / 5 else { continue }
            if data[i + 2] > 180 && data[i] < 60 { count += 1 }
        }
        return count
    }

    @Test func withdrawalClearsTheRearPlateFirst() async throws {
        let renderer = try makeRenderer()
        var stage = await scene()
        stage.particleAttraction?.playback = .orbit(commit: 11, release: 13)
        let assembled = try await pixels(renderer, stage, at: 11, window: crossing)
        #expect(marks(assembled, left: false) > 50)
        let withdrawing = try await pixels(renderer, stage, at: 12.225, window: crossing)
        #expect(marks(withdrawing, left: true) > 50)
        #expect(marks(withdrawing, left: false) == 0)
    }

    @Test func receivingBurstIgnoresCrossing() async throws {
        let renderer = try makeRenderer()
        var stage = await scene()
        stage.particleAttraction?.playback = .burst
        stage.particleAttraction?.foregroundMeshID = nil
        let original = try await pixels(renderer, stage, at: 1.3, window: nil)
        #expect(try await original == pixels(renderer, stage, at: 1.3, window: crossing))
    }

    @Test(arguments: [Float(1), 2])
    func foregroundFollowsDepthAtBothBackingScales(scale: Float) async throws {
        let renderer = try makeRenderer()
        for leftZ: Float in [9, -9] {
            let stage = await scene(leftZ: leftZ, scale: scale)
            let mid = try await pixels(renderer, stage, at: 7.7, window: crossing)
            let end = try await pixels(renderer, stage, at: 10, window: crossing)
            #expect(try await end == pixels(renderer, stage, at: 10, window: nil))

            let front = leftZ > 0
            #expect(marks(mid, left: front, scale: scale) > 50)
            #expect(marks(mid, left: !front, scale: scale) == 0)
            #expect(marks(end, left: !front, scale: scale) > 50)
        }
    }

    @Test func crossingOverridesWakeOnlyWhenValidAndRespectsReducedMotion() async throws {
        let renderer = try makeRenderer()
        let stage = await scene()
        let wake = try await pixels(renderer, stage, at: 5, window: nil, wake: true)
        #expect(try await wake != pixels(renderer, stage, at: 5, window: nil))
        #expect(try await wake == pixels(renderer, stage, at: 5, window: [0.3, 0.8, 4, 4], wake: true))
        let active = try await pixels(renderer, stage, at: 5, window: crossing)
        #expect(try await active == pixels(renderer, stage, at: 5, window: crossing, wake: true))
        let reduced = try await pixels(renderer, stage, at: 7.7, window: nil, reduced: true)
        #expect(try await reduced == pixels(renderer, stage, at: 7.7, window: crossing, reduced: true))
    }
}
