#if os(macOS) || os(iOS)
import Compression
import CoreGraphics
import CoreVideo
import Foundation

/// Lossless BGRA8, two big-endian dimensions and one LZFSE block.
/// Bound the decoded size before allocation. No image parser or archive decoding.
package enum LiveFrame {
    package static func encode(_ image: CGImage) -> Data? {
        let w = image.width, h = image.height
        guard valid(w, h), image.bitsPerPixel == 32, image.bytesPerRow == w * 4,
              let pixels = image.dataProvider?.data, CFDataGetLength(pixels) == w * h * 4,
              let packed = try? (pixels as NSData).compressed(using: .lzfse),
              packed.length <= PreviewLiveLink.maximumFrameBytes - 8 else { return nil }
        var data = Data()
        for value in [w,h] { withUnsafeBytes(of: UInt32(value).bigEndian) { data.append(contentsOf: $0) } }
        data.append(packed as Data)
        return data
    }

    /// Encode an IOSurface-backed BGRA8 `CVPixelBuffer` directly with LZFSE without allocating a `CGImage`.
    package static func encode(_ pixelBuffer: CVPixelBuffer) -> Data? {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard valid(w, h), CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstRow = w * 4
        let rawLength = dstRow * h
        let pixels: Data
        if srcStride == dstRow {
            pixels = Data(bytes: base, count: rawLength)
        } else {
            guard srcStride > dstRow else { return nil }
            var compact = Data(count: rawLength)
            compact.withUnsafeMutableBytes { raw in
                guard let dst = raw.baseAddress else { return }
                for y in 0..<h {
                    dst.advanced(by: y * dstRow).copyMemory(from: base.advanced(by: y * srcStride), byteCount: dstRow)
                }
            }
            pixels = compact
        }
        guard let packed = try? (pixels as NSData).compressed(using: .lzfse),
              packed.length <= PreviewLiveLink.maximumFrameBytes - 17 else { return nil }
        var data = Data(capacity: 8 + packed.length)
        for value in [w, h] { withUnsafeBytes(of: UInt32(value).bigEndian) { data.append(contentsOf: $0) } }
        data.append(packed as Data)
        return data
    }

    private static func valid(_ w: Int, _ h: Int) -> Bool {
        w > 0 && h > 0 && w <= 8192 && h <= 8192 && w * h <= 8_388_608
    }

    package static func decode(_ data: Data) -> CGImage? {
        guard data.count > 8, data.count <= PreviewLiveLink.maximumFrameBytes else { return nil }
        let w = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let h = data.dropFirst(4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard valid(w, h) else { return nil }
        let length = w * h * 4
        var bytes = Data(count: length + 1)
        let decoded = bytes.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, length + 1,
                                          src.bindMemory(to: UInt8.self).baseAddress! + 8, data.count - 8,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        guard decoded == length else { return nil }
        bytes.removeLast()
        guard let provider = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: space, bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

package struct LiveEvent: Codable, Sendable {
    package enum Kind: String, Codable { case down, drag, up, hover, leave, scroll }
    package var kind: Kind
    package var x: Float
    package var y: Float
    package var dx: Float = 0
    package var dy: Float = 0

    package init(kind: Kind, x: Float, y: Float, dx: Float = 0, dy: Float = 0) {
        self.kind = kind
        self.x = x
        self.y = y
        self.dx = dx
        self.dy = dy
    }
}
#endif
