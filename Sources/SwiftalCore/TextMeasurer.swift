import CoreGraphics
import CoreText
import Foundation
import os

public protocol TextMeasurer: Sendable {
    func measure(_ text: String, font: FontSpec, maxWidth: Float?) -> Size2D
}

/// Thread-safe CoreText measurer usable off the main thread during background layout.
public final class CoreTextMeasurer: TextMeasurer, @unchecked Sendable {
    public static let shared = CoreTextMeasurer()

    private struct CacheKey: Hashable {
        let text: String
        let font: FontSpec
        let maxWidthBucket: Int
    }

    private let cache = OSAllocatedUnfairLock(initialState: [CacheKey: Size2D]())
    private let maxEntries = 4096

    public init() {}

    public func measure(_ text: String, font: FontSpec, maxWidth: Float? = nil) -> Size2D {
        if text.isEmpty {
            return Size2D(width: 0, height: ceil(font.size * 1.25))
        }
        let bucket = maxWidth.map { Int(($0 * 2).rounded()) } ?? -1
        let key = CacheKey(text: text, font: font, maxWidthBucket: bucket)
        if let hit = cache.withLock({ $0[key] }) {
            return hit
        }
        let attrStr = Self.attributedString(text, font: font)
        let measured: Size2D
        if let maxWidth, maxWidth > 0 {
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
            let fit = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: CGFloat(maxWidth), height: .greatestFiniteMagnitude),
                nil
            )
            measured = Size2D(width: Float(ceil(fit.width)), height: Float(ceil(max(fit.height, CGFloat(font.size * 1.2)))))
        } else {
            let line = CTLineCreateWithAttributedString(attrStr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            measured = Size2D(width: Float(ceil(max(0, width))), height: Float(ceil(max(ascent + descent + leading, CGFloat(font.size * 1.2)))))
        }
        cache.withLock { store in
            if store.count >= maxEntries { store.removeAll(keepingCapacity: true) }
            store[key] = measured
        }
        return measured
    }

    package static func attributedString(_ text: String, font: FontSpec) -> CFAttributedString {
        var attributes: [CFString: Any] = [kCTFontAttributeName: makeCTFont(font)]
        if font.tracking != 0 {
            attributes[kCTKernAttributeName] = CGFloat(font.tracking)
        }
        return CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
    }

    public static func makeCTFont(_ spec: FontSpec) -> CTFont {
        let size = CGFloat(spec.size.isFinite && spec.size > 0 ? spec.size : 6)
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
        if descAttrs.isEmpty { return base }
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(base), descAttrs as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }
}
