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
final class PrewarmedFontTable {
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
final class GlyphPage {
    /// Lives as long as the page or a submitted command that reads its texture. Counts the memory of replaced pages.
    final class Lease: Sendable {
        let bytes: Int
        init(bytes: Int) { self.bytes = bytes }
    }

    let texture: MTLTexture
    let scale: Float
    let lease: Lease

    init(_ texture: MTLTexture, scale: Float) {
        self.texture = texture
        self.scale = scale
        lease = Lease(bytes: texture.width * texture.height * (texture.pixelFormat == .rgba8Unorm ? 4 : 1))
    }
}

/// The glyph page and the shaped lines of one view. Only the `RenderCore` of the view uses it.
final class GlyphAtlas {
    private struct Key: Hashable {
        let font: CTFont
        let glyph: CGGlyph
    }
    private struct Entry {
        let offset, uv: SIMD4<Float>
    }
    private struct ShapedKey: Hashable {
        let text: String
        let font: FontSpec
        let width: Float
        let limit: Int?
        let mode: TextTruncationMode
        let spans: [Markdown.Span]
    }
    private struct ShapedGlyph {
        let font: CTFont
        let glyph: CGGlyph
        let intrinsicColor: Bool
        let x: CGFloat
        let y: CGFloat
    }
    private struct ShapedLine {
        let width: CGFloat
        let baseline: CGFloat
        let glyphs: [ShapedGlyph]
    }
    private enum Packing: Error { case full, needsColor }
    private var usesRGBA = false

    private static let minLines = 256
    private static let firstSide = 256

    private(set) var texture: MTLTexture?
    private var entries = [Key: Entry]()
    /// A full table becomes `olderLines`, and a line that is used again comes back.
    private var lines = [ShapedKey: [ShapedLine]](), olderLines = [ShapedKey: [ShapedLine]]()
    private var maxLines = minLines
    private let fonts = TextCaches()
    private(set) var page: GlyphPage?
    private struct WeakLease {
        weak var lease: GlyphPage.Lease?
    }
    private var leases = [WeakLease]()
    /// The page and older ones that a command still reads.
    var livePages: [GlyphPage.Lease] { leases.compactMap(\.lease) }
    private var side = firstSide
    /// The number of the frame that comes next, set by the owner.
    var frame: UInt64 = 0
    /// The frame that last cleared a full page.
    private var lastOverflow: UInt64?

    /// A glyph with a place on the page that `drawWaiting` still has to draw.
    private struct Cell {
        let key: Key
        let left, bottom: CGFloat
        let x, y, w, h: Int
    }
    private var waiting = [Cell]()
    private var x = 0, y = 0, shelf = 0
    /// The part that a smaller page filled before it grew. Shelves beside it start at `oldSide`.
    private var oldSide = 0, oldHeight = 0
    /// The rows of the texture that have pixels. The glyphs in `waiting` can have places below them.
    private var drawnHeight = 0
    private var scale: CGFloat = 0
    private var quads = [GlyphQuad]()
    private var runEnds = [Int]()
    private var lastRuns = [TextRun]()
    private var prewarmed = [NumericFontKey: PrewarmedFontTable]()
    private var lastNumericKeys = [NumericFontKey]()
    private var lastNumericTables = [PrewarmedFontTable]()
    var batchReuseCount: UInt64 = 0
    private(set) var shapedHitCount: UInt64 = 0
    private(set) var shapeMissCount: UInt64 = 0
    private(set) var glyphRasterMissCount: UInt64 = 0
    private(set) var glyphDrawCallCount: UInt64 = 0

    private func clear() {
        page = nil
        texture = nil
        entries.removeAll(keepingCapacity: true)
        waiting.removeAll(keepingCapacity: true)
        prewarmed.removeAll(keepingCapacity: true)
        lastRuns.removeAll(keepingCapacity: true)
        lastNumericKeys.removeAll(keepingCapacity: true)
        lastNumericTables.removeAll(keepingCapacity: true)
        x = 0
        y = 0
        shelf = 0
        oldSide = 0
        oldHeight = 0
        drawnHeight = 0
    }

    /// Frees everything but the shaped lines and the fonts.
    func release() {
        clear()
        entries = [:]
        waiting = []
        prewarmed = [:]
        lastRuns = []
        quads = []
        runEnds = []
        side = Self.firstSide
        usesRGBA = false
        lastOverflow = nil
    }

    /// Doubles the page and keeps the places of its glyphs, so nothing is drawn twice.
    private func grow() throws {
        guard side < 8192 else { throw MetalRenderError.allocation }
        side *= 2
        guard !entries.isEmpty else { return }
        // The largest page starts empty, because its shelves then leave the least space unused.
        if side == 8192 { return clear() }
        (oldSide, oldHeight) = (side / 2, max(oldHeight, y + shelf))
        (x, y, shelf) = (oldSide, 0, 0)
        entries = entries.mapValues { Entry(offset: $0.offset, uv: $0.uv / 2) }
        prewarmed.removeAll(keepingCapacity: true)
    }

