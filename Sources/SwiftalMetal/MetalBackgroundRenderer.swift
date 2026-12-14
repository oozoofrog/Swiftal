import CoreGraphics
import Foundation
import Metal
import QuartzCore
import SwiftalCore
import os

public enum MetalRenderError: Error {
    case noScene, noDevice, allocation, invalidDimensions, invalidIterations, commandFailed
}

public struct RenderMetrics: Sendable {
    public fileprivate(set) var cpuEncodeMS: Double = 0
    public fileprivate(set) var gpuMS: Double = 0
    public fileprivate(set) var primitiveCount = 0
    public fileprivate(set) var glyphCount = 0
    public fileprivate(set) var drawCallCount = 0
    public fileprivate(set) var frameCounter: UInt64 = 0
}

public struct OffscreenBenchmark: Sendable {
    public let averageCPUEncodeMS, p95CPUEncodeMS: Double
    public let averageGPUMS, p95GPUMS: Double
    public let drawCallCount: Int
    public let iterations: Int
    /// Elapsed wall time divided by frame count, including pipeline fill and drain.
    public let averageFrameMS: Double

    fileprivate init(_ frames: [RenderMetrics], elapsed: Double) {
        averageFrameMS = elapsed * 1000 / Double(frames.count)
        iterations = frames.count
        let cpu = frames.map(\.cpuEncodeMS).sorted()
        let gpu = frames.map(\.gpuMS).sorted()
        let index = Int(ceil(Double(frames.count) * 0.95)) - 1
        averageCPUEncodeMS = cpu.reduce(0, +) / Double(frames.count)
        averageGPUMS = gpu.reduce(0, +) / Double(frames.count)
        p95CPUEncodeMS = cpu[index]
        p95GPUMS = gpu[index]
        drawCallCount = frames.map(\.drawCallCount).max() ?? 0
    }
}

/// Mutable Metal resources are confined to renderQueue. Cross-thread inputs, free
/// slot indices and completion statistics are protected by separate short locks.
public final class MetalBackgroundRenderer: SwiftalSceneConsumer, @unchecked Sendable {
    public let device: MTLDevice
    private let commands: MTLCommandQueue
    private var crtPipeline: MTLRenderPipelineState?
    private let shaders: SwiftalShaders
    private let renderQueue = DispatchQueue(label: "swiftal.metal.render", qos: .userInteractive,
                                             autoreleaseFrequency: .workItem)
    private let flights = DispatchSemaphore(value: 3)
    private let free = OSAllocatedUnfairLock(initialState: [0, 1, 2])
    private let frames = (0..<3).map { _ in FrameBuffers() }
    private let telemetry = OSAllocatedUnfairLock(initialState: RenderMetrics())
    private struct Input {
        var scene: RenderScene?
        var screenEffect = CRTScreenEffect.off
        var envelope = CRTEnvelope.identity
        var serial: UInt64 = 0
        var streams = [UInt32: GPURingStream]()
        var wake: (@Sendable () -> Void)?
        var scheduled = false
    }
    private let input = OSAllocatedUnfairLock(initialState: Input())

