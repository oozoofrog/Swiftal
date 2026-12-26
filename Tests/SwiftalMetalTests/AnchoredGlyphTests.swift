import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
import SwiftalMetal
import Testing

@MainActor struct AnchoredGlyphTests {
    private let center = SIMD2<Float>(96, 80)

    @Test func factoryAndLegacyDefaults() {
        var ink = ReliefInk(pattern: .ascending, center: center, unit: 7, amount: 1, animated: true)
        #expect(ink.glyphMotion == .stream)
        #expect(ink.anchoredParameters == nil)
        ink.glyphMotion = .anchored()
        #expect(ink.anchoredParameters == nil)

        let fixed = ReliefInk.anchoredGlyphs(center: center, unit: 7)
        #expect(fixed.center == center && fixed.unit == 7)
        #expect(fixed.pattern == .counterflow && fixed.particlesOnly && fixed.glyphOverlay)
        #expect(fixed.animated && fixed.amount == 1)
        #expect(fixed.glyphMotion == .anchored(activity: 0.5, intensity: 0.7))
        #expect(fixed.anchoredParameters == SIMD2<Float>(0.5, 0.7))
        let custom = ReliefInk.anchoredGlyphs(center: center, unit: 5, amount: 0.6,
                                              animated: false, activity: 2, intensity: -1)
        #expect(!custom.animated && custom.amount == 0.6)
        #expect(custom.anchoredParameters == SIMD2<Float>(1, 0))
    }

    @Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
    @MainActor struct Rendering {
        private let center = SIMD2<Float>(96, 80)

        private func renderer() throws -> MetalBackgroundRenderer {
            let device = try #require(MTLCreateSystemDefaultDevice())
            return try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        }

        private func scene(_ ink: ReliefInk) async -> RenderScene {
            let view = Viewport3D(id: "stage", depthBuffer: .enabled) {
                Scene3D(id: "plate") { _ in
                    var mesh = Mesh3D.box(center: [96, 80, 0], size: [176, 144, 4],
                                          color: ColorRGBA(hex: 0x305880), emissive: 0.8)
                    for i in mesh.vertices.indices { mesh.vertices[i].isUnlit = true }
                    mesh.reliefInk = ink
                    return mesh
                }
            }
            return await SwiftalEngine(root: view, viewport: .init(width: 192, height: 160),
                                       scale: 1, clearColor: .clear).buildScene()
        }

        // Read every BGRA pixel, including transparent holes, without row padding.
        private func pixels(_ renderer: MetalBackgroundRenderer, _ ink: ReliefInk, at time: Double,
                            reduced: Bool = false) async throws -> [UInt32] {
            var fx = CRTScreenEffect.off
            fx.reduceMotion = reduced
            let image = try await renderer.renderOffscreen(scene: scene(ink), screenEffect: fx, animationClock: time)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                (0..<image.height).flatMap { y in
                    let row = UnsafeRawPointer(bytes + y * image.bytesPerRow)
                    return (0..<image.width).map { row.loadUnaligned(fromByteOffset: 4 * $0, as: UInt32.self) }
                }
            }
        }

