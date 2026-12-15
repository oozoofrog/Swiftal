import Foundation
import Metal
import SwiftalCore

// Each field has the same 16-byte alignment and stride in Swift and Metal.
struct Instance {
    var frame: SIMD4<Float>
    var clip: SIMD4<Float>
    var fill: SIMD4<Float>
    var border: SIMD4<Float>
    var style: SIMD4<Float>
    var params: SIMD4<Float>
    var info: SIMD4<UInt32>
    var motion: SIMD4<Float>

    init(_ p: RenderPrimitive) {
        frame = p.frame.vector
        clip = p.clipRect.vector
        fill = p.fill.simd
        border = p.borderColor.simd
        style = .init(p.cornerRadius, p.borderWidth, p.glowRadius, p.opacity)
        params = .init(p.param0, p.param1, p.param2, p.param3)
        info = .init(p.kind.rawValue, 0, 0, p.scrollGroup == 0 ? 0 : 1)
        motion = .init(p.motion.pivot.x, p.motion.pivot.y, p.motion.rate, p.motion.phase)
        // Effects reuse the rectangle's unused params and rotation fields. Split
        // start time into 256s epochs and a remainder to preserve subframe precision.
        if let fx = p.effect, p.kind == .roundedRect || p.kind == .chamferRect {
            params = fx.parameters
            info.y = fx.kind.rawValue + 1
            info.z = fx.seed
            if fx.kind.isAdditiveVFX {
                // Additive VFX reuse free capacity: `border` carries the secondary color
                // (when no stroke is drawn), `style.z` the bloom radius, and `info.z`
                // packs seed (bits 0-15), intensity (16-23) and flags (24-31).
                info.z = fx.packedVFXInfo
                if p.borderWidth == 0 { border = fx.secondaryColor.simd }
                if fx.glow > 0 { style.z = fx.glow }
            }
            let epoch = floor(fx.startTime / GPUMotionClock.wrapPeriod)
            info.w |= UInt32(bitPattern: Int32(exactly: epoch) ?? 0) << 1
            motion = SIMD4(fx.speed, fx.phase, GPUMotionClock.wrapped(fx.startTime), fx.duration)
        }
    }
}

extension GPUEffectDescriptor {
    /// Intensity is quantized to `byte / 128`, so `1.0` round-trips exactly and the range is `0..<2`.
    static let staticFlag: UInt32 = 1 << 24

    var packedVFXInfo: UInt32 {
        let level = intensity.isFinite ? UInt32(min(255, max(0, (intensity * 128).rounded()))) : 128
        return (seed & 0xFFFF) | level << 16 | (staticUnderReduceMotion ? Self.staticFlag : 0)
    }
}

extension Rect2D {
    var vector: SIMD4<Float> { .init(x, y, width, height) }
}

struct SwiftalShaders {
    private final class BundleLocator {}

    let shapes, text, spark, emission: MTLRenderPipelineState

    let library: MTLLibrary
    let crt: MTLRenderPipelineState
    let usedPrecompiledLibrary: Bool

    private static func locateResourceBundle() -> Bundle? {
        let name = "Swiftal_SwiftalMetal.bundle"
        let classBundle = Bundle(for: BundleLocator.self)
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent(name),
            Bundle.main.bundleURL.appendingPathComponent(name),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(name),
            classBundle.resourceURL?.appendingPathComponent(name),
            classBundle.bundleURL.appendingPathComponent(name),
            classBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(name),
        ]
        for url in candidates.compactMap({ $0 }) {
            if let bundle = Bundle(url: url) { return bundle }
        }
        return nil
    }

    init(device: MTLDevice) throws {
        let bundle = Self.locateResourceBundle()
        let library: MTLLibrary
        if let url = bundle?.url(forResource: "SwiftalShaders", withExtension: "metallib") {
            library = try device.makeLibrary(URL: url)
            usedPrecompiledLibrary = true
        } else if let url = bundle?.url(forResource: "SwiftalShaders", withExtension: "metal") {
            library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
            usedPrecompiledLibrary = false
        } else {
            throw CocoaError(.fileNoSuchFile)
        }
        self.library = library
        func pipeline(_ vertex: String, _ fragment: String, blend: Bool = true) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = blend
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        crt = try pipeline("screenVertex", "crtPostProcess", blend: false)
        shapes = try pipeline("shapeVertex", "shape")
        text = try pipeline("glyphVertex", "ink")
        emission = try pipeline("screenVertex", "emission")
        spark = try pipeline("shapeVertex", "wave")
    }
}
