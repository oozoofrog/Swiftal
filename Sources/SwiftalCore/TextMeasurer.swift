import CoreGraphics
import CoreText
import Foundation
#if canImport(AppKit)
import AppKit
#endif

public enum TextTruncationMode: Sendable, Hashable { case none, tail, middle }

public protocol TextMeasurer: Sendable {
    func measure(_ text: String, font: FontSpec, maxWidth: Float?) -> Size2D
    func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                 truncationMode: TextTruncationMode) -> Size2D
}

extension TextMeasurer {
    public func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                        truncationMode: TextTruncationMode) -> Size2D {
        var size = measure(text, font: font, maxWidth: maxWidth)
        if let lineLimit {
            size.height = min(size.height, Float(max(1, lineLimit)) * measure("M", font: font, maxWidth: nil).height)
        }
        return size
    }
}

/// CoreText measurer without state of its own. Calls from `body` and the layout pass use the caches of the
/// engine's layout domain. Any other call shapes the text again, so keep the result.
public final class CoreTextMeasurer: TextMeasurer {
    public static let shared = CoreTextMeasurer()

    public init() {}

    public func measure(_ text: String, font: FontSpec, maxWidth: Float? = nil) -> Size2D {
        measure(text, font: font, maxWidth: maxWidth, lineLimit: nil)
    }

    public func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                        truncationMode: TextTruncationMode = .tail) -> Size2D {
        measured(text, font: font, maxWidth: maxWidth, lineLimit: lineLimit, truncationMode: truncationMode).size
    }

    package func measured(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                          truncationMode: TextTruncationMode = .tail) -> MeasuredText {
        guard let domain = LayoutDomain.current else {
            let layout = TextCaches().layout(text, font: font, width: maxWidth, limit: lineLimit, mode: truncationMode)
            return MeasuredText(size: layout.size, overflows: layout.overflows)
        }
        return domain.assumeIsolated {
            $0.text.measured(text, font: font, maxWidth: maxWidth, lineLimit: lineLimit, truncationMode: truncationMode)
        }
    }

    public struct FixedCellMetrics: Equatable, Sendable {
        public let advance: Float
        public let lineHeight: Float
        public let baselineFromMidY: Float

        public init(advance: Float, lineHeight: Float, baselineFromMidY: Float) {
            self.advance = advance
            self.lineHeight = lineHeight
            self.baselineFromMidY = baselineFromMidY
        }
    }

    /// Fixed tabular digit cell advance and single-line vertical metrics for `spec`.
    public static func fixedCellMetrics(for spec: FontSpec) -> FixedCellMetrics {
        withCaches { $0.fixedCellMetrics(for: spec) }
    }

    public static func makeCTFont(_ spec: FontSpec) -> CTFont {
        withCaches { SharedFont(font: $0.resolveFont(spec).font) }.font
    }

    /// A `CTFont` never changes.
    private struct SharedFont: @unchecked Sendable {
        let font: CTFont
    }

    private static func withCaches<Result: Sendable>(_ body: @Sendable (TextCaches) -> Result) -> Result {
        if let domain = LayoutDomain.current { return domain.assumeIsolated { body($0.text) } }
        return body(TextCaches())
    }
}

extension FontSpec {
    /// The width of `text` on one line in this font.
    public func width(of text: String) -> Float { CoreTextMeasurer.shared.measure(text, font: self).width }

    /// This font, made smaller until `text` fits on one line of `width` points. It gets no smaller than
    /// `size * minimumScaleFactor`, so a text can still be too long. Use it when a drawing depends on the size of the
    /// text, such as a plate around a name. `PrimitiveEmitter.text` and `minimumScaleFactor(_:)` scale for you.
    public func scaled(toFit text: String, width: Float, minimumScaleFactor: Float) -> FontSpec {
        scaled(width: width, lineLimit: 1, minimumScaleFactor: minimumScaleFactor) {
            CoreTextMeasurer.shared.measured(text, font: $0, maxWidth: $1, lineLimit: $2)
        }
    }