        @Test func thinSurfacePreservesOpaqueMarksAndUsesPremultipliedGaps() async throws {
            let renderer = try renderer()
            var ink = ReliefInk.anchoredGlyphs(center: center, unit: 3, animated: false)
            let base = try await pixels(renderer, ink, at: 0)
            ink.glyphSurfaceOpacity = .nan
            #expect(try await pixels(renderer, ink, at: 0) == base)
            ink.glyphSurfaceOpacity = 0
            #expect(try await pixels(renderer, ink, at: 0) == base)
            ink.glyphSurfaceOpacity = 0.4
            let lit = try await pixels(renderer, ink, at: 0)
            #expect(try await pixels(renderer, ink, at: 5, reduced: true) == lit)
            let changes = zip(base, lit).filter { $0 != $1 }
            #expect(!changes.isEmpty && lit.first == 0)
            #expect(changes.allSatisfy { old, pixel in
                let alpha = pixel >> 24
                return old == 0 && alpha > 0 && alpha <= 102 && (pixel & 255) <= alpha
            })
        }

        @Test func tremorMovesOnlySomeStrokesAndRespectsReducedMotion() async throws {
            let renderer = try renderer()
            var ink = ReliefInk.anchoredGlyphs(center: center, unit: 7)
            ink.glyphMotion = .tremor(activity: 0.14, intensity: 0.76)
            let a = try await pixels(renderer, ink, at: 0)
            let b = try await pixels(renderer, ink, at: 0.24)
            let changed = zip(a,b).filter { $0 != $1 }.count
            #expect(changed > 0 && changed < a.filter { $0 != 0 }.count / 4)
            #expect(b.allSatisfy { $0 == 0 || $0 == 0xff305880 })
            #expect(try await pixels(renderer, ink, at: 256).elementsEqual(a))
            let limited = try await pixels(renderer, ink, at: 4, reduced: true)
            ink.animated = false
            #expect(try await pixels(renderer, ink, at: 3).elementsEqual(limited))
            ink.animated = true
            ink.glyphMotion = .tremor(activity: 1, intensity: .infinity)
            #expect(try await pixels(renderer, ink, at: 2).elementsEqual(limited))
        }

        @Test(arguments: [Float(7), Float(2)])
        func glintsChangeOnlyAMinorityOfFixedStrokes(unit: Float) async throws {
            let renderer = try renderer()
            var ink = ReliefInk.anchoredGlyphs(center: center, unit: unit)
            ink.animated = false
            let base = try await pixels(renderer, ink, at: 0)
            let painted = base.filter { $0 != 0 }.count
            try #require(painted > 100 && painted < base.count / 2)
            #expect(base.allSatisfy { $0 == 0 || $0 == 0xff305880 })

            ink.animated = true
            var highlights = [Set<Int>]()
            for time in [0.0, 0.375, 1.75, 4.5, 255.875] {
                let frame = try await pixels(renderer, ink, at: time)
                #expect(frame.indices.allSatisfy { frame[$0] >> 24 == base[$0] >> 24 })
                let changed = Set(frame.indices.filter { frame[$0] != base[$0] })
                #expect(changed.allSatisfy { base[$0] != 0 })
                #expect(changed.count < painted / 2)
                highlights.append(changed)
            }
            // Different subsets of cells must light up and return to baseline.
            #expect(highlights.contains { !$0.isEmpty })
            #expect(Set(highlights).count > 2)
            let first = try await pixels(renderer, ink, at: 0.375)
            let wrapped = try await pixels(renderer, ink, at: 256.375)
            #expect(first.elementsEqual(wrapped))
        }

        @Test func inactiveHighlightsKeepTheBaseColorAndStopFrameDemand() async throws {
            let renderer = try renderer()
            let active = ReliefInk.anchoredGlyphs(center: center, unit: 7)
            var still = active
            still.animated = false
            let base = try await pixels(renderer, still, at: 0)
            await renderer.submit(scene: scene(active))
            #expect(renderer.isAnimating)
            var reduced = CRTScreenEffect.off
            reduced.reduceMotion = true
            renderer.setScreenEffect(reduced)
            #expect(!renderer.isAnimating)
            let accessible = try await pixels(renderer, active, at: 3.5, reduced: true)
            #expect(accessible.elementsEqual(base))
            renderer.setScreenEffect(.off)
            #expect(renderer.isAnimating)

            var disabled = [still]
            for value: Float in [0, -1, .nan, .infinity, -.infinity] {
                disabled.append(.anchoredGlyphs(center: center, unit: 7, activity: value))
                disabled.append(.anchoredGlyphs(center: center, unit: 7, intensity: value))
            }
            for ink in disabled {
                await renderer.submit(scene: scene(ink))
                #expect(!renderer.isAnimating)
                let frame = try await pixels(renderer, ink, at: 3.5)
                #expect(frame.elementsEqual(base))
            }
        }

        @Test func patternIsIgnoredOnlyForAnchoredOverlays() async throws {
            let renderer = try renderer()
            var ink = ReliefInk.anchoredGlyphs(center: center, unit: 7, activity: 1, intensity: 1)
            let expected = try await pixels(renderer, ink, at: 2.25)
            for pattern in ReliefInk.Pattern.allCases {
                ink.pattern = pattern
                let frame = try await pixels(renderer, ink, at: 2.25)
                #expect(frame.elementsEqual(expected))
            }
            ink.glyphOverlay = false
            ink.glyphMotion = .anchored(activity: 0, intensity: 0)
            await renderer.submit(scene: scene(ink))
            #expect(renderer.isAnimating)
            let world = try await pixels(renderer, ink, at: 2.25)
            ink.glyphMotion = .stream
            let reference = try await pixels(renderer, ink, at: 2.25)
            #expect(world.elementsEqual(reference))
        }
    }
}
