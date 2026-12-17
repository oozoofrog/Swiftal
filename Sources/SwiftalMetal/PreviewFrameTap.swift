import CoreGraphics
import Foundation
import Metal
import QuartzCore
import os

/// One opt-in consumer of a renderer's presented pixels. Only one draw, readback
/// or client callback may be in flight. A slow consumer never stalls presentation.
final class PreviewFrameTap: @unchecked Sendable {
    typealias Handler = @Sendable (CGImage) -> Void
    typealias Wake = @Sendable () -> Void

    /// Render-queue writes and read-queue reads are separated by command completion
    /// and the busy flag. A CGImage owns a copy and can outlive the next frame.
    final class Frame: @unchecked Sendable {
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

    private struct State {
        var handler: Handler?
        var frame: Frame?
        var busy = false
        var next = 0.0
        var pending = false
    }
    private let state: OSAllocatedUnfairLock<State>
    private let queue = DispatchQueue(label: "swiftal.metal.preview", qos: .utility, autoreleaseFrequency: .workItem)
    private let wake: Wake

    init(handler: @escaping Handler, wake: @escaping Wake) {
        state = OSAllocatedUnfairLock(initialState: State(handler: handler))
        self.wake = wake
    }

    var bytes: Int { state.withLock { $0.frame?.bytes ?? 0 } }

    func cancel() {
        let previous = state.withLock { state in
            let previous = state
            state = State(handler: nil)
            return previous
        }
        withExtendedLifetime(previous) {}
    }

    func reserve(_ target: MTLTexture, pipeline: () throws -> MTLRenderPipelineState) -> Frame? {
        guard target.pixelFormat == .bgra8Unorm else { return nil }
        let now = CACurrentMediaTime()
        let accepted = state.withLock { state in
            guard state.handler != nil else { return false }
            guard !state.busy, now >= state.next else {
                if !state.pending {
                    state.pending = true
                    if !state.busy { retry(after: state.next - now) }
                }
                return false
            }
            state.pending = false
            state.busy = true
            state.next = now + 1.0 / 15
            return true
        }
        guard accepted else { return nil }
        if let frame = state.withLock({ $0.frame }), frame.texture.width == target.width,
           frame.texture.height == target.height { return frame }
        guard let pipeline = try? pipeline(), let frame = Frame(matching: target, pipeline: pipeline) else {
            finish()
            return nil
        }
        return state.withLock { state in
            guard state.handler != nil else { return nil }
            state.frame = frame
            return frame
        }
    }

    /// Coalesce missed changes into one wake. This catches the last update of
    /// a static scene without introducing a second animation clock.
    private func retry(after delay: Double) {
        queue.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self, state.withLock({ $0.pending && !$0.busy && $0.handler != nil }) else { return }
            wake()
        }
    }

    func finish() {
        state.withLock { state in
            state.busy = false
            if state.pending { retry(after: state.next - CACurrentMediaTime()) }
        }
    }

    func deliver(after command: MTLCommandBuffer) {
        command.addCompletedHandler { [weak self] completed in
            guard let self else { return }
            guard completed.status == .completed else { finish(); return }
            queue.async { [weak self] in
                guard let self else { return }
                defer { finish() }
                guard let image = state.withLock({ $0.frame })?.image() else { return }
                let handler = state.withLock { $0.handler }
                handler?(image)
            }
        }
    }
}
