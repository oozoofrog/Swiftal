import Foundation
import Metal
import SwiftalCore
import simd

// Each field has the same 16-byte alignment and stride in Swift and Metal (128 bytes).
// `info.x` packs kind (bits 0-7), flags (bit 8 = linear gradient, bits 9-11 = glass profile, bit 12 = dark, bit 13 = window glass, bit 14 = spinning point, bit 15 = flow point) and the coordinate-space id (bits 16-31).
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
        if p.isSpinningPoint { info.x |= 1 << 14 }
        if p.isFlowPoint { info.x |= 1 << 15 }
        if let profile = p.glassProfile {
            info.x |= UInt32(profile.rawValue) << 9
            if p.isWindowGlass { info.x |= 1 << 13 }
            if p.glassAppearance == .dark { info.x |= 1 << 12 }
        }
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

/// Matches `Space` in SwiftalShaders.metal (32 bytes). `layerIndex` 0 keeps the flat 2D projection
/// (bit-identical to v0.7); `k > 0` projects through `SpatialLayerGPU` slot `k - 1`.
struct SpaceGPU {
    var clip: SIMD4<Float>
    var translate: SIMD2<Float>
    var scale: Float
    var layerIndex: UInt32 = 0

    init(_ s: SpaceTransform) {
        clip = s.clip.vector
        translate = SIMD2(s.translation.x, s.translation.y)
        scale = s.scale
        layerIndex = s.projection?.layerSlot ?? 0
    }
}

/// Matches `SpatialLayer` in SwiftalShaders.metal (80 bytes): flat view point → clip space, plus
/// `params` = (opacity, projected points per flat point, depth brightness, flags: bit 0 = depth tested).
struct SpatialLayerGPU {
    var mvp: simd_float4x4
    var params: SIMD4<Float>

    static let zero = SpatialLayerGPU(mvp: matrix_identity_float4x4, params: .zero)
    /// Largest table passed inline with `setVertexBytes` (51 × 80 = 4080 bytes <= 4 KB).
    static let inlineLimit = 51

    init(mvp: simd_float4x4, params: SIMD4<Float>) {
        self.mvp = mvp
        self.params = params
    }

    init(_ p: SpaceProjection, depthTested: Bool) {
        mvp = p.mvp
        params = SIMD4(max(0, min(1, p.opacity)), max(p.minScale, 1e-3), max(0, min(1, p.brightness)),
                       depthTested ? 1 : 0)
    }

    /// Layer table for a resolved space list (`table[slot - 1]`), empty for flat scenes.
    static func table(_ spaces: [SpaceTransform], depthTested: Bool) -> [SpatialLayerGPU] {
        var table = [SpatialLayerGPU]()
        for space in spaces {
            guard let p = space.projection, p.layerSlot > 0 else { continue }
            let slot = Int(p.layerSlot)
            if table.count < slot { table.append(contentsOf: repeatElement(.zero, count: slot - table.count)) }
            table[slot - 1] = SpatialLayerGPU(p, depthTested: depthTested)
        }
        return table
    }
}

/// Matches `MeshUniforms` in SwiftalShaders.metal (192 bytes, inline `setVertexBytes` per mesh draw).
struct MeshUniforms {
    var mvp: simd_float4x4
    var model: simd_float4x4
    /// `xyz` camera eye (parallax-shifted), `w` depth brightness.
    var eye: SIMD4<Float>
    /// debug depth (0 / 1), near (glyph overlay: surface opacity or -1), far, opacity.
    var params: SIMD4<Float>

    /// World center, unit, amount. Mode zero disables shading, including for depth inspection.
    var ink = SIMD4<Float>.zero
    var inkMode = SIMD4<Float>.zero

    init(_ m: ResolvedMesh3D, reduceMotion: Bool = false) {
        mvp = m.mvp
        model = m.model
        eye = SIMD4(m.eye, max(0, min(1, m.brightness)))
        params = SIMD4(m.debugDepth ? 1 : 0, m.near, m.far, m.opacity)
        if !m.debugDepth, let material = m.reliefInk, material.isEnabled {
            if material.glyphOverlay { params.y = material.surfaceOpacity ?? -1 }
            ink = SIMD4(material.center.x, material.center.y, material.unit, min(1, material.amount))
            let moving: Float = material.animated && !reduceMotion ? 1 : 0
            if let glow = material.anchoredParameters {
                let mode: Float = if case .tremor = material.glyphMotion { 3 } else { 2 }
                inkMode = SIMD4(glow.x, moving, glow.y, mode)
            } else {
                inkMode = SIMD4(Float(material.pattern.rawValue), moving,
                                material.particlesOnly ? 1 : 0, material.glyphOverlay ? 1 : 0)
            }
        }
    }
}

