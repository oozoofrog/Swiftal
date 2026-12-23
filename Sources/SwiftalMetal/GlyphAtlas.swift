import CoreText
import Foundation
import Metal
import SwiftalCore

struct GlyphQuad {
    var frame, clip, color, uv: SIMD4<Float>
    var scrollGroup: UInt32
    var intrinsicColor: UInt32 = 0

    static let empty = GlyphQuad(frame: .zero, clip: .zero, color: .zero, uv: .zero, scrollGroup: 0, intrinsicColor: 0)
}

struct PrewarmedGlyph: Sendable {
    let offset, uv: SIMD4<Float>
    let advance: Float
    let intrinsicColor: Bool
}

struct NumericFontKey: Hashable, Sendable {
    let font: FontSpec
    let charset: String
}

/// Immutable O(1) lookup table for pre-warmed numeric slot glyphs on a published `GlyphPage`.
final class PrewarmedFontTable: @unchecked Sendable {
    let scale: Float
    let cellAdvance: Float
    let baselineFromMidY: Float
    let glyphs: [UInt16: PrewarmedGlyph]

    init(scale: Float, cellAdvance: Float, baselineFromMidY: Float, glyphs: [UInt16: PrewarmedGlyph]) {
        self.scale = scale
        self.cellAdvance = cellAdvance
        self.baselineFromMidY = baselineFromMidY
        self.glyphs = glyphs
    }
}

/// Never mutated after publication. Flight slots keep only weak references.
/// Each submitted command holds its page through GPU completion.
final class GlyphPage: @unchecked Sendable {
    let texture: MTLTexture
    let scale: Float

    init(_ texture: MTLTexture, scale: Float) {
        self.texture = texture
        self.scale = scale
    }
}

/// All packing and shaping is serialized by the owning context.
final class GlyphAtlas {
    private struct Key: Hashable {
        let font: CTFont
        let glyph: CGGlyph
    }
    private struct Entry {
        let offset, uv: SIMD4<Float>
    }
    fileprivate struct ShapedKey: Hashable {
        let text: String
        let font: FontSpec
        let width: Float
        let limit: Int?
        let mode: TextTruncationMode
        let spans: [Markdown.Span]
    }
    fileprivate struct ShapedGlyph {
        let font: CTFont
        let glyph: CGGlyph
        let intrinsicColor: Bool
        let x: CGFloat
        let y: CGFloat
    }
    fileprivate struct ShapedLine {
        let width: CGFloat
        let baseline: CGFloat
        let glyphs: [ShapedGlyph]
    }
    private enum Packing: Error { case full, needsColor }
    private var usesRGBA = false
    private var stride: Int { side * (usesRGBA ? 4 : 1) }

    private static let maxShapedEntries = 512

    private(set) var texture: MTLTexture?
    private var entries = [Key: Entry]()
    final class Lines {
        fileprivate var cache = [ShapedKey: [ShapedLine]]()
        fileprivate let text = TextCaches()
    }
    private let lines: Lines
    private(set) var page: GlyphPage?
    private var side = 512

    init(lines: Lines = Lines()) { self.lines = lines }

    private var x = 0, y = 0, shelf = 0
    private var scale: CGFloat = 0
    private var quads = [GlyphQuad]()
    private var runEnds = [Int]()
    private var lastRuns = [TextRun]()
    private var prewarmed = [NumericFontKey: PrewarmedFontTable]()
    private var lastNumericKeys = [NumericFontKey]()
    private var lastNumericTables = [PrewarmedFontTable]()
    private(set) var batchReuseCount: UInt64 = 0
    private(set) var shapedHitCount: UInt64 = 0
    private(set) var shapeMissCount: UInt64 = 0
    private(set) var glyphRasterMissCount: UInt64 = 0

    private func clear() {
        page = nil
        texture = nil
        entries.removeAll(keepingCapacity: true)
        prewarmed.removeAll(keepingCapacity: true)
        lastRuns.removeAll(keepingCapacity: true)
        lastNumericKeys.removeAll(keepingCapacity: true)
        lastNumericTables.removeAll(keepingCapacity: true)
        x = 0
        y = 0
        shelf = 0
    }