    /// Sizes differ by quarter points, so texts of about the same length share their glyphs.
    package func scaled(width: Float, lineLimit: Int, minimumScaleFactor: Float,
                        measure: (FontSpec, _ maxWidth: Float?, _ lineLimit: Int?) -> MeasuredText) -> FontSpec {
        let least = max(1, size * minimumScaleFactor)
        // No screen shows a font of a million points, and its steps would not fit into an `Int`.
        guard minimumScaleFactor < 1, least < size, size < 1_000_000, width > 0, width.isFinite else { return self }
        func font(_ step: Int) -> FontSpec {
            var font = self
            font.size = max(least, size - Float(step) * 0.25)
            return font
        }
        var low = 1, high = Int(((size - least) * 4).rounded(.up))
        if lineLimit <= 1 {
            func excess(_ font: FontSpec) -> Float { measure(font, nil, 1).size.width - width }
            let natural = excess(self) + width
            guard natural > width else { return self }
            // Glyph widths are almost in proportion to the size, so the first step is seldom far off.
            low = min(high, max(1, Int(size * (1 - width / natural) * 4)))
            if excess(font(low)) <= 0 {
                // Widths are whole points, so the step of a short text can be too far.
                while low > 1, excess(font(low - 1)) <= 0 { low -= 1 }
            } else {
                low = min(high, low + 1)
                while low < high, excess(font(low)) > 0 { low += 1 }
            }
        } else {
            func fits(_ font: FontSpec) -> Bool {
                let whole = measure(font, width, nil)
                return !whole.overflows && whole.size.height <= measure(font, width, lineLimit).size.height
            }
            if fits(self) { return self }
            while low < high {
                let middle = (low + high) / 2
                if fits(font(middle)) { high = middle } else { low = middle + 1 }
            }
        }
        return font(low)
    }
}

/// The size of a text, and its glyphs if the text is short.
package struct MeasuredText: Sendable {
    package enum Glyphs: Sendable {
        case shaped(ShapedText)
        /// A long text, or one whose lines can end at another place in its frame.
        case unknown
        /// The font of the text is not registered yet. No cache keeps such a text.
        case missingFont
    }

    package let size: Size2D
    package let glyphs: Glyphs
    /// A line is wider than the text may be, because a single character is. `size` does not show it.
    package let overflows: Bool

    package init(size: Size2D, glyphs: Glyphs = .unknown, overflows: Bool = false) {
        self.size = size
        self.glyphs = glyphs
        self.overflows = overflows
    }

    package var shaped: ShapedText? {
        if case .shaped(let shaped) = glyphs { shaped } else { nil }
    }
}

/// Known texts. A view has many texts in few styles, so a text refers to its style by number. That takes 24 bytes per key
/// instead of 72.
package struct TextSizes: Sendable {
    package struct Style: Hashable, Sendable {
        let font: FontSpec
        let limit: Int?
        let mode: TextTruncationMode
    }

    private struct Key: Hashable {
        let text: String
        /// Bits of the width, or all bits set for no width.
        let width: UInt32
        let style: UInt32

        init(_ text: String, _ width: Float?, _ style: UInt32) {
            self.text = text
            self.width = width?.bitPattern ?? .max
            self.style = style
        }
    }

    private var texts = [Key: MeasuredText]()
    private var styles = [Style: UInt32]()
    private var last: (style: Style, number: UInt32)?

    /// UTF-8 length of all texts and the memory of their glyphs.
    package private(set) var bytes = 0

    package init() {}

    package var count: Int { texts.count }

    package mutating func measured(_ text: String, width: Float?, style: Style) -> MeasuredText? {
        guard let number = number(of: style) else { return nil }
        return texts[Key(text, width, number)]
    }

    /// Call it only for a text that is not in the table.
    package mutating func insert(_ measured: MeasuredText, of text: String, width: Float?, style: Style) {
        bytes += Self.bytes(of: measured, text)
        if let number = number(of: style) {
            texts[Key(text, width, number)] = measured
            return
        }
        let number = UInt32(styles.count)
        styles[style] = number
        texts[Key(text, width, number)] = measured
    }

    package static func bytes(of measured: MeasuredText, _ text: String) -> Int {
        text.utf8.count + (measured.shaped?.bytes ?? 0)
    }

    private mutating func number(of style: Style) -> UInt32? {
        if let last, last.style == style { return last.number }
        guard let number = styles[style] else { return nil }
        last = (style, number)
        return number
    }
}

