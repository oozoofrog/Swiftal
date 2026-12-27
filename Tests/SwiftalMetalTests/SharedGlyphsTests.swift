import CoreGraphics
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

/// The renderer draws the glyphs that the layout pass shaped.
@MainActor
struct SharedGlyphsTests {
    private nonisolated static let texts = ["", " ", "CPU", "42.5 %", "Reading of a sensor that wraps at a few widths", "first\nsecond line\n\nlast",
                                "ends with a break\n", "한글 라벨 and 🙂🇰🇷 é e\u{301}", "العربية with latin", "tail   ", "Wwwwwwwwwwwwwwwwwwwwwwwwwwwww",
                                "tab\tseparated", String(repeating: "long ", count: 80)]

    private func bits(_ quads: [GlyphQuad]) -> [SIMD4<Float>] {
        quads.flatMap { [$0.frame, $0.clip, $0.color, $0.uv, SIMD4(Float($0.scrollGroup), Float($0.intrinsicColor), 0, 0)] }
    }

    private func scene(_ width: Float, _ limit: Int?, _ mode: TextTruncationMode, _ alignment: SwiftalCore.TextAlignment, _ font: FontSpec) async -> RenderScene {
        await SwiftalEngine(viewport: Size2D(width: 700, height: 4000), scale: 2) {
            VStack(spacing: 3) {
                ForEach(Self.texts.indices, id: \.self) { index in
                    Text(Self.texts[index], lineLimit: limit, truncationMode: mode).frame(width: width)
                    Text(Self.texts[index], lineLimit: limit, truncationMode: mode)
                    HStack { Text(Self.texts[index], lineLimit: limit, truncationMode: mode); Text("next") }.frame(width: width)
                }
            }
            .font(font).multilineTextAlignment(alignment)
        }.buildScene()
    }

    @Test(arguments: [nil, 1, 2] as [Int?], [TextTruncationMode.none, .tail, .middle])
    func theyAreThoseThatTheRendererWouldShape(limit: Int?, mode: TextTruncationMode) async throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas()
        var shared = 0, drawn = 0
        for (step, width) in [Float(0), 7.3, 40, 61.7, 90, 200.25, 640].enumerated() {
            let alignment = [SwiftalCore.TextAlignment.leading, .center, .trailing][step % 3]
            let font = FontSpec(size: 9.5 + Float(step), weight: step % 2 == 0 ? .regular : .bold, lineSpacing: Float(step % 3))
            for run in await scene(width, limit, mode, alignment, font).textRuns {
                var plain = run
                plain.glyphs.shaped = nil
                // The first call gives every glyph its place.
                _ = try atlas.prepare([plain], scale: 2, device: device)
                _ = try atlas.prepare([], scale: 2, device: device)
                let expected = try atlas.prepare([plain], scale: 2, device: device).quads
                let misses = atlas.shapeMissCount
                _ = try atlas.prepare([], scale: 2, device: device)
                let quads = try atlas.prepare([run], scale: 2, device: device).quads
                #expect(bits(quads) == bits(expected), "\(run.text.debugDescription) at \(run.frame.width) of \(width)")
                #expect(atlas.shapeMissCount == misses)
                if run.glyphs.shaped != nil { shared += 1 } else { #expect(run.text.utf8.count > TextCaches.maxShapedLength) }
                drawn += quads.count
            }
        }
        #expect(shared > 200 && drawn > 1000)
    }

    @Test func theRendererShapesOnlyLongTexts() async throws {
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
        for limit in [nil, 1] {
            _ = try await renderer.renderOffscreen(scene: scene(120, limit, .tail, .leading, .body))
        }
        // The same long text at two widths, with and without a limit.
        #expect(await renderer.core.shapeCount() <= 6)
    }

    /// A client can change the runs of a scene before it draws them.
    @Test func aChangedRunIsShapedAgain() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let run = try #require(await SwiftalEngine(viewport: Size2D(width: 300, height: 100), scale: 1) {
            Text("one two three four").frame(width: 70)
        }.buildScene().textRuns.first)
        #expect(run.glyphs.shaped != nil)
        let changes: [(inout TextRun) -> Void] = [
            { $0.text = "five" }, { $0.font.size = 20 }, { $0.lineLimit = 1 }, { $0.truncationMode = .middle }, { $0.frame.width = 200 },
        ]
        for change in changes {
            let atlas = GlyphAtlas()
            var changed = run
            change(&changed)
            _ = try atlas.prepare([changed], scale: 1, device: device)
            #expect(atlas.shapeMissCount == 1)
        }
        let atlas = GlyphAtlas()
        var moved = run
        (moved.frame.x, moved.frame.y, moved.color, moved.scrollGroup) = (40, 9, .cyan, 2)
        _ = try atlas.prepare([moved], scale: 1, device: device)
        #expect(atlas.shapeMissCount == 0)
    }

    @Test func theGlyphsDoNotCountInAComparison() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas()
        let run = try #require(await SwiftalEngine(viewport: Size2D(width: 300, height: 100), scale: 1) { Text("label") }.buildScene().textRuns.first)
        var plain = run
        plain.font = run.font
        #expect(run.glyphs.shaped != nil && plain.glyphs.shaped == nil && plain == run)
        #expect(try atlas.prepare([run], scale: 1, device: device).changed)
        #expect(try !atlas.prepare([plain], scale: 1, device: device).changed)
    }

    /// A font can be registered between two equal scenes. Until then every text and number in it is a fallback.
    @Test(arguments: [false, true]) func aBatchWithAMissingFontIsNotUsedAgain(isNumber: Bool) async throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas(), slot = FrameBuffers()
        for family in ["NoSuchFont-Regular", "Menlo-Regular"] {
            let font = FontSpec(family: family, size: 12), stream = GPUNumericStream()
            let scene = await SwiftalEngine(viewport: Size2D(width: 300, height: 100), scale: 1) {
                if isNumber { NumericText(stream).font(font) } else { Text("label").font(font) }
            }.buildScene()
            let isMissing = family == "NoSuchFont-Regular"
            _ = try atlas.prepare(scene.textRuns, numericSlots: scene.numericTextSlots, scale: 1, device: device)
            #expect(try atlas.prepare(scene.textRuns, numericSlots: scene.numericTextSlots, scale: 1, device: device).changed == isMissing)
            _ = try slot.prepare(scene, serial: 1, spaceCount: 1, device: device, atlas: atlas)
            let reused = atlas.batchReuseCount
            _ = try slot.prepare(scene, serial: 2, spaceCount: 1, device: device, atlas: atlas)
            #expect(atlas.batchReuseCount == reused + (isMissing ? 0 : 1))
        }
    }

    @Test func twoSetsWithManyStylesStay() throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), atlas = GlyphAtlas()
        for round in 0..<6 {
            let runs = (0..<256).map { TextRun(text: "a", frame: Rect2D(width: 40, height: 20), lineLimit: 1 + $0 + round % 2 * 256) }
            _ = try atlas.prepare(runs, scale: 1, device: device)
        }
        #expect(atlas.shapeMissCount == 512)
    }
}

extension RenderCore {
    fileprivate func shapeCount() -> UInt64 { atlas.shapeMissCount }
}
