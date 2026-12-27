import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

@MainActor struct ParticleMorphTests {
    private let a = ParticleCloud(points: [[-1, 0], [1, 0]])
    private let b = ParticleCloud(points: [[0, -1], [0, 0], [0, 1]])

    @Test func pairingAndClockSurviveReversalPauseAndLargeEpochs() {
        let start = 1_000_255.0
        var effect = ParticleMorph(from: a, to: b, startTime: start)
        #expect(effect.count == 3)
        #expect(ParticleMorph(from: a, to: ParticleCloud(text: "")).count == 0)
        let leg = effect.timing.legDuration
        #expect(effect.phase(at: start) == .zero)
        #expect(effect.phase(at: start + leg).w == 1)
        #expect(effect.phase(at: start + 2 * leg) == .zero)
        let before = effect.phase(at: start + 2)
        effect.setSpeed(0, at: start + 2)
        #expect(effect.phase(at: start + 110) == before)
        effect.setSpeed(2, at: start + 110)
        #expect(effect.phase(at: start + 110) == before)
        #expect(effect.phase(at: start + 111) != before)
    }

    @Test func textUsesTopDownCanvasCoordinates() throws {
        let samples = ParticleCloud(text: "L").points
        let foot = samples.filter { $0.x > 0 }
        try #require(!foot.isEmpty)
        #expect(foot.allSatisfy { $0.y > 0 })
        #expect(ParticleCloud(text: " ", spacing: 0).points.isEmpty)
    }

    @Test func interruptedStyleChangesStartAtCurrentWeights() {
        var effect = ParticleMorph(from: a, to: b, startTime: 0)
        effect.transition(to: .init(split: .wind, motion: .wave, gather: .spring), at: 2)
        let halfway = effect.weights(at: 2.15)
        #expect(halfway.motion.x > 0 && halfway.motion.z > 0)
        effect.transition(to: .init(motion: .vortex), at: 2.15)
        #expect(effect.weights(at: 2.15) == halfway)
        #expect(effect.weights(at: 3).motion.y == 1)
    }
}

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct ParticleMorphRenderTests {
    private func privateRenderer() throws -> MetalBackgroundRenderer {
        try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
    }

    private func scene(_ effect: ParticleMorph) async -> RenderScene {
        let canvas = Canvas { frame, out in out.particleMorph(effect, in: frame) }
        return await SwiftalEngine(root: canvas, viewport: .init(width: 180, height: 90),
                                   scale: 1, clearColor: .clear).buildScene()
    }

    @Test func allTrajectoriesJoinAtBothEndsAndAcrossPhases() async throws {
        let renderer = try privateRenderer()
        let from = ParticleCloud(text: "봄")
        let to = ParticleCloud(text: "春")
        try #require(!from.points.isEmpty && !to.points.isEmpty)
        let epoch = 1_000_255.0
        var splits = Set<Data>(), motions = Set<Data>(), arrivals = Set<Data>()
        for split in ParticleMorph.Split.allCases {
            for motion in ParticleMorph.Motion.allCases {
                for gather in ParticleMorph.Gather.allCases {
                    let style = ParticleMorph.Style(split: split, motion: motion, gather: gather)
                    let effect = ParticleMorph(from: from, to: to, style: style, startTime: epoch)
                    let source = await scene(effect)
                    func frame(_ seconds: Double) async throws -> Data {
                        let image = try await renderer.renderOffscreen(scene: source, animationClock: epoch + seconds)
                        return try #require(image.dataProvider?.data) as Data
                    }
                    let first = try await frame(0)
                    let last = try await frame(6)
                    #expect(first != last)
                    #expect(try await frame(12) == first)
                    for boundary in [1.25, 2.5, 4.75, 6, 8.5, 10.75, 12] {
                        let left = try await frame(boundary - 0.00001)
                        let right = try await frame(boundary + 0.00001)
                        let delta = zip(left, right).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                        #expect(delta < 5000, "Jump at \(boundary) for \(style)")
                    }
                    if motion == .orbit && gather == .strokes { splits.insert(try await frame(1.94)) }
                    if split == .strokes && gather == .strokes { motions.insert(try await frame(3.31)) }
                    if split == .strokes && motion == .orbit { arrivals.insert(try await frame(5.19)) }
                }
            }
        }
        #expect(splits.count == 3)
        #expect(motions.count == 4)
        #expect(arrivals.count == 3)
    }

    @Test func independentCanvasesPreserveClipAndPaintOrder() async throws {
        let point = ParticleCloud(points: [[0, 0]])
        func batch(_ color: ColorRGBA) -> ParticleMorph {
            var effect = ParticleMorph(from: point, to: point, startTime: 0)
            effect.color = color
            effect.accent = color
            effect.radius = 60
            return effect
        }
        let red = batch(.init(hex: 0xff0000)), blue = batch(.init(hex: 0x0000ff))
        let root = HStack(spacing: 10) {
            Canvas { frame, out in out.particleMorph(red, in: frame) }
            Canvas { frame, out in
                out.particleMorph(blue, in: frame)
                out.roundedRect(.init(x: frame.midX-4, y: frame.midY-4, width: 8, height: 8), fill: .white)
            }
        }
        let scene = await SwiftalEngine(root: root, viewport: .init(width: 110, height: 50),
                                        scale: 1, clearColor: .clear).buildScene()
        let image = try await privateRenderer().renderOffscreen(scene: scene, animationClock: 0)
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        withExtendedLifetime(data) {
            let row = UnsafeRawPointer(bytes + image.bytesPerRow * 25)
            func pixel(_ x: Int) -> UInt32 { row.loadUnaligned(fromByteOffset: 4*x, as: UInt32.self) }
            #expect(pixel(25) == 0xffff0000)
            #expect(pixel(55) == 0)
            #expect(pixel(70) == 0xff0000ff)
            #expect(pixel(85) == 0xffffffff)
        }
    }

    @Test func reducedMotionAndPauseStopFrameDemand() async throws {
        let renderer = try privateRenderer()
        var effect = ParticleMorph(from: .init(text: "A"), to: .init(text: "O"), startTime: 0)
        let source = await scene(effect)
        renderer.submit(scene: source)
        #expect(renderer.isAnimating)
        for i in 1...4 {
            let metrics = try await renderer.measureSubmittedFrame(animationClock: Double(i))
            #expect(metrics.drawCallCount == 1)
            #expect(metrics.animatedPrimitiveCount == 1)
        }
        #expect(await renderer.context.resourceSnapshot().pipelineCount == 6)
        let builds = await renderer.metrics.slotRebuilds
        _ = try await renderer.measureSubmittedFrame(animationClock: 5)
        #expect(await renderer.metrics.slotRebuilds == builds)
        let reduced = CRTScreenEffect(enabled: false, reduceMotion: true)
        renderer.setScreenEffect(reduced)
        #expect(!renderer.isAnimating)
        let a = try await renderer.renderOffscreen(scene: source, screenEffect: reduced, animationClock: 3)
        let b = try await renderer.renderOffscreen(scene: source, screenEffect: reduced, animationClock: 7)
        #expect(CFEqual(a.dataProvider!.data, b.dataProvider!.data))
        renderer.setScreenEffect(.init(enabled: false))
        effect.setSpeed(0, at: 3)
        await renderer.submit(scene: scene(effect))
        #expect(!renderer.isAnimating)
    }
}
