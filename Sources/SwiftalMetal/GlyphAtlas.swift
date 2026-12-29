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
        /// Views can share a texture.
        let texture: ObjectIdentifier
        init(_ texture: MTLTexture) {
            bytes = texture.width * texture.height * (texture.pixelFormat == .rgba8Unorm ? 4 : 1)
            self.texture = ObjectIdentifier(texture)
        }
    }

    let texture: MTLTexture
    let scale: Float
    let lease: Lease

    init(_ texture: MTLTexture, scale: Float) {
        self.texture = texture
        self.scale = scale
        lease = Lease(texture)
    }
}

/// The glyph page and the shaped lines of one view, for another view that opens with the same texts. Nothing changes them:
/// the tables are values, fonts are immutable, and a published page gets no new glyphs.
struct SharedTexts: @unchecked Sendable {
    fileprivate let lines: GlyphAtlas.Lines
    fileprivate let glyphs: GlyphAtlas.Glyphs?
}

/// The glyph page and the shaped lines of one view. Only the `RenderCore` of the view uses it.
final class GlyphAtlas {
    fileprivate struct Key: Hashable {
        let font: CTFont
        let glyph: CGGlyph
    }
    fileprivate struct Entry {
        let offset, uv: SIMD4<Float>
    }
    /// The shaped lines of the last texts. A view has many texts in few styles, so a text refers to its style by number:
    /// a key takes 32 bytes instead of 96, and most lookups hash no font.
    fileprivate struct Lines {
        private struct Style: Hashable {
            let font: FontSpec
            let limit: Int?
            let mode: TextTruncationMode
        }
        struct Key: Hashable {
            let text: String
            let width: Float
            let style: UInt32
            let spans: [Markdown.Span]

            /// Two forms of `é` are equal strings, but the ranges of the spans count UTF-16 units.
            static func == (a: Self, b: Self) -> Bool {
                a.style == b.style && a.width == b.width && a.text == b.text
                    && a.spans == b.spans && (a.spans.isEmpty || a.text.utf16.elementsEqual(b.text.utf16))
            }
        }
        /// A full table becomes `older`, and a text that is used again comes back.
        private var table = [Key: ShapedText](), older = [Key: ShapedText]()
        private var styles = [Style: UInt32]()
        /// The styles of the last lookups. A row of a list often has two or three.
        private var recent = [(style: Style, number: UInt32)]()
        private var oldest = 0

        var count: Int { table.count + older.count }

        mutating func key(for run: TextRun) -> Key {
            let style = Style(font: run.font, limit: run.lineLimit, mode: run.truncationMode)
            let number: UInt32
            if let hit = recent.first(where: { $0.style == style }) {
                number = hit.number
            } else {
                if let known = styles[style] {
                    number = known
                } else {
                    number = UInt32(styles.count)
                    styles[style] = number
                }
                if recent.count < 4 { recent.append((style, number)) } else { recent[oldest] = (style, number) }
                oldest = (oldest + 1) % 4
            }
            return Key(text: run.text, width: run.frame.width, style: number, spans: run.spans)
        }

        /// Texts that come back have the larger limit. So two sets of texts that take turns both stay.
        mutating func lines(for key: Key, limit: Int) -> ShapedText? {
            if let hit = table[key] { return hit }
            guard let hit = older[key] else { return nil }
            keep(hit, for: key, limit: 2 * limit)
            return hit
        }

        mutating func keep(_ shaped: ShapedText, for key: Key, limit: Int) {
            if table.count >= limit {
                swap(&table, &older)
                // The next texts use the same block again, unless it is much too large.
                if table.capacity > 4 * limit { table = [:] } else { table.removeAll(keepingCapacity: true) }
            }
            table[key] = shaped
        }

        /// Keeps `limit` texts of a view that showed many more, and no styles that an animated font left behind. The texts
        /// never have more than `4 * limit` styles.
        mutating func trim(to limit: Int) {
            if max(count, styles.count) > 4 * limit { self = Lines() }
        }
    }
    /// The texture of a published page and the places on it. Not the page itself: its lease counts for its own view.
    fileprivate struct Glyphs {
        let texture: MTLTexture
        let scale: Float
        let entries: [Key: Entry]
        let x, y, shelf, oldSide, oldHeight, drawnHeight: Int
    }
    private enum Packing: Error { case full, needsColor }
    private var usesRGBA = false
    /// The view prepared a batch. Before that, everything here comes from other views.
    private var isUsed = false

    private static let minLines = 256
    private static let firstSide = 256