    public var metrics: RenderMetrics { telemetry.withLock { $0 } }

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw MetalRenderError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw MetalRenderError.allocation }
        self.device = device
        commands = queue
        shaders = try SwiftalShaders(device: device)
    }

    func onDemand(_ wake: @escaping @Sendable () -> Void) {
        input.withLock { $0.wake = wake }
    }

    public func submit(scene: RenderScene) {
        input.withLock { state in
            state.scene = scene
            state.serial &+= 1
            return state.wake
        }?()
    }

    /// Wake the display link without changing the scene serial or invalidating layout.
    public func setCRTEnvelope(_ envelope: CRTEnvelope) {
        input.withLock { state in
            state.envelope = envelope
            return state.wake
        }?()
    }

    public func setScreenEffect(_ effect: CRTScreenEffect) {
        let wake: (@Sendable () -> Void)? = input.withLock { state in
            guard state.screenEffect != effect else { return nil }
            state.screenEffect = effect
            return state.wake
        }
        wake?()
    }

    public func registerStream(_ stream: GPURingStream) {
        input.withLock { $0.streams[stream.id] = stream }
        stream.setObserver { [weak self] _, _ in
            self?.input.withLock { $0.wake }?()
        }
        input.withLock { $0.wake }?()
    }

    // Restrict background access to CAMetalLayer's thread-safe drawable acquisition.
    private struct Surface: @unchecked Sendable {
        private let layer: CAMetalLayer
        init(_ layer: CAMetalLayer) { self.layer = layer }
        func acquire() -> CAMetalDrawable? { layer.nextDrawable() }
    }

    /// False means the display link should retry on the next refresh.
    @discardableResult
    public func render(to layer: CAMetalLayer) -> Bool {
        guard input.withLock({ state in
            if state.scheduled { return false }
            state.scheduled = true
            return true
        }) else { return false }
        let surface = Surface(layer)
        renderQueue.async { [self] in
            defer { input.withLock { $0.scheduled = false } }
            let snapshot = input.withLock { $0 }
            guard let scene = snapshot.scene, scene.viewport.width > 0, scene.viewport.height > 0,
                  scene.scale > 0 else { return }
            guard let drawable = surface.acquire() else {
                snapshot.wake?()
                return
            }
            do {
                _ = try encode(scene, streams: snapshot.streams, target: drawable.texture,
                               drawable: drawable, serial: snapshot.serial, crtEnvelope: snapshot.envelope,
                               screenEffect: snapshot.screenEffect)
            } catch {
                Logger(subsystem: "Swiftal", category: "Metal").error("Encoding failed: \(String(describing: error))")
            }
        }
        return true
    }

    private struct Pending {
        let command: MTLCommandBuffer
        let cpu: RenderMetrics

        func finish() throws -> RenderMetrics {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw command.error ?? MetalRenderError.commandFailed }
            var result = cpu
            result.gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1000
            return result
        }
    }

    // Matches Uniforms in SwiftalShaders.
    private struct Uniforms {
        var viewport: SIMD2<Float>
        var pixel, flash: Float
        var scale: SIMD2<Float>
        var brightness, alpha: Float
        var beam = SIMD4<Float>.zero
        var raster = SIMD2<Float>.zero
    }

    private func encode(_ scene: RenderScene, streams: [UInt32: GPURingStream],
                        target: MTLTexture, drawable: CAMetalDrawable? = nil,
                        serial: UInt64? = nil, crtEnvelope: CRTEnvelope = .identity,
                        screenEffect: CRTScreenEffect = .off) throws -> Pending {
        flights.wait()
        let index = free.withLock { $0.removeLast() }
        let frame = frames[index]
        var committed = false
        defer { if !committed { releaseSlot(index) } }
        let start = CACurrentMediaTime()
        try frame.prepare(scene, serial: serial, device: device)
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        let intermediate = screenEffect.enabled ? try frame.sceneTexture(for: target) : nil
        attachment.texture = intermediate ?? target
        attachment.loadAction = .clear
        attachment.storeAction = .store
        let c = scene.clearColor
        attachment.clearColor = MTLClearColorMake(Double(c.r*c.a), Double(c.g*c.a), Double(c.b*c.a), Double(c.a))
        guard let command = commands.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { throw MetalRenderError.allocation }
        var stats = RenderMetrics()
        stats.primitiveCount = scene.primitives.count
        do {
            defer { encoder.endEncoding() }
            var uniforms = Uniforms(
                viewport: SIMD2(scene.viewport.width, scene.viewport.height),
                pixel: 1 / scene.scale, flash: crtEnvelope.flash,
                scale: SIMD2(crtEnvelope.scaleX, crtEnvelope.scaleY),
                brightness: crtEnvelope.brightness, alpha: crtEnvelope.alpha
            )
            if let fx = crtEnvelope.phosphor {
                uniforms.beam = SIMD4(fx.beamWidthFraction, fx.beamHeight, fx.beamOpacity, fx.dotOpacity)
                uniforms.raster = SIMD2(fx.scanlineOpacity, fx.bloomOpacity)
            }
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
            if frame.shapeCount > 0, let shapes = frame.shapes.storage {
                encoder.drawBatch(shaders.shapes, shapes, count: frame.shapeCount)
                stats.drawCallCount += 1
            }
            if !frame.sparkSlots.isEmpty {
                stats.drawCallCount += try frame.spark.encode(frame.sparkSlots, streams: streams,
                                                              encoder: encoder, state: shaders.spark)
            }
            stats.glyphCount = frame.glyphCount
            if frame.glyphCount > 0, let glyphs = frame.glyphs.storage {
                encoder.setFragmentTexture(frame.atlas.texture, index: 0)
                encoder.drawBatch(shaders.text, glyphs, count: frame.glyphCount)
                stats.drawCallCount += 1
            }
            if crtEnvelope.phosphor != nil {
                encoder.setRenderPipelineState(shaders.emission)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                stats.drawCallCount += 1
            }
        }
        if let intermediate {
            if crtPipeline == nil { crtPipeline = try shaders.makeCRTPostProcess() }
            attachment.texture = target
            attachment.loadAction = .dontCare
            guard let crtPipeline, let post = command.makeRenderCommandEncoder(descriptor: pass)
            else { throw MetalRenderError.allocation }
            post.setRenderPipelineState(crtPipeline)
            post.setFragmentTexture(intermediate, index: 0)
            let fx = screenEffect
            var controls = SIMD8(fx.curvature, fx.scanlineIntensity, fx.grilleIntensity, fx.chromaticAberration,
                                 fx.vignette, fx.bloom, fx.glitchIntensity, fx.time)
            post.setFragmentBytes(&controls, length: MemoryLayout.size(ofValue: controls), index: 0)
            post.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            post.endEncoding()
            stats.drawCallCount += 1
        }
        if let drawable { command.present(drawable) }
        stats.cpuEncodeMS = (CACurrentMediaTime() - start) * 1000
        command.addCompletedHandler { [self, stats] completed in
            defer { releaseSlot(index) }
            guard completed.status == .completed else {
                Logger(subsystem: "Swiftal", category: "Metal").error("GPU failure: \(String(describing: completed.error))")
                return
            }
            let duration = (completed.gpuEndTime - completed.gpuStartTime) * 1000
            telemetry.withLock { latest in
                let counter = latest.frameCounter
                latest = stats
                latest.frameCounter = counter &+ 1
                latest.gpuMS = duration
            }
        }
        committed = true
        command.commit()
        return Pending(command: command, cpu: stats)
    }

    private func releaseSlot(_ index: Int) {
        free.withLock { $0.append(index) }
        flights.signal()
    }
}