    /// The texture for new glyphs. The GPU can still read a published one, so the first new glyph after that and a new
    /// size get a new texture with a copy of the drawn part.
    private func writableTexture(device: MTLDevice) throws -> MTLTexture {
        if let texture, page == nil, texture.width == side { return texture }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: usesRGBA ? .rgba8Unorm : .r8Unorm,
            width: side, height: side, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let next = device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        if let texture {
            // Small parts: each view copies on its own thread, and the heap keeps large blocks for a while.
            let width = texture.width, stride = width * (usesRGBA ? 4 : 1)
            let rows = max(8, 32768 / stride)
            try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: stride * rows) { bytes in
                guard let base = bytes.baseAddress else { throw MetalRenderError.allocation }
                for top in Swift.stride(from: 0, to: drawnHeight, by: rows) {
                    let region = MTLRegionMake2D(0, top, width, min(rows, drawnHeight - top))
                    texture.getBytes(base, bytesPerRow: stride, from: region, mipmapLevel: 0)
                    next.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: stride)
                }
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
            release()
            self.scale = CGFloat(scale)
        }
        maxLines = max(Self.minLines, runs.count)
        var hasOldGlyphs = !entries.isEmpty
        while true {
            quads.removeAll(keepingCapacity: true)
            runEnds.removeAll(keepingCapacity: true)
            var tables = [PrewarmedFontTable]()
            tables.reserveCapacity(numericKeys.count)
            do {
                for run in runs {
                    try append(run)
                    runEnds.append(quads.count)
                }
                for key in numericKeys {
                    tables.append(try prewarm(key, scale: scale))
                }
                try drawWaiting(device: device)
                if page == nil {
                    let next = GlyphPage(try writableTexture(device: device), scale: scale)
                    leases.removeAll { $0.lease == nil }
                    leases.append(WeakLease(lease: next.lease))
                    page = next
                }
                lastRuns = runs
                lastNumericKeys = numericKeys
                lastNumericTables = tables
                // Do not keep the lines of a much larger document.
                if keptLines > 4 * maxLines { (lines, olderLines) = ([:], [:]) }
                return (quads, runEnds, tables, true)
            } catch Packing.needsColor {
                // Repack once on the first color glyph. Plain-text pages stay single-channel.
                clear()
                usesRGBA = true
                hasOldGlyphs = false
            } catch Packing.full {
                // Rebuild the entire batch so no previously emitted UVs become stale.
                // A page that fills up again within 60 frames is too small for the texts that take turns in this view.
                let isCrowded = side < 1024 && lastOverflow.map { frame &- $0 < 60 } == true
                if side < 512 || !hasOldGlyphs || isCrowded {
                    do { try grow() } catch {
                        release()
                        throw error
                    }
                } else {
                    clear()
                    lastOverflow = frame
                    hasOldGlyphs = false
                }
            } catch {
                release()
                throw error
            }
        }
    }

    private func prewarm(_ key: NumericFontKey, scale: Float) throws -> PrewarmedFontTable {
        if let hit = prewarmed[key] { return hit }
        let baseFont = fonts.resolveFont(key.font).font
        let metrics = fonts.fixedCellMetrics(for: key.font)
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
            let entry = try place(Key(font: actualFont, glyph: glyph))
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
        // A font that is registered later must replace the fallback.
        if fonts.resolveFont(key.font).cacheable {
            if prewarmed.count >= 64 { prewarmed.removeAll(keepingCapacity: true) }
            prewarmed[key] = result
        }
        return result
    }

    private func shapedLines(for run: TextRun) -> [ShapedLine] {
        let key = ShapedKey(text: run.text, font: run.font, width: run.frame.width,
                            limit: run.lineLimit, mode: run.truncationMode, spans: run.spans)
        if let hit = lines[key] {
            shapedHitCount &+= 1
            return hit
        }
        if let hit = olderLines[key] {
            shapedHitCount &+= 1
            keep(hit, for: key, limit: 2 * maxLines)
            return hit
        }
        shapeMissCount &+= 1
        let layout = fonts.layout(run.text, font: run.font, width: run.frame.width,
                                  limit: run.lineLimit, mode: run.truncationMode, spans: run.spans)
        let result = layout.rows.map { row in
            let line = row.line
            var shapedGlyphs = [ShapedGlyph]()
            // Plain CF calls: the bridges to Swift arrays and dictionaries cost more than the rest of this loop.
            let runs = CTLineGetGlyphRuns(line)
            for index in 0..<CFArrayGetCount(runs) {
                let shaped = Unmanaged<CTRun>.fromOpaque(CFArrayGetValueAtIndex(runs, index)!).takeUnretainedValue()
                let count = CTRunGetGlyphCount(shaped)
                guard count > 0 else { continue }
                let key = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()
                let actual = Unmanaged<CTFont>.fromOpaque(CFDictionaryGetValue(CTRunGetAttributes(shaped), key)!)
                    .takeUnretainedValue()
                let intrinsic = CTFontGetSymbolicTraits(actual).contains(.traitColorGlyphs)
                shapedGlyphs.reserveCapacity(shapedGlyphs.count + count)
                withUnsafeTemporaryAllocation(of: CGGlyph.self, capacity: count) { glyphs in
                    withUnsafeTemporaryAllocation(of: CGPoint.self, capacity: count) { positions in
                        CTRunGetGlyphs(shaped, CFRange(), glyphs.baseAddress!)
                        CTRunGetPositions(shaped, CFRange(), positions.baseAddress!)
                        for i in 0..<count {
                            shapedGlyphs.append(ShapedGlyph(font: actual, glyph: glyphs[i], intrinsicColor: intrinsic,
                                                            x: positions[i].x, y: positions[i].y))
                        }
                    }
                }
            }
            return ShapedLine(width: row.width, baseline: row.baseline - CGFloat(layout.size.height) / 2,
                              glyphs: shapedGlyphs)
        }
        if layout.cacheable { keep(result, for: key, limit: maxLines) }
        return result
    }

