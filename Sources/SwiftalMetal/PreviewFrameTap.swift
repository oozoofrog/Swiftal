import CoreGraphics
import Foundation
import Metal
import QuartzCore

/// Limits how often one client gets a frame, and remembers that it missed one.
struct PreviewPacer {
    let interval: Double
    /// How much earlier than planned a frame can come.
    let tolerance: Double
    private var next = 0.0
    private var missedFrame = false

    init(interval: Double, tolerance: Double = 0) {
        self.interval = interval
        self.tolerance = tolerance
    }

    mutating func accepts(at now: Double, isFree: Bool) -> Bool {
        missedFrame = !isFree || now + tolerance < next
        guard !missedFrame else { return false }
        // Counting on from the plan keeps the rate when the frames of the display do not fit the interval.
        next = now - next > interval ? now + interval : next + interval
        return true
    }

    /// The time until the client can get the frame that it missed. Nil when it missed none. The answer 0 comes once: the
    /// caller then draws a frame, which records a new miss if needed. So a scene that cannot be drawn does not ask for ever.
    /// Nothing tells the caller when a busy client is free, so it asks again after at least 10 ms.
    mutating func retry(at now: Double, isFree: Bool = true) -> Double? {
        guard missedFrame else { return nil }
        let wait = max(isFree ? 0 : 0.01, next - now)
        missedFrame = wait > 0
        return wait
    }
}

/// The client of `setPreviewFrameHandler`. It gets one image at a time on the shared pool, so a slow client never delays
/// a frame of the display. After `cancel()` no call comes, except one that begins at that moment.
final class PreviewClient: Sendable {
    fileprivate let frames: AsyncStream<(PreviewFrameTap.Frame, isComplete: Bool)>.Continuation
    private let task: Task<Void, Never>

    init(core: RenderCore, _ handler: @escaping @Sendable (CGImage) -> Void) {
        let (stream, frames) = AsyncStream<(PreviewFrameTap.Frame, isComplete: Bool)>.makeStream()
        self.frames = frames
        task = Task.detached(priority: .utility) { [weak core] in
            for await (frame, isComplete) in stream {
                if isComplete { Self.show(frame, handler) }
                await core?.takeBack(frame)
            }
        }
    }

    deinit { task.cancel() }
    func cancel() { task.cancel() }

    @inline(never) private static func show(_ frame: PreviewFrameTap.Frame, _ handler: (CGImage) -> Void) {
        autoreleasepool {
            if let image = frame.image(), !Task.isCancelled { handler(image) }
        }
    }
}

/// Copies presented pixels for a `PreviewClient`. It belongs to the render thread.
final class PreviewFrameTap {
    /// The render thread writes it and the client reads it, but never at the same time: the tap does not use it again
    /// before `takeBack`. A CGImage owns a copy and can outlive the next frame.
    struct Frame: @unchecked Sendable {
        let texture: MTLTexture
        let pipeline: MTLRenderPipelineState
        private let buffer: MTLBuffer
        private let stride: Int
        var bytes: Int { texture.allocatedSize + buffer.allocatedSize }

        init?(matching target: MTLTexture, pipeline: MTLRenderPipelineState) {
            let w = target.width, h = target.height
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                     width: w, height: h, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.renderTarget, .shaderRead]
            let stride = (w * 4 + 255) & ~255
            guard let texture = target.device.makeTexture(descriptor: descriptor),
                  let buffer = target.device.makeBuffer(length: stride * h, options: .storageModeShared) else { return nil }
            self.texture = texture
            self.pipeline = pipeline
            self.buffer = buffer
            self.stride = stride
        }

        /// CAMetalLayer stays framebuffer-only. The scene and all post effects
        /// rendered once into texture. copyScene reads exact integer pixels.
        func present(to target: MTLTexture, on command: MTLCommandBuffer) throws {
            let pass = MTLRenderPassDescriptor()
            let color = pass.colorAttachments[0]!
            color.texture = target
            color.loadAction = .dontCare
            color.storeAction = .store
            guard let copy = command.makeRenderCommandEncoder(descriptor: pass) else { throw MetalRenderError.allocation }
            copy.setRenderPipelineState(pipeline)
            copy.setFragmentTexture(texture, index: 0)
            copy.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            copy.endEncoding()
            guard let blit = command.makeBlitCommandEncoder() else { throw MetalRenderError.allocation }
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                      to: buffer, destinationOffset: 0, destinationBytesPerRow: stride,
                      destinationBytesPerImage: stride * texture.height)
            blit.endEncoding()
        }

        func image() -> CGImage? {
            let width = texture.width, height = texture.height
            let row = width * 4
            // Omit Metal's padding, which is not part of the rendered view.
            var pixels = Data(count: row * height)
            pixels.withUnsafeMutableBytes { bytes in
                guard let dst = bytes.baseAddress else { return }
                let src = buffer.contents()
                for y in 0..<height {
                    dst.advanced(by: y * row).copyMemory(from: src.advanced(by: y * stride), byteCount: row)
                }
            }
            let info = CGBitmapInfo.byteOrder32Little.union(.init(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: row, space: space, bitmapInfo: info, provider: provider,
                           decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }

    let client: PreviewClient
    private var pacer = PreviewPacer(interval: 1.0 / 15)
    private var frame: Frame?
    private var isBusy = false

    init(_ client: PreviewClient) { self.client = client }

    var bytes: Int { frame?.bytes ?? 0 }

    func retry(at now: Double) -> Double? { isBusy ? nil : pacer.retry(at: now) }

    /// Nil when the client must not get this frame.
    func reserve(_ target: MTLTexture, pipeline: () throws -> MTLRenderPipelineState) -> Frame? {
        guard target.pixelFormat == .bgra8Unorm,
              pacer.accepts(at: CACurrentMediaTime(), isFree: !isBusy) else { return nil }
        if let frame, frame.texture.width == target.width, frame.texture.height == target.height { return frame }
        frame = (try? pipeline()).flatMap { Frame(matching: target, pipeline: $0) }
        return frame
    }

    func deliver(_ frame: Frame, after command: MTLCommandBuffer) {
        isBusy = true
        command.addCompletedHandler { [frames = client.frames] in
            frames.yield((frame, isComplete: $0.status == .completed))
        }
    }

    /// A frame of an older client changes nothing.
    func takeBack(_ old: Frame) {
        if old.texture === frame?.texture { isBusy = false }
    }
}
