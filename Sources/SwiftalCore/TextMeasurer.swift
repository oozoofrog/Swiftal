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
        Self.withCaches {
            $0.measure(text, font: font, maxWidth: maxWidth, lineLimit: lineLimit, truncationMode: truncationMode)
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

/// Font, size and cell-metric caches. Each isolation domain that lays out text owns one instance.
package final class TextCaches {
    private struct CacheKey: Hashable {
        let text: String
        let font: FontSpec
        let width: Float?
        let limit: Int?
        let mode: TextTruncationMode
    }

    private var sizes = [CacheKey: Size2D]()
    private static let maxEntries = 4096

    package init() {}

    package func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                                  truncationMode: TextTruncationMode) -> Size2D {
        let key = CacheKey(text: text, font: font, width: maxWidth, limit: lineLimit, mode: truncationMode)
        if let hit = sizes[key] { return hit }
        let layout = layout(text, font: font, width: maxWidth, limit: lineLimit, mode: truncationMode)
        guard layout.cacheable else { return layout.size }
        if sizes.count >= Self.maxEntries { sizes.removeAll(keepingCapacity: true) }
        sizes[key] = layout.size
        return layout.size
    }

    package struct Row {
        package let line: CTLine
        package let width, baseline: CGFloat
    }

    package func layout(_ text: String, font: FontSpec, width: Float?, limit: Int?,
                                 mode: TextTruncationMode, spans: [Markdown.Span] = []) -> (rows: [Row], size: Size2D, cacheable: Bool) {
        let maxWidth = width.flatMap { $0.isFinite ? Double(max(0, $0)) : nil } ?? 1e9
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
        var constrained = false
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
            let rowHeight = ceil(max(ascent + descent + leading, CGFloat(font.size * 1.2)))
            if !rows.isEmpty { height += spacing }
            rows.append(Row(line: line, width: advance, baseline: height + (rowHeight + ascent - descent) / 2))
            height += rowHeight
            widest = max(widest, advance)
            offset += count
            if last || remaining == 0 || (offset == source.length && !newline) { break }
        } while true
        // Preserve the break width when the layout is replayed by the atlas.
        let measured = constrained && width?.isFinite == true ? maxWidth : min(maxWidth, ceil(widest))
        return (rows, Size2D(width: Float(measured), height: Float(height)), cacheable)
    }

    package func attributedString(_ text: String, font: FontSpec) -> CFAttributedString {
        attributedStringWithCacheability(text, font: font).string
    }

    package func attributedStringWithCacheability(_ text: String, font: FontSpec) -> (string: CFAttributedString, cacheable: Bool) {
        let resolved = resolveFont(font)
        var attributes: [CFString: Any] = [kCTFontAttributeName: resolved.font]
        if font.tracking != 0 {
            attributes[kCTKernAttributeName] = CGFloat(font.tracking)
        }
        return (CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!, resolved.cacheable)
    }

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