    private(set) var texture: MTLTexture?
    private var entries = [Key: Entry]()
    private var lines = Lines()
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
    /// Core Text makes the outline of a glyph for its box and keeps a few hundred of them for all threads. Six views that
    /// each asked for 160 boxes before they drew made most outlines twice.
    private static let maxWaiting = 64
    private var x = 0, y = 0, shelf = 0
    /// The part that a smaller page filled before it grew. Shelves beside it start at `oldSide`.
    private var oldSide = 0, oldHeight = 0
    /// The rows of the texture that have pixels. The glyphs in `waiting` can have places below them.
    private var drawnHeight = 0
    /// `entries` also has the glyphs without pixels, which need no place.
    private var hasGlyphs: Bool { drawnHeight > 0 || !waiting.isEmpty }
    private var scale: CGFloat = 0
    private var quads = [GlyphQuad]()
    private var runEnds = [Int]()
    private var lastRuns = [TextRun]()
    /// The last batch shows a fallback for a font that is not registered yet. It must not be used again.
    private(set) var hasMissingFont = false
    private var prewarmed = [NumericFontKey: PrewarmedFontTable]()
    private var lastNumericKeys = [NumericFontKey]()
    private var lastNumericTables = [PrewarmedFontTable]()
    var batchReuseCount: UInt64 = 0
    private(set) var shapedHitCount: UInt64 = 0
    private(set) var shapeMissCount: UInt64 = 0
    private(set) var glyphRasterMissCount: UInt64 = 0
    private(set) var glyphDrawCallCount: UInt64 = 0
    private(set) var glyphUploadCount: UInt64 = 0

    /// A page above 1 MB stays with its view, because one new glyph copies it. A page with colors would make every page of
    /// a view without emoji four times as large.
    func share() -> SharedTexts? {
        var glyphs: Glyphs?
        if let page, waiting.isEmpty, !usesRGBA, page.lease.bytes <= 1 << 20 {
            glyphs = Glyphs(texture: page.texture, scale: page.scale, entries: entries, x: x, y: y, shelf: shelf,
                            oldSide: oldSide, oldHeight: oldHeight, drawnHeight: drawnHeight)
        }
        return glyphs == nil && keptLines == 0 ? nil : SharedTexts(lines: lines, glyphs: glyphs)
    }

    /// Call it before the first batch, once for each other view. The largest tables stay.
    func adopt(_ texts: SharedTexts) {
        if texts.lines.count > keptLines { lines = texts.lines }
        guard let glyphs = texts.glyphs, glyphs.entries.count > entries.count else { return }
        let page = GlyphPage(glyphs.texture, scale: glyphs.scale)
        (self.page, texture, side, scale) = (page, page.texture, page.texture.width, CGFloat(page.scale))
        entries = glyphs.entries
        (x, y, shelf) = (glyphs.x, glyphs.y, glyphs.shelf)
        (oldSide, oldHeight, drawnHeight) = (glyphs.oldSide, glyphs.oldHeight, glyphs.drawnHeight)
        leases = [WeakLease(lease: page.lease)]
    }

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

    /// Frees everything but the fonts and the shaped lines of this view.
    func release() {
        releaseGlyphs()
        if !isUsed { lines = Lines() }
    }

