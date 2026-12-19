import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore
import os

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
package final class PreviewSurfaceTap: @unchecked Sendable {
    package typealias Handler = @Sendable (SendablePixelBuffer) -> Void
    package typealias Wake = @Sendable () -> Void

    package final class SurfaceFrame: @unchecked Sendable {
        package let pixelBuffer: CVPixelBuffer
        package let texture: MTLTexture
        let pipeline: MTLRenderPipelineState

        init(pixelBuffer: CVPixelBuffer, texture: MTLTexture, pipeline: MTLRenderPipelineState) {
            self.pixelBuffer = pixelBuffer
            self.texture = texture
            self.pipeline = pipeline
        }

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

    private struct PoolState: @unchecked Sendable {
        var width: Int = 0
        var height: Int = 0
        var pool: CVPixelBufferPool?
    }

    private struct PoolBox: @unchecked Sendable {
        let pool: CVPixelBufferPool
    }

    private struct State: @unchecked Sendable {
        var handler: Handler?
        var poolState = PoolState()
        var inFlight = 0
        var next = 0.0
        var pending = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let queue = DispatchQueue(label: "swiftal.metal.preview.surface", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let wake: Wake
    private let interval: Double
    private let inFlightLimit: Int

    package init(maxFPS: Double = 60, inFlightLimit: Int = 2, handler: @escaping Handler, wake: @escaping Wake) {
        if maxFPS.isFinite && maxFPS > 0 {
            self.interval = 1.0 / min(120, max(1, maxFPS))
        } else {
            self.interval = 0
        }
        self.inFlightLimit = min(3, max(1, inFlightLimit))
        self.state = OSAllocatedUnfairLock(initialState: State(handler: handler))
        self.wake = wake
    }

    package func cancel() {
        let previous = state.withLock { state in
            let previous = state
            state = State(handler: nil)
            return previous
        }
        withExtendedLifetime(previous) {}
    }

    func reserve(_ target: MTLTexture, pipeline: () throws -> MTLRenderPipelineState) -> SurfaceFrame? {
        guard target.pixelFormat == .bgra8Unorm else { return nil }
        let width = target.width, height = target.height
        let now = CACurrentMediaTime()
        let accepted = state.withLock { state -> Bool in
            guard state.handler != nil else { return false }
            let tolerance = interval * 0.25
            guard state.inFlight < inFlightLimit, now + tolerance >= state.next else {
                if !state.pending {
                    state.pending = true
                    if state.inFlight < inFlightLimit { retry(after: max(0, state.next - now)) }
                }
                return false
            }
            state.pending = false
            state.inFlight += 1
            if interval > 0 {
                if state.next == 0 || now - state.next > interval {
                    state.next = now + interval
                } else {
                    state.next += interval
                }
            }
            return true
        }
        guard accepted else { return nil }

        guard let copyPipeline = try? pipeline() else {
            finish()
            return nil
        }

        let poolBox = state.withLock { state -> PoolBox? in
            guard state.handler != nil else { return nil }
            if state.poolState.width == width, state.poolState.height == height, let existing = state.poolState.pool {
                return PoolBox(pool: existing)
            }
            let pixelAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 6
            ]
            var created: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &created)
            guard status == kCVReturnSuccess, let created else { return nil }
            state.poolState = PoolState(width: width, height: height, pool: created)
            return PoolBox(pool: created)
        }

        guard let pool = poolBox?.pool else {
            finish()
            return nil
        }

        var pixelBufferOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBufferOut) == kCVReturnSuccess,
              let pixelBuffer = pixelBufferOut,
              let surfaceUnmanaged = CVPixelBufferGetIOSurface(pixelBuffer) else {
            finish()
            return nil
        }

        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        let surface = surfaceUnmanaged.takeUnretainedValue()
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = target.device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else {
            finish()
            return nil
        }

        return SurfaceFrame(pixelBuffer: pixelBuffer, texture: texture, pipeline: copyPipeline)
    }

    private func retry(after delay: Double) {
        queue.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self, state.withLock({ $0.pending && $0.inFlight < inFlightLimit && $0.handler != nil }) else { return }
            wake()
        }
    }

    func finish() {
        state.withLock { state in
            state.inFlight = max(0, state.inFlight - 1)
            if state.pending && state.inFlight < inFlightLimit {
                retry(after: state.next - CACurrentMediaTime())
            }
        }
    }

    func deliver(frame: SurfaceFrame, after command: MTLCommandBuffer, timestamp: Double) {
        command.addCompletedHandler { [weak self] completed in
            guard let self else { return }
            // Release the GPU-write slot immediately on completion so the next frame
            // is never delayed by serial queue scheduling while VideoToolbox encodes asynchronously.
            finish()
            guard completed.status == .completed else { return }
            let wrapped = SendablePixelBuffer(buffer: frame.pixelBuffer, timestamp: timestamp)
            queue.async { [weak self] in
                guard let self else { return }
                let handler = state.withLock { $0.handler }
                handler?(wrapped)
            }
        }
    }
}
