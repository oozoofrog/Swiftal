import Foundation
import Metal
import SwiftalCore
@testable import SwiftalMetal
import Testing

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct BandingTests {
    private func bands(_ scene: RenderScene) throws -> [DrawBand] {
        let renderer = try MetalBackgroundRenderer()
        let frame = FrameBuffers()
        try frame.prepare(scene, serial: nil, spaceCount: scene.legacySpaces(scrollOffsetY: 0).count, device: renderer.device, atlas: GlyphAtlas())
        return frame.bands
    }

    private func rect(z: Int32, kind: PrimitiveKind = .roundedRect) -> RenderPrimitive {
        RenderPrimitive(frame: Rect2D(x: 0, y: 0, width: 10, height: 10), kind: kind, fill: .cyan, zIndex: z,
                        streamID: kind == .image ? TextureKey("v070.band").id : 0)
    }

    private func text(z: Int32) -> TextRun {
        TextRun(text: "A", frame: Rect2D(x: 0, y: 0, width: 20, height: 20), zIndex: z)
    }

    @Test func layoutStaysCompact() {
        // v0.6.1 expanded `GPUEffectDescriptor` (+32 bytes for additive VFX fields);
        // v0.7 fields live in existing padding, and GPU structs stay unchanged.
        #expect(MemoryLayout<RenderPrimitive>.stride == 240)
        #expect(MemoryLayout<Instance>.stride == 128)
        #expect(MemoryLayout<SpaceGPU>.stride == 32)
        // Copied into every layout context and text run.
        #expect(MemoryLayout<FontSpec>.stride == 32)
    }

    @Test func singleBandWhenZOrderMatchesPipelineOrder() throws {
        // v0.6 paint order: shapes, then text on top. Out-of-order shape z still sorts within one band.
        let scene = RenderScene(viewport: Size2D(width: 40, height: 40), scale: 1,
                                primitives: [rect(z: 1), rect(z: 0), rect(z: 1)], textRuns: [text(z: 2), text(z: 1)])
        let result = try bands(scene)
        #expect(result.count == 1)
        #expect(result.first?.shapes == 0..<3 && result.first?.runs == 0..<2)
    }

    @Test func higherShapeAfterTextOpensNewBand() throws {
        let scene = RenderScene(viewport: Size2D(width: 40, height: 40), scale: 1,
                                primitives: [rect(z: 0), rect(z: 2), rect(z: 0, kind: .image), rect(z: 3, kind: .image)],
                                textRuns: [text(z: 1)])
        let result = try bands(scene)
        // z0 shape + z0 image | z1 text | z2 shape + z3 image.
        #expect(result.count == 2)
        #expect(result[0] == DrawBand(shapes: 0..<1, images: 0..<1, sparks: 0..<0, runs: 0..<1))
        #expect(result[1] == DrawBand(shapes: 1..<2, images: 1..<2, sparks: 0..<0, runs: 1..<1))
    }

    @Test func instancePacksSpaceAndGradient() {
        var p = RenderPrimitive(frame: .zero, kind: .circle, fill: .white, scrollGroup: 7)
        p.gradient = LinearGradient(startColor: .black, endColor: .cyan, angleRadians: 0.5)
        var instance = Instance(p)
        #expect(instance.info.x & 0xFF == PrimitiveKind.circle.rawValue)
        #expect(instance.info.x >> 16 == 7)
        #expect(instance.info.x & Instance.gradientFlag != 0)
        #expect(instance.fill == ColorRGBA.black.simd && instance.motion == ColorRGBA.cyan.simd)
        #expect(abs(Float(bitPattern: instance.info.z) - 0.5) < 1e-3)
        // Procedural effects own `motion`: the gradient is ignored.
        p.kind = .roundedRect
        p.effect = GPUEffectDescriptor(kind: .shimmer)
        instance = Instance(p)
        #expect(instance.info.x & Instance.gradientFlag == 0)
    }
}
