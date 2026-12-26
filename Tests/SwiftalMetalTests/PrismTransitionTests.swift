import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires Metal"))
@MainActor struct PrismTransitionTests {
    @Test func foldedBandsKeepTheirOrderAndReturnToTheLiveRaster() async throws {
        let renderer = try MetalBackgroundRenderer()
        let size = Size2D(width: 240, height: 120)
        let view = Canvas(size: size) { _, out in
            for (i, hex) in [0xff0000, 0x00ff00, 0x0000ff].enumerated() {
                out.roundedRect(.init(x: 73 + Float(i)*40, y: 0, width: 14, height: 120),
                                fill: .init(hex: UInt32(hex)), cornerRadius: 0)
            }
        }
        let base = await SwiftalEngine(root: view, viewport: size, scale: 1, clearColor: .clear).buildScene()
        var flow = ParticleAttraction(center: .init(x: 120, y: 60), protectedRadius: 10, strength: 1, pulseStart: 20)
        flow.playback = .burst
        flow.prismTransition = .init(extent: 210, contacts: [-16,12,16,12])
        flow.orbitLight = .init(ambient: .init(hex: 0xfe134a), emission: .init(hex: 0x00caff))
        flow.orbitLight?.prism = .init(side: 12, axis: [1,2,3], orientation: [0,0,0,1], rate: 0.2, focalDistance: 54)
        func pixels(_ field: ParticleAttraction?, _ offset: Double) async throws -> Data {
            var scene = base
            scene.particleAttraction = field
            let frame = try await renderer.renderOffscreen(scene: scene, animationClock: 20+offset)
            return try #require(frame.dataProvider?.data) as Data
        }
        let before = try await pixels(flow, -3)
        #expect(before.allSatisfy { $0 == 0 })
        let folded = try await pixels(flow, 2.10)
        #expect(try await folded != pixels(nil, 2.10))
        for row in [51, 64, 77] {
            let centers = try [2, 1, 0].map { channel in
                let xs = (0..<240).filter { x in
                    let index = (row * 240 + x) * 4
                    return folded[index + channel] > 190 && folded[index + (channel+1)%3] < 60
                }
                return try #require(xs.first)
            }
            #expect(centers[0] < centers[1] && centers[1] < centers[2])
        }
        #expect(try await pixels(flow, 3.2) == pixels(nil, 3.2))
        var invalid = flow
        invalid.orbitLight?.prism?.axis = .zero
        flow.prismTransition = nil
        #expect(try await pixels(invalid, 0.51) == pixels(flow, 0.51))
    }

    @Test func pensWriteOnlyRegisteredPixelsAndExtinguishInsideThePrism() async throws {
        let renderer = try MetalBackgroundRenderer()
        let size = Size2D(width: 240, height: 120)
        func raster(_ ink: UInt32) async -> RenderScene {
            let view = Canvas(size: size) { _, out in
                for x in stride(from: 0, to: 240, by: 24) {
                    out.roundedRect(.init(x: Float(x), y: 0, width: 12, height: 120),
                                    fill: .init(hex: ink), cornerRadius: 0)
                }
            }
            return await SwiftalEngine(root: view, viewport: size, scale: 1, clearColor: .clear).buildScene()
        }
        let base = await raster(0xff0000), changed = await raster(0x00ff00)
        var flow = ParticleAttraction(center: .init(x: 120, y: 60), protectedRadius: 10, strength: 1, pulseStart: 20)
        flow.playback = .burst
        flow.prismTransition = .init(extent: 210, contacts: [-16,12,16,12])
        flow.orbitLight = .init(ambient: .init(hex: 0xfe134a), emission: .init(hex: 0x00caff))
        flow.orbitLight?.prism = .init(side: 12, axis: [1,2,3], orientation: [0,0,0,1], rate: 0.2, focalDistance: 54)

        func pixels(_ source: RenderScene, _ t: Double, plain: Bool = false) async throws -> Data {
            var scene = source
            if !plain { scene.particleAttraction = flow }
            let frame = try await renderer.renderOffscreen(scene: scene, animationClock: 20+t)
            return try #require(frame.dataProvider?.data) as Data
        }
        func countRegistered(_ data: Data, channel: Int) -> Int {
            var count = 0, misplaced = 0
            for i in stride(from: 0, to: data.count, by: 4) {
                if data[i+channel] > 180 && data[i] < 8 {
                    count += 1
                    if (i/4)%24 >= 12 { misplaced += 1 }
                }
            }
            #expect(misplaced == 0)
            return count
        }
        let lead = try await pixels(base, -0.08)
        let live = try await pixels(base, 3.2, plain: true)
        var tracks = Set<Data>()
        for pen in [ParticleAttraction.PrismTransition.Drawing.scan, .refraction, .resonance] {
            flow.prismTransition?.drawing = pen
            #expect(try await pixels(base, -0.08) == lead)
            let early = try await pixels(base, 0.41), mid = try await pixels(base, 1.37)
            tracks.insert(mid)
            let first = countRegistered(early, channel: 2)
            let second = countRegistered(mid, channel: 2)
            #expect(first > 0 && first < second && second < countRegistered(live, channel: 2))
            let green = try await pixels(changed, 1.37)
            #expect(countRegistered(green, channel: 1) > 2000)
            #expect(countRegistered(green, channel: 2) == 0)
            #expect(try await pixels(base, 1.37) == mid)
            #expect(try await pixels(base, 3.19) == live)
            #expect(try await pixels(base, 3.20) == live)
        }
        #expect(tracks.count == 3)
        // Measure the changed pixels only. The background includes both
        // opaque stripes and holes so it cannot pass with a black backing.
        func span(_ t: Double) async throws -> SIMD2<Int> {
            let image = try await pixels(base, t)
            var result = SIMD2<Int>.zero
            for i in 0..<image.count where image[i] != live[i] {
                result.x = max(result.x, abs(i/4%240-120))
                result.y = max(result.y, abs(i/4/240-60))
            }
            return result
        }
        let small = try await span(2.63), line = try await span(2.78), point = try await span(3.01)
        #expect(small.x < 16 && small.y < 16)
        #expect(line.x >= 12 && line.x > 2*line.y)
        #expect(point.x > 0 && point.x < line.x && point.y <= 9)
    }
}