extension MetalBackgroundRenderer {
    // DispatchQueue.sync can execute inline on the main thread. Always dispatch
    // asynchronously, even for the two blocking headless entry points.
    private func offscreen<T: Sendable>(_ work: @escaping @Sendable () throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        renderQueue.async {
            let value = Result { try work() }
            result.withLock { $0 = value }
            done.signal()
        }
        done.wait()
        return try result.withLock { $0! }.get()
    }

    private func target(_ scene: RenderScene) throws -> MTLTexture {
        let w = ceil(scene.viewport.width * scene.scale), h = ceil(scene.viewport.height * scene.scale)
        guard scene.scale > 0, w > 0, h > 0, w <= 16384, h <= 16384 else {
            throw MetalRenderError.invalidDimensions
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(w),
                                                           height: Int(h), mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        return texture
    }

    public func renderOffscreen(scene: RenderScene, streams: [GPURingStream] = [],
                                crtEnvelope: CRTEnvelope = .identity,
                                screenEffect: CRTScreenEffect = .off) throws -> CGImage {
        try offscreen { [self] in
            var sources = input.withLock { $0.streams }
            for stream in streams { sources[stream.id] = stream }
            let texture = try target(scene)
            _ = try encode(scene, streams: sources, target: texture, crtEnvelope: crtEnvelope,
                           screenEffect: screenEffect).finish()
            let w = texture.width, h = texture.height
            var data = Data(count: w * h * 4)
            data.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
            guard let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw MetalRenderError.allocation }
            return image
        }
    }

    /// Measure one submitted frame, including live scene-serial reuse on envelope-only updates.
    /// Blocks until completion. Target allocation and synchronization are outside the encode interval.
    public func measureSubmittedFrame(screenEffect: CRTScreenEffect? = nil) throws -> RenderMetrics {
        try offscreen { [self] in
            let snapshot = input.withLock { $0 }
            guard let scene = snapshot.scene else { throw MetalRenderError.noScene }
            return try encode(scene, streams: snapshot.streams, target: target(scene),
                              serial: snapshot.serial, crtEnvelope: snapshot.envelope,
                              screenEffect: screenEffect ?? snapshot.screenEffect).finish()
        }
    }

    /// Excludes allocation, warmup, readback and slot waits. GPU intervals use Metal timestamps.
    public func benchmarkOffscreen(scene: RenderScene, iterations: Int = 30) throws -> OffscreenBenchmark {
        guard iterations > 0 else { throw MetalRenderError.invalidIterations }
        return try offscreen { [self] in
            let sources = input.withLock { $0.streams }
            let targets = try (0..<3).map { _ in try target(scene) }
            var pending = [Pending]()
            for texture in targets { pending.append(try encode(scene, streams: sources, target: texture)) }
            for frame in pending { _ = try frame.finish() }
            pending.removeAll()
            var results = [RenderMetrics]()
            let start = CACurrentMediaTime()
            for i in 0..<iterations {
                if pending.count == 3 { results.append(try pending.removeFirst().finish()) }
                pending.append(try encode(scene, streams: sources, target: targets[i % 3]))
            }
            for frame in pending { results.append(try frame.finish()) }
            return OffscreenBenchmark(results, elapsed: CACurrentMediaTime() - start)
        }
    }
}
