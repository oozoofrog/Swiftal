import CoreGraphics
import Foundation
import SwiftalCore
import SwiftalMetal
import Testing

@MainActor struct ParticleEffectsTests {
    private let center = Point2D(x: 80, y: 60)
    private func pixels(_ renderer: MetalBackgroundRenderer, _ flow: ParticleAttraction?, _ time: Double,
                        reduceMotion: Bool = false) async throws -> Data {
        let scene = RenderScene(viewport: .init(width: 160, height: 120), scale: 1, clearColor: .clear,
            primitives: [RenderPrimitive(frame: .init(x: 0, y: 0, width: 160, height: 120),
                                         kind: .roundedRect, fill: .init(hex: 0x76BBFF))],
            particleAttraction: flow)
        var screen = CRTScreenEffect.off
        screen.reduceMotion = reduceMotion
        let image = try await renderer.renderOffscreen(scene: scene, screenEffect: screen, animationClock: time)
        return image.dataProvider!.data! as Data
    }

    @Test func boundedOrbitFreezesAtReportedProgressWithoutEndingItsPass() async throws {
        let renderer = try MetalBackgroundRenderer()
        var flow = ParticleAttraction(center: center, protectedRadius: 12, strength: 1, pulseStart: 10)
        flow.playback = .orbit(commit: nil, release: nil)
        flow.timing.absorption = 8
        flow.timing.speed = 2
        let midpoint = try await pixels(renderer, flow, 12)
        flow.timing.absorptionLimit = 0.5
        #expect(flow.isAnimating(at: 11.9))
        #expect(!flow.isAnimating(at: 12))
        #expect(!flow.frame(at: 80).finished)
        #expect(try await pixels(renderer, flow, 80) == midpoint)
        flow.pulseStart = 78
        flow.timing.absorptionLimit = 0.75
        #expect(flow.isAnimating(at: 80))
        #expect(try await pixels(renderer, flow, 80) == midpoint)
        #expect(try await pixels(renderer, flow, 80.5) != midpoint)
        for value in [-1.0, .nan, .infinity] {
            flow.timing.absorptionLimit = value
            #expect(flow.frame(at: 90).phase == 0)
        }
        flow.timing.absorptionLimit = 2
        #expect(flow.frame(at: 90).phase == ParticleAttraction.absorptionDuration)
        flow.playback = .orbit(commit: 89, release: nil)
        #expect(flow.isAnimating(at: 90))
    }

    @Test func legacyAndScaledFrames() async throws {
        let renderer = try MetalBackgroundRenderer()
        let original = ParticleAttraction(center: center, protectedRadius: 12, strength: 1, pulseStart: 0)
        var flow = ParticleAttraction(preset: .classic, center: center, pulseStart: 0)
        #expect(original == flow)
        for playback in [ParticleAttraction.Playback.repeating, .hold, .orbit(commit: 0, release: nil), .burst] {
            flow.playback = playback
            var fast = flow
            fast.timing.speed = 2
            let time: Double = playback == .burst || playback == .orbit(commit: 0, release: nil) ? 1 : 9
            let expected = try await pixels(renderer, flow, time)
            #expect(try await pixels(renderer, fast, time / 2) == expected)
            fast.setSpeed(0, at: time / 2)
            #expect(!fast.isAnimating(at: 40))
            #expect(try await pixels(renderer, fast, 40) == expected)
            fast.setSpeed(0.5, at: 40)
            #expect(try await pixels(renderer, fast, 41) == pixels(renderer, flow, time + 0.5))
        }
    }

    @Test func customDurationsAndDeadlines() async throws {
        let renderer = try MetalBackgroundRenderer()
        var flow = ParticleAttraction(preset: .classic, center: center, pulseStart: 800_000_000)
        let start = flow.pulseStart!
        flow.timing.absorption = 5
        flow.timing.speed = 2
        #expect(try await pixels(renderer, flow, start + 1) == pixels(renderer, flow, start + 3.5))
        flow.playback = .hold
        #expect(flow.isAnimating(at: start + 2.49))
        #expect(!flow.isAnimating(at: start + 2.5))
        flow.playback = .orbit(commit: start, release: start + 1)
        flow.timing.compression = 0.5
        flow.timing.release = 1
        #expect(flow.frame(at: start + 0.25).compression == 1)
        #expect(flow.isAnimating(at: start + 1.49))
        #expect(!flow.isAnimating(at: start + 1.5))
        flow.playback = .burst
        flow.timing.burst = 8
        #expect(flow.isAnimating(at: start + 3.99))
        #expect(!flow.isAnimating(at: start + 4))
        #expect(try await pixels(renderer, flow, start + 4) == pixels(renderer, nil, 0))
    }

    @Test func presetsAreDistinctAndConfined() async throws {
        let renderer = try MetalBackgroundRenderer()
        let base = try await pixels(renderer, nil, 0)
        var seen = Set<Data>()
        for preset in ParticleAttraction.Preset.allCases {
            var flow = ParticleAttraction(preset: preset, center: center, pulseStart: 0)
            flow.region = .init(x: 20, y: 20, width: 120, height: 80)
            let time = flow.playback == .burst ? 0.7 : flow.timing.absorption * 0.42
            let frame = try await pixels(renderer, flow, time)
            #expect(frame != base)
            #expect(seen.insert(frame).inserted)
            #expect(try await pixels(renderer, flow, time, reduceMotion: true) == base)
            for y in 0..<120 {
                let row = y * 160 * 4
                let pad = (20..<100).contains(y) ? 20 * 4 : 80 * 4
                let left = row..<(row + pad), right = (row + 640 - pad)..<(row + 640)
                #expect(frame[left] == base[left] && frame[right] == base[right])
            }
        }
    }

    @Test func customizationAndInvalidInputs() async throws {
        let renderer = try MetalBackgroundRenderer()
        var flow = ParticleAttraction(preset: .classic, center: center, pulseStart: 0)
        let reference = try await pixels(renderer, flow, 9)
        flow.timing.absorption = -1
        flow.timing.speed = .nan
        flow.style.density = .infinity
        flow.animation.drift.x = .nan
        #expect(try await pixels(renderer, flow, 9) == reference)
        flow.timing.curve = .easeOut
        #expect(try await pixels(renderer, flow, 9) != reference)
        flow.timing.curve = .linear
        flow.style.seed = 42
        let seeded = try await pixels(renderer, flow, 9)
        #expect(seeded != reference)
        #expect(try await pixels(renderer, flow, 9) == seeded)
        flow.style.shape = .diamond
        flow.style.tint = .magenta
        flow.style.size = 2
        #expect(try await pixels(renderer, flow, 9) != seeded)
    }
}
