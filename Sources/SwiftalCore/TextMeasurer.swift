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
        attributedStringWithCacheability(text, font: font).string
    }

    package static func attributedStringWithCacheability(_ text: String, font: FontSpec) -> (string: CFAttributedString, cacheable: Bool) {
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
    }

    private struct CachedFont: @unchecked Sendable {
        let font: CTFont
    }

    private static let fontCache = OSAllocatedUnfairLock(initialState: [FontCacheKey: CachedFont]())
    private static let maxFontEntries = 512

    public static func makeCTFont(_ spec: FontSpec) -> CTFont {
        resolveFont(spec).font
    }

    package static func resolveFont(_ spec: FontSpec) -> (font: CTFont, cacheable: Bool) {
        let normalizedSize: Float = spec.size.isFinite && spec.size > 0 ? spec.size : 6
        let key = FontCacheKey(
            family: spec.family,
            sizeBits: normalizedSize.bitPattern,
            weight: spec.weight,
            monospaced: spec.monospaced,
            monospacedDigits: spec.monospacedDigits
        )
        if let hit = fontCache.withLock({ $0[key] }) {
            return (hit.font, true)
        }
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
        let resolved: CTFont
        if descAttrs.isEmpty {
            resolved = base
        } else {
            let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(base), descAttrs as CFDictionary)
            resolved = CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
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
            let box = CachedFont(font: resolved)
            fontCache.withLock { store in
                if store.count >= maxFontEntries { store.removeAll(keepingCapacity: true) }
                store[key] = box
            }
        }
        return (resolved, shouldCache)
    }
}