    private func releaseGlyphs() {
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
        guard hasGlyphs else { return }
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
            releaseGlyphs()
            self.scale = CGFloat(scale)
        }
        maxLines = max(Self.minLines, runs.count)
        lines.trim(to: maxLines)
        var hasOldGlyphs = hasGlyphs
        while true {
            quads.removeAll(keepingCapacity: true)
            runEnds.removeAll(keepingCapacity: true)
            var tables = [PrewarmedFontTable]()
            tables.reserveCapacity(numericKeys.count)
            hasMissingFont = false
            do {
                for run in runs {
                    try append(run, device: device)
                    runEnds.append(quads.count)
                }
                for key in numericKeys {
                    tables.append(try prewarm(key, scale: scale, device: device))
                }
                try drawWaiting(device: device)
                if page == nil {
                    let next = GlyphPage(try writableTexture(device: device), scale: scale)
                    leases.removeAll { $0.lease == nil }
                    leases.append(WeakLease(lease: next.lease))
                    page = next
                }
                if !hasMissingFont { (lastRuns, lastNumericKeys, lastNumericTables) = (runs, numericKeys, tables) }
                isUsed = true
                return (quads, runEnds, tables, true)
            } catch Packing.needsColor {
                // Repack once on the first color glyph. Plain-text pages stay single-channel.
                clear()
                // The page of another view can be larger than this one needs.
                if !isUsed { side = Self.firstSide }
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
                    if isUsed { lastOverflow = frame } else { side = Self.firstSide }
                    hasOldGlyphs = false
                }
            } catch {
                release()
                throw error
            }
        }
    }

    private func prewarm(_ key: NumericFontKey, scale: Float, device: MTLDevice) throws -> PrewarmedFontTable {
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
            let entry = try place(Key(font: actualFont, glyph: glyph), device: device)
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
        } else {
            hasMissingFont = true
        }
        return result
    }

    /// Only a text without glyphs from a layout pass is shaped here: one of a `Canvas`, a long one, or one of a scene that
    /// a client made.
    private func shaped(_ run: TextRun) -> ShapedText {
        if let shaped = run.glyphs.shaped, shaped.fits(run.frame.width) {
            shapedHitCount &+= 1
            return shaped
        }
        let key = lines.key(for: run)
        if let hit = lines.lines(for: key, limit: maxLines) {
            shapedHitCount &+= 1
            return hit
        }
        shapeMissCount &+= 1
        let width = run.frame.width
        let layout = fonts.layout(run.text, font: run.font, width: width,
                                  limit: run.lineLimit, mode: run.truncationMode, spans: run.spans)
        let shaped = ShapedText(layout.rows, height: layout.size.height, minWidth: width, maxWidth: width)
        if layout.cacheable { lines.keep(shaped, for: key, limit: maxLines) } else { hasMissingFont = true }
        return shaped
    }

    var keptLines: Int { lines.count }

    private func append(_ run: TextRun, device: MTLDevice) throws {
        let shaped = shaped(run)
        let color = run.color.opacity(run.opacity).simd
        let clip = run.clipRect.vector
        let scaleFloat = Float(scale)
        try shaped.withGlyphs { glyphs in
            guard let first = glyphs.first else { return }
            var next = 0, faceIndex = first.face, face = shaped.face(first.face)
            for index in 0..<shaped.lineCount {
                let line = shaped.line(index)
                let slack = CGFloat(run.frame.width) - line.width
                let alignment: CGFloat = switch run.alignment {
                case .leading: 0
                case .center: slack / 2
                case .trailing: slack
                }
                let left = CGFloat(run.frame.x) + alignment
                let baseline = CGFloat(run.frame.midY) + line.baseline
                for item in glyphs[next..<line.end] {
                    if item.face != faceIndex { (faceIndex, face) = (item.face, shaped.face(item.face)) }
                    if face.hasColor && !usesRGBA { throw Packing.needsColor }
                    let entry = try place(Key(font: face.font, glyph: item.glyph), device: device)
                    guard entry.offset.z > 0 else { continue }
                    let px = ((left + item.x) * scale).rounded()
                    let py = ((baseline - item.y) * scale).rounded()
                    let frame = (entry.offset + SIMD4(Float(px), Float(py), 0, 0)) / scaleFloat
                    // Crop in content coordinates before applying the stationary viewport clip.
                    let crop = Rect2D(x: frame.x, y: frame.y, width: frame.z, height: frame.w).intersected(with: run.frame).vector
                    guard crop.z > 0, crop.w > 0 else { continue }
                    let ratio = SIMD4(entry.uv.z, entry.uv.w, entry.uv.z, entry.uv.w) / SIMD4(frame.z, frame.w, frame.z, frame.w)
                    let uv = entry.uv + (crop - frame) * ratio
                    quads.append(GlyphQuad(frame: crop, clip: clip, color: face.hasColor ? SIMD4(1, 1, 1, color.w) : color,
                                           uv: uv, scrollGroup: min(run.scrollGroup, 0xFFFF), intrinsicColor: face.hasColor ? 1 : 0))
                }
                next = line.end
            }
        }
    }

    private func place(_ key: Key, device: MTLDevice) throws -> Entry {
        if let hit = entries[key] { return hit }
        glyphRasterMissCount &+= 1
        var glyph = key.glyph
        let box = CTFontGetBoundingRectsForGlyphs(key.font, .horizontal, &glyph, nil, 1)
        if box.isEmpty {
            let blank = Entry(offset: .zero, uv: .zero)
            entries[key] = blank
            return blank
        }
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
        // Only now, because a full page is thrown away or copied to a larger one.
        if waiting.count == Self.maxWaiting { try drawWaiting(device: device) }
        waiting.append(Cell(key: key, left: left, bottom: bottom, x: x, y: y, w: w, h: h))
        let entry = Entry(offset: SIMD4(Float(left), -Float(top), Float(w), Float(h)),
                          uv: SIMD4(Float(x), Float(y), Float(w), Float(h)) / Float(side))
        x += w
        shelf = max(h, shelf)
        entries[key] = entry
        return entry
    }

    /// Draws new glyphs of a batch together: one Core Text call for many glyphs takes half the time of a call for each.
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
            // One upload for the new glyphs of a shelf, because all views wait for the same queue of the driver. The part as a
            // whole can cover older glyphs at the start of its first shelf.
            var uploads = cells
            while let start = uploads.first {
                let row = uploads.prefix { $0.y == start.y }
                uploads = uploads.dropFirst(row.count)
                let end = row.reduce((x: 0, height: 0)) { (max($0.x, $1.x + $1.w), max($0.height, $1.h)) }
                texture.replace(region: MTLRegionMake2D(start.x, start.y, end.x - start.x, end.height), mipmapLevel: 0,
                                withBytes: bytes + (start.y - top) * ctx.bytesPerRow + (start.x - left) * size, bytesPerRow: ctx.bytesPerRow)
                glyphUploadCount &+= 1
            }
        }
        drawnHeight = max(oldHeight, y + shelf)
        waiting.removeAll(keepingCapacity: true)
    }
}