    /// Clone only on the first new visible glyph in a batch. Reads of the
    /// published shared texture can overlap GPU reads, never GPU writes.
    private func writableTexture(device: MTLDevice) throws -> MTLTexture {
        if let texture, page == nil { return texture }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: usesRGBA ? .rgba8Unorm : .r8Unorm,
            width: side, height: side, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let next = device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        if let page {
            let region = MTLRegionMake2D(0, 0, side, side)
            try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: stride * side) { bytes in
                guard let base = bytes.baseAddress else { throw MetalRenderError.allocation }
                page.texture.getBytes(base, bytesPerRow: stride, from: region, mipmapLevel: 0)
                next.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: stride)
            }
        }
        page = nil
        texture = next
        return next
    }

    /// `runEnds[i]` is the number of quads emitted for `runs[0...i]`, used to draw text in z bands.
    func prepare(_ runs: [TextRun], numericSlots: [NumericTextSlot] = [], scale: Float, device: MTLDevice)
        throws -> (quads: [GlyphQuad], runEnds: [Int], numericTables: [PrewarmedFontTable], changed: Bool) {
        let numericKeys = numericSlots.map { NumericFontKey(font: $0.font, charset: $0.charset) }
        if texture != nil, page != nil, self.scale == CGFloat(scale),
           runs == lastRuns, numericKeys == lastNumericKeys {
            batchReuseCount &+= 1
            return (quads, runEnds, lastNumericTables, false)
        }
        // Invalidate lastRuns before mutating quads so a mid-batch allocation error never leaves a stale hit.
        lastRuns.removeAll(keepingCapacity: true)
        lastNumericKeys.removeAll(keepingCapacity: true)
        lastNumericTables.removeAll(keepingCapacity: true)
        if self.scale != CGFloat(scale) {
            clear()
            self.scale = CGFloat(scale)
        }
        var retryEmpty = !entries.isEmpty
        while true {
            quads.removeAll(keepingCapacity: true)
            runEnds.removeAll(keepingCapacity: true)
            var tables = [PrewarmedFontTable]()
            tables.reserveCapacity(numericKeys.count)
            do {
                for run in runs {
                    try append(run, device: device)
                    runEnds.append(quads.count)
                }
                for key in numericKeys {
                    tables.append(try prewarm(key, scale: scale, device: device))
                }
                if page == nil { page = GlyphPage(try writableTexture(device: device), scale: scale) }
                lastRuns = runs
                lastNumericKeys = numericKeys
                lastNumericTables = tables
                return (quads, runEnds, tables, true)
            } catch Packing.needsColor {
                // Repack once on the first color glyph. Plain-text pages stay single-channel.
                clear()
                usesRGBA = true
                retryEmpty = false
            } catch Packing.full {
                // Rebuild the entire batch so no previously emitted UVs become stale.
                clear()
                if !retryEmpty {
                    guard side < 8192 else { throw MetalRenderError.allocation }
                    side *= 2
                    texture = nil
                }
                retryEmpty = false
            }
        }
    }

    private func prewarm(_ key: NumericFontKey, scale: Float, device: MTLDevice) throws -> PrewarmedFontTable {
        if let hit = prewarmed[key] { return hit }
        let baseFont = lines.text.resolveFont(key.font).font
        let metrics = lines.text.fixedCellMetrics(for: key.font)
        var table = [UInt16: PrewarmedGlyph]()
        var seen = Set<UInt16>()
        for codeUnit in key.charset.utf16 {
            guard seen.insert(codeUnit).inserted else { continue }
            var cu = codeUnit
            var glyph: CGGlyph = 0
            var actualFont = baseFont
            if !CTFontGetGlyphsForCharacters(baseFont, &cu, &glyph, 1) || glyph == 0 {
                let single = String(utf16CodeUnits: &cu, count: 1) as CFString
                let fallback = CTFontCreateForString(baseFont, single, CFRange(location: 0, length: 1))
                var fallbackGlyph: CGGlyph = 0
                if CTFontGetGlyphsForCharacters(fallback, &cu, &fallbackGlyph, 1), fallbackGlyph != 0 {
                    actualFont = fallback
                    glyph = fallbackGlyph
                }
            }
            guard glyph != 0 else { continue }
            let intrinsic = CTFontGetSymbolicTraits(actualFont).contains(.traitColorGlyphs)
            if intrinsic && !usesRGBA { throw Packing.needsColor }
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(actualFont, .horizontal, &glyph, &advance, 1)
            let entry = try rasterize(Key(font: actualFont, glyph: glyph), device: device)
            table[codeUnit] = PrewarmedGlyph(
                offset: entry.offset,
                uv: entry.uv,
                advance: max(0, Float(advance.width) + key.font.tracking),
                intrinsicColor: intrinsic
            )
        }
        let result = PrewarmedFontTable(
            scale: scale,
            cellAdvance: metrics.advance,
            baselineFromMidY: metrics.baselineFromMidY,
            glyphs: table
        )
        prewarmed[key] = result
        return result
    }

    private func shapedLines(for run: TextRun) -> [ShapedLine] {
        let key = ShapedKey(text: run.text, font: run.font, width: run.frame.width,
                            limit: run.lineLimit, mode: run.truncationMode, spans: run.spans)
        if let hit = lines.cache[key] {
            shapedHitCount &+= 1
            return hit
        }
        shapeMissCount &+= 1
        let layout = lines.text.layout(run.text, font: run.font, width: run.frame.width,
                                       limit: run.lineLimit, mode: run.truncationMode, spans: run.spans)
        let result = layout.rows.map { row in
            let line = row.line
            var shapedGlyphs = [ShapedGlyph]()
            for shaped in CTLineGetGlyphRuns(line) as! [CTRun] {
                let attributes = CTRunGetAttributes(shaped) as NSDictionary
                let actual = attributes[kCTFontAttributeName] as! CTFont
                let intrinsic = CTFontGetSymbolicTraits(actual).contains(.traitColorGlyphs)
                let count = CTRunGetGlyphCount(shaped)
                guard count > 0 else { continue }
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(shaped, CFRange(), &glyphs)
                CTRunGetPositions(shaped, CFRange(), &positions)
                shapedGlyphs.reserveCapacity(shapedGlyphs.count + count)
                for i in glyphs.indices {
                    shapedGlyphs.append(ShapedGlyph(font: actual, glyph: glyphs[i], intrinsicColor: intrinsic,
                                                     x: positions[i].x, y: positions[i].y))
                }
            }
            return ShapedLine(width: row.width, baseline: row.baseline - CGFloat(layout.size.height) / 2,
                              glyphs: shapedGlyphs)
        }
        if layout.cacheable {
            if lines.cache.count >= Self.maxShapedEntries { lines.cache.removeAll(keepingCapacity: true) }
            lines.cache[key] = result
        }
        return result
    }

    private func append(_ run: TextRun, device: MTLDevice) throws {
        for shaped in shapedLines(for: run) {
            try append(shaped, in: run, device: device)
        }
    }

    private func append(_ shaped: ShapedLine, in run: TextRun, device: MTLDevice) throws {
        let slack = CGFloat(run.frame.width) - shaped.width
        let alignment: CGFloat = switch run.alignment {
        case .leading: 0
        case .center: slack / 2
        case .trailing: slack
        }
        let left = CGFloat(run.frame.x) + alignment
        let baseline = CGFloat(run.frame.midY) + shaped.baseline
        let color = run.color.opacity(run.opacity).simd
        let clip = run.clipRect.vector
        let scaleFloat = Float(scale)
        for item in shaped.glyphs {
            let intrinsic = item.intrinsicColor
            if intrinsic && !usesRGBA { throw Packing.needsColor }
            let entry = try rasterize(Key(font: item.font, glyph: item.glyph), device: device)
            guard entry.offset.z > 0 else { continue }
            let px = ((left + item.x) * scale).rounded()
            let py = ((baseline - item.y) * scale).rounded()
            let frame = (entry.offset + SIMD4(Float(px), Float(py), 0, 0)) / scaleFloat
            // Crop in content coordinates before applying the stationary viewport clip.
            let crop = Rect2D(x: frame.x, y: frame.y, width: frame.z, height: frame.w).intersected(with: run.frame).vector
            guard crop.z > 0, crop.w > 0 else { continue }
            let ratio = SIMD4(entry.uv.z, entry.uv.w, entry.uv.z, entry.uv.w) / SIMD4(frame.z, frame.w, frame.z, frame.w)
            let uv = entry.uv + (crop - frame) * ratio
            quads.append(GlyphQuad(frame: crop, clip: clip, color: intrinsic ? SIMD4(1, 1, 1, color.w) : color,
                                   uv: uv, scrollGroup: min(run.scrollGroup, 0xFFFF), intrinsicColor: intrinsic ? 1 : 0))
        }
    }

    private func rasterize(_ key: Key, device: MTLDevice) throws -> Entry {
        if let hit = entries[key] { return hit }
        glyphRasterMissCount &+= 1
        var glyph = key.glyph
        let box = CTFontGetBoundingRectsForGlyphs(key.font, .horizontal, &glyph, nil, 1)
        if box.isEmpty { return Entry(offset: .zero, uv: .zero) }
        let left = floor(box.minX * scale) - 1
        let top = ceil(box.maxY * scale) + 1
        let bottom = floor(box.minY * scale) - 1
        let w = Int(ceil(box.maxX * scale) + 1 - left), h = Int(top - bottom)
        if x + w > side {
            x = 0
            y += shelf
            shelf = 0
        }
        guard w <= side, y + h <= side else { throw Packing.full }
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: usesRGBA ? 4 * w : w,
            space: usesRGBA ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray(),
            bitmapInfo: usesRGBA ? CGImageAlphaInfo.premultipliedLast.rawValue : 0),
            let bytes = ctx.data else { throw MetalRenderError.allocation }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setAllowsFontSmoothing(false)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.translateBy(x: -left, y: -bottom)
        ctx.scaleBy(x: scale, y: scale)
        var origin = CGPoint.zero
        CTFontDrawGlyphs(key.font, &glyph, &origin, 1, ctx)
        try writableTexture(device: device).replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0,
                         withBytes: bytes, bytesPerRow: ctx.bytesPerRow)
        let entry = Entry(offset: SIMD4(Float(left), -Float(top), Float(w), Float(h)),
                          uv: SIMD4(Float(x), Float(y), Float(w), Float(h)) / Float(side))
        x += w
        shelf = max(h, shelf)
        entries[key] = entry
        return entry
    }
}
