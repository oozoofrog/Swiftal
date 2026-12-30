#if os(Windows)
import CSwiftalWin32

public typealias PlatformTextMeasurer = WindowsTextMeasurer

public struct WindowsTextMeasurer: TextMeasurer {
    public static let shared = WindowsTextMeasurer()
    public init() {}

    package static func fixedCellMetrics(for font: FontSpec) -> (advance: Float, lineHeight: Float) {
        let digit = shared.measure("0", font: font)
        return (max(1, digit.width), digit.height)
    }

    // Draw at the sampling resolution, then convert GDI alpha to dark ink
    // on a white background with the one-pixel border used by ParticleCloud.
    func particleMask(_ text: String, font: FontSpec, spacing: Float) -> (Int, Int, [UInt8]) {
        var scaled = font
        let step = max(spacing, font.size / 384)
        scaled.size = font.size / step
        scaled.tracking = font.tracking / step
        let size = measure(text, font: scaled, maxWidth: nil, lineLimit: 1, truncationMode: .none)
        let shrink = max(1, size.width / 1024, size.height / 384)
        scaled.size /= shrink
        scaled.tracking /= shrink
        let bounds = measure(text, font: scaled, maxWidth: 1024, lineLimit: 1, truncationMode: .none)
        let width = max(1, Int(bounds.width)), height = min(384, max(1, Int(bounds.height)))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        _ = layout(text, font: scaled, width: Float(width), height: Float(height),
                   limit: 1, alignment: .leading, mode: .none, mask: &rgba)
        let stride = width + 2
        var mask = [UInt8](repeating: 255, count: stride * (height + 2))
        for y in 0..<height {
            for x in 0..<width {
                mask[(y + 1) * stride + x + 1] = 255 - rgba[(y * width + x) * 4 + 3]
            }
        }
        return (stride, height + 2, mask)
    }

    public func measure(_ text: String, font: FontSpec, maxWidth: Float? = nil) -> Size2D {
        measure(text, font: font, maxWidth: maxWidth, lineLimit: nil, truncationMode: .none)
    }

    public func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                        truncationMode: TextTruncationMode) -> Size2D {
        let size = layout(text, font: font, width: maxWidth ?? 1_000_000, height: 0,
                          limit: lineLimit, alignment: .leading, mode: truncationMode, mask: nil)
        return Size2D(width: Float(size.width), height: Float(size.height))
    }

    package func layout(_ text: String, font: FontSpec, width: Float, height: Float,
                        limit: Int?, alignment: TextAlignment, mode: TextTruncationMode,
                        mask: UnsafeMutablePointer<UInt8>?) -> SWSize {
        let family = font.family ?? (font.monospaced || font.design == .monospaced ? "Consolas" : "Segoe UI")
        let dimensions = SWSize(width: Int32(min(1_000_000, max(0, width.rounded(.up)))),
                                height: Int32(min(1_000_000, max(0, height.rounded(.up)))))
        return family.withCString(encodedAs: UTF16.self) { name in
            let face = SWFont(family: name, size: Int32(min(4096, max(1, font.size.rounded()))),
                              weight: Int32(font.weight.rawValue), italic: font.italic ? 1 : 0,
                              tracking: Int32(min(4096, max(-4096, font.tracking.rounded()))))
            return text.withCString(encodedAs: UTF16.self) {
                swText(mask, dimensions, face, $0, Int32(clamping: text.utf16.count),
                       Int32(alignment.rawValue), Int32(clamping: limit.map { max(1, $0) } ?? 0),
                       mode == .none ? 0 : 1)
            }
        }
    }
}
#endif
