import Foundation
import Swiftal
#if canImport(Metal)
import Metal
#endif

/// One small ring per window. Keep the previous scene's texture alive while
/// the layout worker publishes a new projection. Reading a story costs no redraw
/// of the terrain until the age, camera or display size changes.
final class GlobeTexture: @unchecked Sendable {
    private struct Request: Equatable {
        let globe: Globe
        let age: Int
        let fraction: Float
        let width, height: Int
    }
    private let lock = NSLock()
    private let prefix = "EarthStory-" + UUID().uuidString
    private var previous: Request?
    private var revision: UInt64 = 0
    private var key: TextureKey { TextureKey("\(prefix)-\(revision % 3)", revision: revision) }
    private static let source = Relief.resource("Globe", ext: "shader").flatMap { String(data: $0, encoding: .utf8) }
    #if os(Windows)
    private typealias Input = WindowsTexturePlane
    let target = Signal<WindowsTextureStore?>(nil)
    private static let program: WindowsPixelProgram? = {
        guard let source else { return nil }
        do { return try WindowsPixelProgram(source: source) }
        catch { print("Direct3D shader compilation failed", error); return nil }
    }()
    var accelerated: Bool { Self.program != nil }
    #else
    private typealias Input = MTLTexture
    private let registry = try? SwiftalMetalContext.shared().textures
    private lazy var queue = registry?.device.makeCommandQueue()
    private lazy var program: MTLComputePipelineState? = {
        guard let source = Self.source, let device = registry?.device else { return nil }
        do {
            let library = try device.makeLibrary(source: source, options: nil)
            guard let function = library.makeFunction(name: "drawGlobe") else { return nil }
            return try device.makeComputePipelineState(function: function)
        } catch { print("Metal shader compilation failed", error); return nil }
    }()
    var accelerated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return program != nil
    }

    deinit {
        for i in 0..<3 { registry?.remove(TextureKey("\(prefix)-\(i)")) }
    }
    #endif

    // The lock protects the cache and the monotonically increasing scene key.
    // A negative ID denotes the motion field leaving the corresponding age.
    private var inputs = [Int: Input]()
    private func plane(_ id: Int, _ bytes: [UInt8], width: Int, height: Int, channels: Int) -> Input? {
        if let existing = inputs[id] { return existing }
        #if os(Windows)
        guard let texture = WindowsTexturePlane(bytes, width: width, height: height, channels: channels) else {
            return nil
        }
        #else
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: channels == 1 ? .r8Unorm : .rg8Unorm,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = registry?.device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: width*channels)
        }
        #endif
        inputs[id] = texture
        return texture
    }

    private func drawGPU(_ frame: TerrainFrame, _ globe: Globe, size: Size2D, width: Int, height: Int) -> Bool {
        let a = frame.first, b = frame.last, flow = frame.field
        guard let left = plane(a.age, a.grid, width: a.width, height: a.height, channels: 1),
              let right = plane(b.age, b.grid, width: b.width, height: b.height, channels: 1),
              let motion = plane(-1-a.age, flow.bytes, width: flow.width, height: flow.width/2, channels: 2)
        else { return false }
        if inputs.count > 6 { inputs = inputs.filter { $0.key == a.age || $0.key == b.age || $0.key == -1-a.age } }
        let uniforms = frame.uniforms(globe, size: size)
        #if os(Windows)
        guard let program = Self.program, let store = target.peek() else { return false }
        return store.register(program, planes: [left, right, motion], uniforms: uniforms,
                              width: width, height: height, for: key)
        #else
        guard let program, let registry, let command = queue?.makeCommandBuffer() else { return false }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let output = registry.device.makeTexture(descriptor: descriptor),
              let encoder = command.makeComputeCommandEncoder() else { return false }
        encoder.setComputePipelineState(program)
        encoder.setTexture(left, index: 0)
        encoder.setTexture(right, index: 1)
        encoder.setTexture(motion, index: 2)
        encoder.setTexture(output, index: 3)
        uniforms.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        let w = program.threadExecutionWidth
        let h = min(8, program.maxTotalThreadsPerThreadgroup/w)
        encoder.dispatchThreadgroups(MTLSize(width: (width+w-1)/w, height: (height+h-1)/h, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
        command.commit()
        // Swiftal consumes this texture from another queue. Publish only a
        // finished, immutable frame, including during synchronous offscreen use.
        command.waitUntilCompleted()
        return command.status == .completed && registry.register(output, for: key)
        #endif
    }

    func texture(for globe: Globe, frame: TerrainFrame, size: Size2D, preview: Bool) -> TextureKey? {
        #if os(Windows)
        guard let target = target.value else { return nil }
        #else
        guard let registry else { return nil }
        #endif
        let relief = frame.first
        guard frame.last.available, relief.available, size.width > 0, size.height > 0 else { return nil }
        #if DEBUG
        let maximum: Float = accelerated ? 1180 : (preview ? 224 : 550)
        #else
        let maximum: Float = accelerated ? 1920 : (preview ? 452 : 1180)
        #endif
        let scale = min(1.55, maximum / max(size.width, size.height))
        let w = max(1, Int((size.width * scale).rounded()))
        let h = max(1, Int((size.height * scale).rounded()))
        let request = Request(globe: globe, age: relief.age, fraction: frame.fraction, width: w, height: h)
        lock.lock()
        defer { lock.unlock() }
        if previous == request { return key }
        revision &+= 1
        previous = nil
        if drawGPU(frame, globe, size: size, width: w, height: h) {
            previous = request
            return key
        }
        let pixels = relief.render(globe, width: w, height: h, transition: frame)
        #if os(Windows)
        guard target.register(pixels, width: w, height: h, for: key) else { return nil }
        #else
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: w, height: h, mipmapped: false)
        // Match SwiftalTextureRegistry's CPU upload path on both Intel and Apple silicon.
        // Let Metal choose the device's default storage mode.
        descriptor.usage = .shaderRead
        guard let texture = registry.device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: 4 * w)
        }
        guard registry.register(texture, for: key) else { return nil }
        #endif
        previous = request
        return key
    }
}