struct SwiftalShaders {
    private final class BundleLocator {}

    /// Depth-attachment variants of every pass-2 pipeline plus the opaque mesh pipeline (Pass 1).
    final class Spatial {
        let shapes, text, spark, image, emission, mesh, line: MTLRenderPipelineState
        /// `lessEqual` + depth write (opaque meshes).
        let opaque: MTLDepthStencilState
        /// `lessEqual`, no depth write (surfaces, glyphs, VFX, 3D lines).
        let translucent: MTLDepthStencilState
        static let pipelineCount = 7

        init(shapes: MTLRenderPipelineState, text: MTLRenderPipelineState, spark: MTLRenderPipelineState,
             image: MTLRenderPipelineState, emission: MTLRenderPipelineState, mesh: MTLRenderPipelineState,
             line: MTLRenderPipelineState, opaque: MTLDepthStencilState, translucent: MTLDepthStencilState) {
            self.shapes = shapes
            self.text = text
            self.spark = spark
            self.image = image
            self.emission = emission
            self.mesh = mesh
            self.line = line
            self.opaque = opaque
            self.translucent = translucent
        }
    }

    /// Mesh and line pipelines for viewports with `DepthBufferMode.off` (paint order, no depth attachment).
    struct FlatSpatial {
        let mesh, line: MTLRenderPipelineState
        static let pipelineCount = 2
    }