    var keptLines: Int { lines.count + olderLines.count }

    /// Lines that come back have the larger limit. So two sets of texts that take turns both stay.
    private func keep(_ shaped: [ShapedLine], for key: ShapedKey, limit: Int) {
        if lines.count >= limit {
            olderLines = lines
            lines = [:]
        }
        lines[key] = shaped
    }

    private func append(_ run: TextRun) throws {
        for shaped in shapedLines(for: run) {
            try append(shaped, in: run)
        }
    }

    private func append(_ shaped: ShapedLine, in run: TextRun) throws {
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
            let entry = try place(Key(font: item.font, glyph: item.glyph))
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

    private func place(_ key: Key) throws -> Entry {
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
            y += shelf
            x = y < oldHeight ? oldSide : 0
            shelf = 0
        }
        // Too wide for the space beside the old part.
        if x + w > side, y < oldHeight { (x, y) = (0, oldHeight) }
        guard w <= side, y + h <= side else { throw Packing.full }
        waiting.append(Cell(key: key, left: left, bottom: bottom, x: x, y: y, w: w, h: h))
        let entry = Entry(offset: SIMD4(Float(left), -Float(top), Float(w), Float(h)),
                          uv: SIMD4(Float(x), Float(y), Float(w), Float(h)) / Float(side))
        x += w
        shelf = max(h, shelf)
        entries[key] = entry
        return entry
    }

    /// Draws the new glyphs of a batch together: one Core Text call for many glyphs takes half the time of a call for each.
    private func drawWaiting(device: MTLDevice) throws {
        guard !waiting.isEmpty else { return }
        let texture = try writableTexture(device: device), size = usesRGBA ? 4 : 1
        var rest = waiting[...]
        while let first = rest.first {
            var (left, top, right, bottom) = (first.x, first.y, first.x + first.w, first.y + first.h), count = 1
            for cell in rest.dropFirst() {
                let next = (min(left, cell.x), min(top, cell.y), max(right, cell.x + cell.w), max(bottom, cell.y + cell.h))
                // Small parts, as in `writableTexture`.
                guard cell.key.font == first.key.font, (next.2 - next.0) * (next.3 - next.1) * size <= 65536 else { break }
                (left, top, right, bottom) = next
                count += 1
            }
            let cells = rest.prefix(count), height = bottom - top
            rest = rest.dropFirst(count)
            guard let ctx = CGContext(data: nil, width: right - left, height: height, bitsPerComponent: 8,
                bytesPerRow: (right - left) * size,
                space: usesRGBA ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray(),
                bitmapInfo: usesRGBA ? CGImageAlphaInfo.premultipliedLast.rawValue : 0),
                let bytes = ctx.data else { throw MetalRenderError.allocation }
            ctx.clear(CGRect(x: 0, y: 0, width: right - left, height: height))
            ctx.setAllowsFontSmoothing(false)
            ctx.setFillColor(gray: 1, alpha: 1)
            // The first glyph is at the origin of the context, else an emoji can be a pixel lower.
            func origin(_ cell: Cell) -> CGPoint {
                CGPoint(x: CGFloat(cell.x - left) - cell.left, y: CGFloat(bottom - cell.y - cell.h) - cell.bottom)
            }
            let start = origin(first)
            ctx.translateBy(x: start.x, y: start.y)
            ctx.scaleBy(x: scale, y: scale)
            let origins = cells.map { CGPoint(x: (origin($0).x - start.x) / scale, y: (origin($0).y - start.y) / scale) }
            CTFontDrawGlyphs(first.key.font, cells.map(\.key.glyph), origins, count, ctx)
            glyphDrawCallCount &+= 1
            for cell in cells {
                texture.replace(region: MTLRegionMake2D(cell.x, cell.y, cell.w, cell.h), mipmapLevel: 0,
                                withBytes: bytes + (cell.y - top) * ctx.bytesPerRow + (cell.x - left) * size, bytesPerRow: ctx.bytesPerRow)
            }
        }
        drawnHeight = max(oldHeight, y + shelf)
        // The first batch of a large document has thousands of cells, and later ones only a few.
        waiting = []
    }
}