/// Font, size and cell-metric caches. Each isolation domain that lays out text owns one instance.
package final class TextCaches {
    package private(set) var sizes = TextSizes()
    /// More sizes to look at before the running pass shapes a text: those of this engine before the last sweep, and those
    /// that another engine shared.
    private var older = TextSizes(), known = TextSizes()
    /// Number of texts that this pass and the one before it asked for, and their `TextSizes.bytes`.
    private var requests = 0, lastRequests = 0, requestBytes = 0, lastRequestBytes = 0
    /// Number of sizes that all engines keep together, beyond what they show.
    package static let capacity = 4096
    private static let minEntries = 256
    /// Texts that are not on screen may take this many bytes per engine.
    private static let maxBytes = 2 << 20
    /// The renderer shapes longer texts itself. A layout pass often measures them at more than one width.
    package static let maxShapedLength = 256
    /// Number of texts shaped to learn their size, and the number at which the sizes are shared again.
    package private(set) var shapeCount = 0
    private var nextShare = 0

    package init() {}

    /// Call before a pass. `room` is the part of `capacity` that the other engines leave. When the cache holds more than
    /// that, and clearly more than twice the sizes that one of the last two passes asked for, only the sizes that this pass
    /// asks for stay. Without the margin, two large screens that take turns would lose their sizes to one new text. The same goes for the bytes and `maxBytes`. `known` comes from another engine.
    package func beginPass(known: TextSizes = TextSizes(), room: Int = capacity) {
        self.known = known
        if sizes.count > max(room, 2 * max(requests, lastRequests) + Self.minEntries)
            || sizes.bytes > max(Self.maxBytes, 2 * max(requestBytes, lastRequestBytes) + (1 << 16)) {
            older = sizes
            sizes = TextSizes()
        }
        (lastRequests, lastRequestBytes) = (requests, requestBytes)
        (requests, requestBytes) = (0, 0)
    }

    package func endPass() {
        older = TextSizes()
        known = TextSizes()
    }

    /// The sizes for other engines, each time this engine has shaped twice as many texts as before. The next change
    /// copies a shared table, so that must stay rare. A large table is not shared: it would stay when the view is gone.
    package func share() -> TextSizes? {
        guard shapeCount >= nextShare, 1...Self.capacity ~= sizes.count, sizes.bytes <= 1 << 19 else { return nil }
        nextShare = max(1, 2 * shapeCount)
        return sizes
    }

    package func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                         truncationMode: TextTruncationMode) -> Size2D {
        measured(text, font: font, maxWidth: maxWidth, lineLimit: lineLimit, truncationMode: truncationMode).size
    }

    package func measured(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                          truncationMode: TextTruncationMode) -> MeasuredText {
        let style = TextSizes.Style(font: font, limit: lineLimit, mode: truncationMode)
        let measured: MeasuredText
        if let hit = sizes.measured(text, width: maxWidth, style: style) {
            measured = hit
        } else if let hit = older.measured(text, width: maxWidth, style: style) ?? known.measured(text, width: maxWidth, style: style) {
            measured = hit
            sizes.insert(hit, of: text, width: maxWidth, style: style)
        } else {
            let layout = layout(text, font: font, width: maxWidth, limit: lineLimit, mode: truncationMode)
            let shaped = layout.cacheable && text.utf8.count <= Self.maxShapedLength ? layout.shaped(at: maxWidth) : nil
            measured = MeasuredText(size: layout.size, glyphs: shaped.map { .shaped($0) } ?? (layout.cacheable ? .unknown : .missingFont),
                                    overflows: layout.overflows)
            shapeCount += 1
            // A font with a NaN does not equal itself, so no lookup would find the size.
            if layout.cacheable, style == style { sizes.insert(measured, of: text, width: maxWidth, style: style) }
        }
        requests += 1
        requestBytes += TextSizes.bytes(of: measured, text)
        return measured
    }

    package struct Layout {
        package let rows: [Row]
        package let size: Size2D
        /// False when the font of the text is not there yet.
        package let cacheable: Bool
        /// No line ends because of the width, so every width from `size.width` to `noWidth` gives the same rows.
        let isNatural: Bool
        /// A character is wider than the text may be.
        package let overflows: Bool
        /// The width of a text without one.
        static let noWidth = 1e9

        /// The glyphs of a text that was laid out at `width`. Nil if a frame of the text can need other ones.
        func shaped(at width: Float?) -> ShapedText? {
            if isNatural { return ShapedText(rows, height: size.height, minWidth: size.width, maxWidth: Float(Self.noWidth)) }
            return width.map { ShapedText(rows, height: size.height, minWidth: $0, maxWidth: $0) }
        }
    }

    package struct Row {
        package let line: CTLine
        package let width, baseline: CGFloat
    }

    package func layout(_ text: String, font: FontSpec, width: Float?, limit: Int?,
                                 mode: TextTruncationMode, spans: [Markdown.Span] = []) -> Layout {
        let maxWidth = width.flatMap { $0.isFinite ? Double(max(0, $0)) : nil } ?? Layout.noWidth
        var (string, cacheable) = attributedStringWithCacheability(text, font: font)
        if !spans.isEmpty {
            let styled = NSMutableAttributedString(attributedString: string)
            for span in spans where NSMaxRange(span.range) <= styled.length {
                let face = resolveFont(span.font(relativeTo: font))
                cacheable = cacheable && face.cacheable
                styled.addAttribute(NSAttributedString.Key(kCTFontAttributeName as String),
                                    value: face.font, range: span.range)
            }
            string = styled
        }
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        let source = text as NSString
        var rows = [Row]()
        var offset = 0
        var height: CGFloat = 0, widest: CGFloat = 0
        var constrained = false, truncated = false, overflows = false
        let spacing = CGFloat(font.lineSpacing.isFinite ? max(0, font.lineSpacing) : 0)
        repeat {
            let remaining = source.length - offset
            var count = CTTypesetterSuggestLineBreak(typesetter, offset, maxWidth)
            if count == 0 && remaining > 0 { count = source.rangeOfComposedCharacterSequence(at: offset).length }
            var line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: count))
            let last = rows.count + 1 >= max(1, limit ?? Int.max)
            let newline = count > 0 && CharacterSet.newlines.contains(UnicodeScalar(source.character(at: offset + count - 1)) ?? " ")
            if count < remaining && !newline { constrained = true }
            if last && mode != .none && (count < remaining || newline || CTLineGetTypographicBounds(line, nil, nil, nil) > maxWidth) {
                truncated = true
                let token = CTLineCreateWithAttributedString(attributedString("…", font: font))
                let tail = NSMutableAttributedString(attributedString: (string as NSAttributedString)
                    .attributedSubstring(from: NSRange(location: offset, length: remaining)))
                let firstBreak = (tail.string as NSString).rangeOfCharacter(from: .newlines)
                if firstBreak.location != NSNotFound {
                    for i in (0..<remaining).reversed() {
                        if let scalar = UnicodeScalar(source.character(at: offset + i)), CharacterSet.newlines.contains(scalar) {
                            tail.replaceCharacters(in: NSRange(location: i, length: 1), with: " ")
                        }
                    }
                }
                let full = CTLineCreateWithAttributedString(tail)
                if firstBreak.location != NSNotFound && CTLineGetTypographicBounds(full, nil, nil, nil) <= maxWidth {
                    tail.replaceCharacters(in: NSRange(location: firstBreak.location, length: remaining - firstBreak.location),
                                           with: "…")
                    line = CTLineCreateWithAttributedString(tail)
                } else {
                    line = CTLineCreateTruncatedLine(full, maxWidth, mode == .middle ? .middle : .end, token) ?? token
                }
            }
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            // Spaces at the end of a line may stand outside. They do not move the line, or its first glyphs would stand outside.
            let ink = advance > maxWidth ? advance - CTLineGetTrailingWhitespaceWidth(line) : advance
            if ink > maxWidth + 0.01 { overflows = true }
            let rowHeight = ceil(max(ascent + descent + leading, CGFloat(font.size * 1.2)))
            if !rows.isEmpty { height += spacing }
            rows.append(Row(line: line, width: min(advance, max(ink, maxWidth)), baseline: height + (rowHeight + ascent - descent) / 2))
            height += rowHeight
            widest = max(widest, advance)
            offset += count
            if last || remaining == 0 || (offset == source.length && !newline) { break }
        } while true
        // Preserve the break width when the layout is replayed by the atlas.
        let measured = constrained && width?.isFinite == true ? maxWidth : min(maxWidth, ceil(widest))
        let size = Size2D(width: Float(measured), height: Float(height))
        // A very large width can get smaller as a `Float`.
        return Layout(rows: rows, size: size, cacheable: cacheable,
                      isNatural: !constrained && !truncated && widest <= CGFloat(size.width), overflows: overflows)
    }

    package func attributedString(_ text: String, font: FontSpec) -> CFAttributedString {
        attributedStringWithCacheability(text, font: font).string
    }

    package func attributedStringWithCacheability(_ text: String, font: FontSpec) -> (string: CFAttributedString, cacheable: Bool) {
        if let hit = attributes[font] { return (CFAttributedStringCreate(nil, text as CFString, hit)!, true) }
        let resolved = resolveFont(font)
        let made = NSMutableDictionary(object: resolved.font, forKey: kCTFontAttributeName as NSString)
        if font.tracking != 0 { made[kCTKernAttributeName] = CGFloat(font.tracking) }
        if resolved.cacheable {
            if attributes.count >= Self.maxFontEntries { attributes.removeAll(keepingCapacity: true) }
            attributes[font] = made
        }
        return (CFAttributedStringCreate(nil, text as CFString, made)!, resolved.cacheable)
    }

    /// Never changed after they are in the table. To make them for each text costs a tenth of the shaping.
    private var attributes = [FontSpec: NSDictionary]()

    private struct FontCacheKey: Hashable {
        let family: String?
        let sizeBits: UInt32
        let weight: FontWeight
        let monospaced: Bool
        let monospacedDigits: Bool
        let design: FontDesign
        let italic: Bool
    }

    private var fonts = [FontCacheKey: CTFont]()
    private static let maxFontEntries = 512

    private var cellMetrics = [FontSpec: CoreTextMeasurer.FixedCellMetrics]()

    package func fixedCellMetrics(for spec: FontSpec) -> CoreTextMeasurer.FixedCellMetrics {
        if let hit = cellMetrics[spec] { return hit }
        let resolved = resolveFont(spec)
        let font = resolved.font
        let digits: [UniChar] = [0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39]
        var glyphs = [CGGlyph](repeating: 0, count: digits.count)
        CTFontGetGlyphsForCharacters(font, digits, &glyphs, digits.count)
        var advances = [CGSize](repeating: .zero, count: digits.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, digits.count)
        let maxDigitAdvance = advances.reduce(CGFloat(0)) { max($0, $1.width) }
        let fallbackAdvance = maxDigitAdvance > 0 ? maxDigitAdvance : CGFloat(max(6, spec.size)) * 0.6
        let cellAdvance = Float(fallbackAdvance) + spec.tracking
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        let lineHeight = Float(ceil(max(ascent + descent + leading, CGFloat(max(6, spec.size) * 1.2))))
        let baselineFromMidY = Float((ascent - descent) * 0.5)
        let metrics = CoreTextMeasurer.FixedCellMetrics(advance: max(1, cellAdvance), lineHeight: lineHeight,
                                                        baselineFromMidY: baselineFromMidY)
        if resolved.cacheable {
            if cellMetrics.count >= Self.maxFontEntries { cellMetrics.removeAll(keepingCapacity: true) }
            cellMetrics[spec] = metrics
        }
        return metrics
    }

    package func resolveFont(_ spec: FontSpec) -> (font: CTFont, cacheable: Bool) {
        let normalizedSize: Float = spec.size.isFinite && spec.size > 0 ? spec.size : 6
        let key = FontCacheKey(
            family: spec.family,
            sizeBits: normalizedSize.bitPattern,
            weight: spec.weight,
            monospaced: spec.monospaced,
            monospacedDigits: spec.monospacedDigits,
            design: spec.design,
            italic: spec.italic
        )
        if let hit = fonts[key] { return (hit, true) }
        let size = CGFloat(normalizedSize)
        let base: CTFont
        var descAttrs: [CFString: Any] = [:]
        if let family = spec.family, !family.isEmpty {
            // Applying weight traits can replace an explicitly selected PostScript face.
            base = CTFontCreateWithName(family as CFString, size, nil)
        } else {
            if spec.monospaced {
                let uiType: CTFontUIFontType = .userFixedPitch
                base = CTFontCreateUIFontForLanguage(uiType, size, nil) ?? CTFontCreateWithName("Menlo" as CFString, size, nil)
            } else {
                base = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
            }
            let weightValue: CGFloat = switch spec.weight {
            case .regular: 0.0
            case .medium: 0.23
            case .semibold: 0.30
            case .bold: 0.40
            case .heavy: 0.56
            }
            var traits: [CFString: Any] = [kCTFontWeightTrait: weightValue]
            if spec.monospaced {
                traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitMonoSpace.rawValue
            }
            descAttrs[kCTFontTraitsAttribute] = traits
        }
        if spec.monospacedDigits {
            descAttrs[kCTFontFeatureSettingsAttribute] = [[
                kCTFontFeatureTypeIdentifierKey: 6, // kNumberSpacingType
                kCTFontFeatureSelectorIdentifierKey: 0 // kMonospacedNumbersSelector
            ]]
        }
        var resolved: CTFont
        if descAttrs.isEmpty {
            resolved = base
        } else {
            let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(base), descAttrs as CFDictionary)
            resolved = CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
        }
        if spec.family?.isEmpty ?? true, spec.design != .default {
            resolved = Self.applyDesign(spec.design, to: resolved, size: size)
        }
        if spec.italic {
            if let italic = CTFontCreateCopyWithSymbolicTraits(resolved, size, nil, .traitItalic, .traitItalic),
               CTFontGetSymbolicTraits(italic).contains(.traitItalic) {
                resolved = italic
            } else {
                // Faces without an italic get a synthesized 12° oblique.
                var skew = CGAffineTransform(a: 1, b: 0, c: 0.21, d: 1, tx: 0, ty: 0)
                resolved = CTFontCreateCopyWithAttributes(resolved, size, &skew, nil)
            }
        }
        // Avoid poisoning the cache with a fallback if a custom font hasn't been registered yet.
        let shouldCache: Bool
        if let family = spec.family, !family.isEmpty {
            let ps = CTFontCopyPostScriptName(resolved) as String
            let fam = CTFontCopyFamilyName(resolved) as String
            shouldCache = ps.caseInsensitiveCompare(family) == .orderedSame
                || fam.caseInsensitiveCompare(family) == .orderedSame
        } else {
            shouldCache = true
        }
        if shouldCache {
            if fonts.count >= Self.maxFontEntries { fonts.removeAll(keepingCapacity: true) }
            fonts[key] = resolved
        }
        return (resolved, shouldCache)
    }

    /// System design variants are only exposed through `NSFontDescriptor.withDesign(_:)`, which is
    /// toll-free bridged to `CTFontDescriptor` and safe to use off the main thread.
    private static func applyDesign(_ design: FontDesign, to font: CTFont, size: CGFloat) -> CTFont {
        #if canImport(AppKit)
        let system: NSFontDescriptor.SystemDesign = switch design {
        case .default: .default
        case .rounded: .rounded
        case .serif: .serif
        case .monospaced: .monospaced
        }
        let descriptor = CTFontCopyFontDescriptor(font) as NSFontDescriptor
        guard let designed = descriptor.withDesign(system) else { return font }
        return CTFontCreateWithFontDescriptor(designed as CTFontDescriptor, size, nil)
        #else
        return font
        #endif
    }
}
