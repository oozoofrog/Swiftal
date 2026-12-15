import Foundation
import Metal
import SwiftalCore
import os

// Each field has the same 16-byte alignment and stride in Swift and Metal (128 bytes).
// `info.x` packs kind (bits 0-7), flags (bit 8 = linear gradient) and the coordinate-space id (bits 16-31).
// A gradient stores its end colour in `motion` and its angle bits in `info.z`; procedural effects use those
// fields too, so a primitive with a GPU effect ignores its gradient.
struct Instance {
    var frame: SIMD4<Float>
    var clip: SIMD4<Float>
    var fill: SIMD4<Float>
    var border: SIMD4<Float>
    var style: SIMD4<Float>
    var params: SIMD4<Float>
    var info: SIMD4<UInt32>
    var motion: SIMD4<Float>

    static let gradientFlag: UInt32 = 1 << 8

    // Inlined into the encode loop so it writes straight into the instance buffer; outlined, it went
    // through a stack temporary and cost ~25% more CPU encode on 10k-shape scenes.
    @inline(__always)
    init(_ p: RenderPrimitive) {
        frame = p.frame.vector
        clip = p.clipRect.vector
        fill = p.fill.simd
        border = p.borderColor.simd
        style = .init(p.cornerRadius, p.borderWidth, p.glowRadius, p.opacity)
        params = .init(p.param0, p.param1, p.param2, p.param3)
        info = .init(p.kind.rawValue | min(p.scrollGroup, 0xFFFF) << 16, 0, 0, p.scrollGroup == 0 ? 0 : 1)
        motion = .init(p.motion.pivot.x, p.motion.pivot.y, p.motion.rate, p.motion.phase)
        // Plain shapes take only the straight-line path above (the 10k-instance encode loop); gradients,
        // images and effects are rare and handled out of line so they don't bloat it.
        if p.styleFlags != 0 || p.kind == .image || p.effect != nil { applyStyle(p) }
    }

    @inline(never)
    private mutating func applyStyle(_ p: RenderPrimitive) {
        if p.styleFlags & 0x80 != 0, p.kind == .circle || p.kind == .glassPanel
            || (p.effect == nil && (p.kind == .roundedRect || p.kind == .chamferRect)) {
            motion = LinearGradient.unpackColor(p.gradientEndRGBA).simd
            info.x |= Self.gradientFlag
            info.z = LinearGradient.unpackAngle(p.gradientAngleBits).bitPattern
        }
        if p.kind == .image {
            info.y = UInt32(p.styleFlags & 0x3)
            info.z = p.streamID
            if params.z <= 0 || params.w <= 0 { params = .init(0, 0, 1, 1) }
        }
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

/// Matches `Space` in SwiftalShaders.metal (32 bytes).
struct SpaceGPU {
    var clip: SIMD4<Float>
    var translate: SIMD2<Float>
    var scale: Float
    var pad: Float = 0

    init(_ s: SpaceTransform) {
        clip = s.clip.vector
        translate = SIMD2(s.translation.x, s.translation.y)
        scale = s.scale
    }
}

struct SwiftalShaders {
    private final class BundleLocator {}

    /// Compiled on first use so scenes without images keep the v0.6 pipeline set.
    final class LazyPipeline: @unchecked Sendable {
        private let make: () throws -> MTLRenderPipelineState
        private let state = OSAllocatedUnfairLock<MTLRenderPipelineState?>(uncheckedState: nil)
        init(_ make: @escaping () throws -> MTLRenderPipelineState) { self.make = make }
        var isLoaded: Bool { state.withLockUnchecked { $0 != nil } }
        func get() throws -> MTLRenderPipelineState {
            try state.withLockUnchecked { cached in
                if let cached { return cached }
                let made = try make()
                cached = made
                return made
            }
        }
    }

    let shapes, text, spark, emission: MTLRenderPipelineState
    let image: LazyPipeline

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
        image = LazyPipeline { try pipeline("shapeVertex", "image") }
    }
}
