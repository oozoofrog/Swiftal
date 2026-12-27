import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore

/// Sendable wrapper around an IOSurface-backed `CVPixelBuffer` produced by `PreviewSurfaceTap`.
package struct SendablePixelBuffer: @unchecked Sendable {
    package let buffer: CVPixelBuffer
    package let timestamp: Double

    package init(buffer: CVPixelBuffer, timestamp: Double) {
        self.buffer = buffer
        self.timestamp = timestamp
    }
}

/// Zero-copy IOSurface-backed preview tap for hardware video encoding (VideoToolbox).
///
/// Unlike `PreviewFrameTap` (which blits to a shared `MTLBuffer`, removes row padding on CPU,
/// and creates a `CGImage`), this tap renders the final pass directly into an `IOSurface`-backed
/// `CVPixelBuffer` Metal texture and copies only to the `framebufferOnly` drawable via `copyScene`.
/// Zero CPU pixel copies occur on the producer side.
///
/// It belongs to the render thread.
final class PreviewSurfaceTap {
    struct SurfaceFrame {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        let pipeline: MTLRenderPipelineState

        /// Present the rendered IOSurface texture into the `framebufferOnly` drawable.
        /// No blit encoder, no staging MTLBuffer, no CPU row copy.
        func present(to target: MTLTexture, on command: MTLCommandBuffer) throws {
            let pass = MTLRenderPassDescriptor()
            let color = pass.colorAttachments[0]!
            color.texture = target
            color.loadAction = .dontCare
            color.storeAction = .store
            guard let copy = command.makeRenderCommandEncoder(descriptor: pass) else {
                throw MetalRenderError.allocation
            }
            copy.setRenderPipelineState(pipeline)
            copy.setFragmentTexture(texture, index: 0)
            copy.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            copy.endEncoding()
        }
    }

    let client: PreviewSurfaceClient
    private var pacer: PreviewPacer
    private var pool: (width: Int, height: Int, buffers: CVPixelBufferPool)?
    /// Frames that the GPU still writes.
    private var writes = [MTLCommandBuffer]()

    init(_ client: PreviewSurfaceClient) {
        self.client = client
        pacer = PreviewPacer(interval: client.interval, tolerance: client.interval * 0.25)
    }

    private var isFree: Bool {
        writes.count { $0.status != .completed && $0.status != .error } < client.inFlightLimit
    }

    func retry(at now: Double) -> Double? { pacer.retry(at: now, isFree: isFree) }

    /// Nil when the client must not get this frame.
    func reserve(_ target: MTLTexture, pipeline: () throws -> MTLRenderPipelineState) -> SurfaceFrame? {
        guard target.pixelFormat == .bgra8Unorm,
              pacer.accepts(at: CACurrentMediaTime(), isFree: isFree),
              let copyPipeline = try? pipeline() else { return nil }
        let width = target.width, height = target.height
        if pool?.width != width || pool?.height != height {
            pool = Self.makePool(width: width, height: height).map { (width, height, $0) }
        }
        guard let buffers = pool?.buffers else { return nil }

        var pixelBufferOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, buffers, &pixelBufferOut) == kCVReturnSuccess,
              let pixelBuffer = pixelBufferOut,
              let surfaceUnmanaged = CVPixelBufferGetIOSurface(pixelBuffer) else { return nil }

        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        let surface = surfaceUnmanaged.takeUnretainedValue()
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = target.device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return nil }
        return SurfaceFrame(pixelBuffer: pixelBuffer, texture: texture, pipeline: copyPipeline)
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 6]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &pool)
        return status == kCVReturnSuccess ? pool : nil
    }

    func deliver(_ frame: SurfaceFrame, after command: MTLCommandBuffer, timestamp: Double) {
        writes.removeAll { $0.status == .completed || $0.status == .error }
        writes.append(command)
        let pixels = SendablePixelBuffer(buffer: frame.pixelBuffer, timestamp: timestamp)
        command.addCompletedHandler { [handler = client.handler] in
            if $0.status == .completed { handler(pixels) }
        }
    }
}

/// The client of `setPreviewPixelBufferHandler`.
final class PreviewSurfaceClient: Sendable {
    fileprivate let interval: Double
    fileprivate let inFlightLimit: Int
    fileprivate let handler: @Sendable (SendablePixelBuffer) -> Void

    /// A `maxFPS` of 0 sets no limit.
    init(maxFPS: Double, inFlightLimit: Int, handler: @escaping @Sendable (SendablePixelBuffer) -> Void) {
        interval = maxFPS.isFinite && maxFPS > 0 ? 1 / min(120, max(1, maxFPS)) : 0
        self.inFlightLimit = min(3, max(1, inFlightLimit))
        self.handler = handler
    }
}