    /// Made with the context and shared by its views.
    let shapes, text, spark, emission, crt: MTLRenderPipelineState
    static let sharedPipelineCount = 5
    private let device: MTLDevice
    let library: MTLLibrary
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
        // The checked-in metallib targets macOS. Compile the same source with
        // the destination's Metal compiler on UIKit devices and simulators.
        #if os(macOS)
        let binary = bundle?.url(forResource: "SwiftalShaders", withExtension: "metallib")
        #else
        let binary: URL? = nil
        #endif
        if let url = binary {
            library = try device.makeLibrary(URL: url)
            usedPrecompiledLibrary = true
        } else if let url = bundle?.url(forResource: "SwiftalShaders", withExtension: "metal") {
            library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
            usedPrecompiledLibrary = false
        } else {
            throw CocoaError(.fileNoSuchFile)
        }
        self.library = library
        self.device = device
        let made = try Self.compile([Recipe("screenVertex", "crtPostProcess", blend: false), Recipe("shapeVertex", "shape"),
                                     Recipe("glyphVertex", "ink"), Recipe("screenVertex", "emission"),
                                     Recipe("shapeVertex", "wave")], from: library)
        (crt, shapes, text, emission, spark) = (made[0], made[1], made[2], made[3], made[4])
    }

    /// The functions and the format of one pipeline.
    private struct Recipe: Sendable {
        let vertex: String, fragment: String?
        let blend, depth: Bool

        init(_ vertex: String, _ fragment: String?, blend: Bool = true, depth: Bool = false) {
            (self.vertex, self.fragment, self.blend, self.depth) = (vertex, fragment, blend, depth)
        }

        func compile(from library: MTLLibrary) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            if let fragment { descriptor.fragmentFunction = library.makeFunction(name: fragment) }
            else { descriptor.colorAttachments[0].writeMask = [] }
            if depth { descriptor.depthAttachmentPixelFormat = .depth32Float }
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = blend
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try library.device.makeRenderPipelineState(descriptor: descriptor)
        }
    }

    /// Metal keeps what it compiled, so a pipeline that a task compiled is ready when a thread asks for it.
    /// This matters while the cache of Metal is empty.
    private static func prepare(_ recipes: [Recipe], from library: MTLLibrary) {
        Task.detached(priority: .high) {
            for recipe in recipes { _ = try? recipe.compile(from: library) }
        }
    }

    /// This thread compiles from the start of the list and a task from its end. Put the longest one first.
    private static func compile(_ recipes: [Recipe], from library: MTLLibrary) throws -> [MTLRenderPipelineState] {
        prepare(recipes.dropFirst().reversed(), from: library)
        return try recipes.map { try $0.compile(from: library) }
    }

    /// Pipelines that only some scenes need, compiled on first use. Each view has its own, so no view waits for the
    /// compiler of another one.
    final class Extras {
        final class Lazy<Value> {
            private let make: () throws -> Value
            private var value: Value?
            init(_ make: @escaping () throws -> Value) { self.make = make }
            var isLoaded: Bool { value != nil }
            func get() throws -> Value {
                if let value { return value }
                let made = try make()
                value = made
                return made
            }
        }
        typealias LazyPipeline = Lazy<MTLRenderPipelineState>

        /// The pipelines of glass panels.
        struct Glass {
            /// Glass that reads whole levels, and glass that reads the parts in a `GlassPatch`.
            let whole, patch: LazyPipeline
            /// `copy` begins the pass of the picture after a panel. The others draw smaller copies.
            let copy, shrink, shrinkPatch: LazyPipeline
        }

        let morph, morphDepth, copyScene, attraction, tileRays, glyphDepth, glyphSurface, image: LazyPipeline
        let spatial: Lazy<Spatial>
        let flatSpatial: Lazy<FlatSpatial>
        private let glass, glassDepth: Glass

        func glass(depth: Bool) -> Glass { depth ? glassDepth : glass }

        /// Pipelines of images, morphs and 3D scenes that this view compiled.
        var count: Int {
            [image, morph, morphDepth, glyphDepth, glyphSurface].count(where: \.isLoaded)
                + (spatial.isLoaded ? Spatial.pipelineCount : 0) + (flatSpatial.isLoaded ? FlatSpatial.pipelineCount : 0)
        }

        init(_ shaders: SwiftalShaders) {
            let library = shaders.library, device = shaders.device
            func pipeline(_ vertex: String, _ fragment: String?, blend: Bool = true, depth: Bool = false) throws -> MTLRenderPipelineState {
                try Recipe(vertex, fragment, blend: blend, depth: depth).compile(from: library)
            }
            morph = LazyPipeline { try pipeline("morphVertex", "morphFragment") }
            morphDepth = LazyPipeline { try pipeline("morphVertex", "morphFragment", depth: true) }
            let shrink = Recipe("screenVertex", "shrinkScene", blend: false), shrinkPatch = Recipe("screenVertex", "shrinkPatch", blend: false)
            let (levels, parts) = (LazyPipeline { try shrink.compile(from: library) }, LazyPipeline { try shrinkPatch.compile(from: library) })
            func glass(depth: Bool) -> Glass {
                let whole = Recipe("shapeVertex", "glassFragment", blend: false, depth: depth), patch = Recipe("shapeVertex", "glassPatch", blend: false, depth: depth)
                let copy = Recipe("screenVertex", "copyScene", blend: false, depth: depth)
                return Glass(whole: LazyPipeline { try whole.compile(from: library) }, patch: LazyPipeline { try patch.compile(from: library) },
                             copy: LazyPipeline {
                                 // The first panel needs `copy` first. A task compiles the others at the same time, from the last one on.
                                 SwiftalShaders.prepare([patch, shrinkPatch, whole, shrink], from: library)
                                 return try copy.compile(from: library)
                             }, shrink: levels, shrinkPatch: parts)
            }
            self.glass = glass(depth: false)
            glassDepth = glass(depth: true)
            glyphDepth = LazyPipeline { try pipeline("mesh3DVertex", nil, blend: false, depth: true) }
            glyphSurface = LazyPipeline { try pipeline("mesh3DVertex", "mesh3DFragment", depth: true) }
            attraction = LazyPipeline { try pipeline("particleVertex", "particleInk") }
            tileRays = LazyPipeline { try pipeline("tileRayVertex", "tileRayInk") }
            copyScene = LazyPipeline { try pipeline("screenVertex", "copyScene", blend: false) }
            image = LazyPipeline { try pipeline("shapeVertex", "image") }
            spatial = Lazy {
                func depthState(write: Bool) throws -> MTLDepthStencilState {
                    let descriptor = MTLDepthStencilDescriptor()
                    descriptor.depthCompareFunction = .lessEqual
                    descriptor.isDepthWriteEnabled = write
                    guard let state = device.makeDepthStencilState(descriptor: descriptor) else {
                        throw MetalRenderError.allocation
                    }
                    return state
                }
                let made = try SwiftalShaders.compile([
                    Recipe("shapeVertex", "shape", depth: true), Recipe("glyphVertex", "ink", depth: true),
                    Recipe("shapeVertex", "wave", depth: true), Recipe("shapeVertex", "image", depth: true),
                    Recipe("screenVertex", "emission", depth: true),
                    Recipe("mesh3DVertex", "mesh3DFragment", blend: false, depth: true),
                    Recipe("line3DVertex", "line3DFragment", depth: true)], from: library)
                return Spatial(shapes: made[0], text: made[1], spark: made[2], image: made[3], emission: made[4], mesh: made[5],
                               line: made[6], opaque: try depthState(write: true), translucent: try depthState(write: false))
            }
            flatSpatial = Lazy {
                FlatSpatial(mesh: try pipeline("mesh3DVertex", "mesh3DFragment", blend: false),
                            line: try pipeline("line3DVertex", "line3DFragment"))
            }
        }
    }
}
