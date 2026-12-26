import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires Metal"))
@MainActor struct TileRayRenderTests {
    // Use a small odd viewport so every landing can be tested, including
    // clipped right and bottom tiles and the transposed short-axis mapping.
    @Test(arguments: [1, 2])
    func eachRayHitsExactlyOnePhysicalTile(scale: Int) async throws {
        let size = scale == 1 ? Size2D(width: 39, height: 23) : Size2D(width: 13, height: 21)
        let raster = Canvas(size: size) { _, out in
            out.roundedRect(.init(width: size.width, height: size.height),
                            fill: .init(hex: 0xff0000), cornerRadius: 0)
        }
        let base = await SwiftalEngine(root: raster, viewport: size, scale: Float(scale), clearColor: .clear).buildScene()
        let renderer = try MetalBackgroundRenderer()
        let width = Int(size.width)*scale, height = Int(size.height)*scale
        let columns = (width+3)/4, total = columns*((height+3)/4)
        let step = 0.65/Double(total-1)
        // Only one ray can be in flight. Hold the tiny prism in the corner.
        var field = RasterRayField(tilePixels: 4, firstArrival: 0.2, lastArrival: 0.85,
                                   flightDuration: Float(step*0.8), spread: 0.61,
                                   intensity: 1, tail: 1, seed: 301)
        field.front = [0.8, 0.3, 0.8, 0.05]
        var flow = ParticleAttraction(center: .init(x: 0.15, y: 0.15), protectedRadius: 1, strength: 1, pulseStart: 20)
        flow.playback = .burst
        flow.prismTransition = .init(extent: 32, contacts: .zero)
        flow.orbitLight = .init(ambient: .init(hex: 0xff0000), emission: .init(hex: 0x00caff))
        flow.orbitLight?.prism = .init(side: 0.05, axis: [1,2,3], orientation: [0,0,0,1], rate: 0.2, focalDistance: 12)
        func render(_ t: Double, intensity: Float = 1) async throws -> Data {
            var scene = base
            field.intensity = intensity
            flow.prismTransition?.rayField = field
            scene.particleAttraction = flow
            let frame = try await renderer.renderOffscreen(scene: scene, animationClock: 20+t*ParticleAttraction.burstDuration)
            try #require(frame.bytesPerRow == width*4)
            return try #require(frame.dataProvider?.data) as Data
        }
        var drawn = Set<Int>()
        var crossing: Double?
        for n in 0..<total {
            let hit = 0.2 + Double(n)*step
            let before = try await render(hit - 0.003*step)
            let after = try await render(hit + 0.05*step)
            var visible = Set<Int>(), hidden = Set<Int>(), light = Set<Int>()
            for y in 0..<height {
                for x in 0..<width where x >= 3 || y >= 3 {
                    let i = 4*(y*width+x)
                    let tile = (y/4)*columns+x/4
                    if after[i+2] == 255 { visible.insert(tile) } else { hidden.insert(tile) }
                    if before[i] > 0 { light.insert(tile) }
                }
            }
            // Every pixel of the new tile appears together, in the area
            // that held the blue tip immediately before this landing.
            try #require(visible.isDisjoint(with: hidden))
            try #require(drawn.isSubset(of: visible))
            let added = visible.subtracting(drawn)
            try #require(added.count == 1)
            if !added.contains(0) { try #require(added.isSubset(of: light)) }
            if added.contains(total-1) { crossing = hit - 0.20*step }
            drawn = visible
        }
        #expect(drawn.count == total)
        // Sample during the flight to the opposite corner, not in the
        // idle interval between hits in this intentionally sparse field.
        let t = try #require(crossing)
        let current = try await render(t)
        #expect(try await current != render(t, intensity: 0))
        #expect(try await current == render(t))
        let still = CRTScreenEffect(enabled: false, reduceMotion: true)
        var active = base
        active.particleAttraction = flow
        let reduced = try await renderer.renderOffscreen(scene: active, screenEffect: still, animationClock: 21)
        let expected = try await renderer.renderOffscreen(scene: base, screenEffect: still, animationClock: 21)
        #expect(CFEqual(reduced.dataProvider!.data!, expected.dataProvider!.data!))
    }
}
