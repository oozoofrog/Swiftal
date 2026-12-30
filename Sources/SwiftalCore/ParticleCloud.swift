#if !os(Windows)
import CoreGraphics
import CoreText
#endif
import Foundation

/// Ordered samples in a centered coordinate system, positive y pointing down.
/// The order controls progressive release and arrival. Prepare once per shape.
public struct ParticleCloud: Equatable, Sendable {
    public let points: [SIMD2<Float>]

    /// Supply samples in drawing order for exact authored strokes.
    public init(points: [SIMD2<Float>]) {
        self.points = points.filter { $0.x.isFinite && $0.y.isFinite }
    }

    /// Samples one shaped line. Stroke order is approximated by following
    /// connected ink from the leading edge, not a language-specific pen order.
    public init(text: String, font: FontSpec = .init(size: 144, weight: .heavy), spacing: Float = 2) {
        guard !text.isEmpty, spacing.isFinite, spacing > 0, font.size.isFinite, font.size > 0,
              font.tracking.isFinite else { points = []; return }
        #if os(Windows)
        let (w, h, pixels) = WindowsTextMeasurer.shared.particleMask(text, font: font, spacing: spacing)
        var mask = pixels
        #else
        let line = CTLineCreateWithAttributedString(CoreTextMeasurer.attributedString(text, font: font))
        let box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !box.isEmpty, box.width.isFinite, box.height.isFinite else { points = []; return }
        // Bound the mask even for long labels and subpixel spacing.
        let step = max(CGFloat(spacing), box.width / 1024, box.height / 384)
        let w = Int(ceil(box.width / step)) + 2, h = Int(ceil(box.height / step)) + 2
        var mask = [UInt8](repeating: 0, count: w * h)
        mask.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.scaleBy(x: 1 / step, y: 1 / step)
            ctx.textPosition = CGPoint(x: step - box.minX, y: step - box.minY)
            CTLineDraw(line, ctx)
        }
        #endif
        var ordered = [SIMD2<Float>]()
        let offsets = [1, w, -1, -w, w+1, w-1, 1-w, -1-w]
        var queue = [Int]()
        // The unused border keeps the eight-neighbour traversal inside the mask.
        for x in 1..<(w-1) {
            for y in 1..<(h-1) {
                let start = y*w+x
                guard mask[start] < 180 else { continue }
                queue.removeAll(keepingCapacity: true)
                queue.append(start)
                mask[start] = 255
                var cursor = 0
                while cursor < queue.count {
                    let i = queue[cursor]
                    cursor += 1
                    let col = i % w, row = i / w
                    ordered.append([Float(col) - Float(w-1)/2, Float(row) - Float(h-1)/2])
                    for offset in offsets {
                        let j = i + offset
                        if mask[j] < 180 && j >= w && j < w*(h-1) && j % w != 0 && j % w != w-1 {
                            mask[j] = 255
                            queue.append(j)
                        }
                    }
                }
            }
        }
        points = ordered
    }
}
