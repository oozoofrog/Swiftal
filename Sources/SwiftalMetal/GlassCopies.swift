import Metal
import simd
import SwiftalCore

/// The blur of one glass shape with a profile, and the smaller copies of the scene that it reads.
struct GlassBlur: Equatable {
    /// The smallest and the largest radius in points, as in `glassFace` of SwiftalShaders.metal.
    private let radii: ClosedRange<Float>
    /// How much of the lens and of the push of a pressed pointer arrives.
    private let push: Float
    private let profile: GlassProfile
    let frame: Rect2D
    /// The shorter side of the shape in points.
    private let side: Float
    /// Index into the spaces of the scene.
    let space: Int

    /// Nil when the shape reads only the scene in its full size.
    init?(_ item: RenderPrimitive) {
        guard let profile = item.glassProfile else { return nil }
        if item.isWindowGlass {
            guard item.param2 > 0 else { return nil }
            radii = item.param2...item.param2
        } else {
            radii = switch profile {
            case .macOSRegular: 4...(item.glassAppearance == .dark ? 10 : 13.5)
            case .macOSClear: 9.3...18.7
            case .iOSRegular: 5.9...16.05
            case .iOSClear: 1.35...1.35
            }
        }
        push = item.isWindowGlass ? abs(item.param3) : 1
        self.profile = profile
        side = min(item.frame.width, item.frame.height)
        // The glow makes the quad of the shader larger.
        let glow = 3 * max(0, item.glowRadius), box = item.frame
        frame = Rect2D(x: box.x - glow, y: box.y - glow, width: box.width + 2 * glow, height: box.height + 2 * glow)
        space = Int(min(item.scrollGroup, 0xFFFF))
    }

    /// The levels that `glassBlur` mixes, of a pyramid that ends at `last`. The GPU rounds a level to a small fraction.
    func levels(pixelsPerPoint: ClosedRange<Float>, last: Int) -> ClosedRange<Int> {
        func level(_ pixels: Float) -> Float { min(Float(last), log2(max(1, 1.2 * pixels))) }
        let first = Int(max(0, level(radii.lowerBound * pixelsPerPoint.lowerBound) - 1 / 32))
        let end = Int((level(radii.upperBound * pixelsPerPoint.upperBound) + 1 / 32).rounded(.up))
        return first...max(first, min(last, end))
    }

    /// How far in points the edge can move the picture, as in `glassDisplacement`. There no side is shorter than a pixel.
    private func bend(pixel: Float) -> Float {
        let side = max(side, pixel)
        let bend = switch profile {
        case .macOSRegular: min(48.83, 0.412 * side)
        case .macOSClear: min(56.71, 0.635 * side)
        case .iOSRegular: min(11.7, 0.115 * side)
        case .iOSClear: min(62.15, 0.67 * side)
        }
        return push * bend
    }

    /// The part that the glass reads of a picture with `size` pixels, which shows the whole viewport.
    func part(of size: SIMD2<Int>, in space: SpaceTransform, viewport: Size2D, pixelsPerPoint: ClosedRange<Float>,
              viewScale: Float) -> Rect2D? {
        let box = space.toView(space.quad(around: frame, viewScale: viewScale))
        // The view of a projection is never narrower than a point.
        let viewport = space.projection?.viewport ?? viewport, x = Float(size.x) / viewport.width, y = Float(size.y) / viewport.height
        // 6.2 points are the longest push of the pointer. `glassBlur` reads 1.1 radii to each side.
        let reach = (bend(pixel: 1 / pixelsPerPoint.lowerBound) + 1.1 * radii.upperBound) * pixelsPerPoint.upperBound + 6.2 * push * viewScale + 2
        let left = box.minX * x - reach, right = box.maxX * x + reach, top = box.minY * y - reach, bottom = box.maxY * y + reach
        guard [left, right, top, bottom].allSatisfy(\.isFinite) else { return nil }
        func clamp(_ position: Float, _ length: Int) -> Float { min(Float(length), max(0, position)) }
        let origin = Point2D(x: clamp(left, size.x), y: clamp(top, size.y))
        return Rect2D(x: origin.x, y: origin.y, width: clamp(right, size.x) - origin.x, height: clamp(bottom, size.y) - origin.y)
    }
}

/// The parts of some levels that one small glass panel reads. They lie below each other in one texture, so one pass draws them.
struct GlassPatch {
    struct Part: Equatable {
        let level: Int
        /// The place of the part in its level and in the texture, and its size.
        let origin, place, size: SIMD2<Int>
        /// The way from a position in the level to the texture.
        var shift: SIMD2<Float> { SIMD2<Float>(place &- origin) }
        /// The first and the last position to sample in the texture.
        var box: SIMD4<Float> { SIMD4(lowHalf: SIMD2<Float>(place) + 0.5, highHalf: SIMD2<Float>(place &+ size) - 0.5) }
    }
    let parts: [Part]
    /// A part of level 2, in a texture of its own. The levels from 3 on need too many samples from the picture itself.
    let quarter: Part?
    let size: SIMD2<Int>
    private let picture: SIMD2<Int>
    private let last: Int

    static func size(of level: Int, in picture: SIMD2<Int>) -> SIMD2<Int> { SIMD2(max(1, picture.x >> level), max(1, picture.y >> level)) }

    init(_ rect: Rect2D, of picture: SIMD2<Int>, levels: ClosedRange<Int>, last: Int) {
        /// The pixels of `level` that linear samples between `low` and `high` read. Both are positions in a picture `from` pixels long.
        func range(_ low: Float, _ high: Float, _ from: Int, _ to: Int) -> Range<Int> {
            let scale = Float(to) / Float(from), first = min(to - 1, max(0, Int((low * scale).rounded(.down)) - 1))
            return first..<max(first + 1, min(to, Int((high * scale).rounded(.up)) + 1))
        }
        var parts = [Part](), size = SIMD2<Int>.zero, need = (x: 0..<1, y: 0..<1)
        for level in levels {
            let full = Self.size(of: level, in: picture)
            need = (range(rect.minX, rect.maxX, picture.x, full.x), range(rect.minY, rect.maxY, picture.y, full.y))
            let own = SIMD2(need.x.count, need.y.count)
            parts.append(Part(level: level, origin: SIMD2(need.x.lowerBound, need.y.lowerBound), place: SIMD2(0, size.y), size: own))
            size = SIMD2(max(size.x, own.x), size.y + own.y)
        }
        // The last level reaches farthest. Follow its steps down to level 2.
        for level in (2..<max(2, levels.upperBound)).reversed() {
            let from = Self.size(of: level + 1, in: picture), to = Self.size(of: level, in: picture)
            need = (range(Float(need.x.lowerBound), Float(need.x.upperBound), from.x, to.x),
                    range(Float(need.y.lowerBound), Float(need.y.upperBound), from.y, to.y))
        }
        quarter = levels.upperBound > 2 ? Part(level: 2, origin: SIMD2(need.x.lowerBound, need.y.lowerBound), place: .zero,
                                               size: SIMD2(need.x.count, need.y.count)) : nil
        (self.parts, self.size, self.picture, self.last) = (parts, size, picture, last)
    }

    /// `copies` of `glassPatch` in SwiftalShaders.metal: the last level of the picture, and from the third entry on two for each
    /// level: its full size and `shift`, then `box`.
    var table: [SIMD4<Float>] {
        var table = [SIMD4<Float>](repeating: .zero, count: 14)
        table[0].x = Float(last)
        for part in parts {
            table[2 * part.level] = SIMD4(lowHalf: SIMD2<Float>(Self.size(of: part.level, in: picture)), highHalf: part.shift)
            table[2 * part.level + 1] = part.box
        }
        return table
    }

    /// Draws `part` from another one, or from the picture.
    func controls(for part: Part, from source: Part?) -> ShrinkControls {
        let source = source ?? Part(level: 0, origin: .zero, place: .zero, size: picture)
        return ShrinkControls(size: SIMD2(UInt32(picture.x), UInt32(picture.y)), level: UInt32(part.level), from: UInt32(source.level),
                              back: -part.shift, shift: source.shift, box: source.box)
    }
}

/// Matches `Shrink` in SwiftalShaders.metal.
struct ShrinkControls {
    /// The size of the picture.
    var size: SIMD2<UInt32>
    /// The level to draw, and the level that the source holds.
    var level, from: UInt32
    /// The way from the new texture to its level, and from the level of the source to its texture.
    var back, shift: SIMD2<Float>
    /// The first and the last position to sample in the source.
    var box: SIMD4<Float>
}

/// The smaller copies of the scene that glass with a blur reads. Level 0 is the scene itself and is not here.
final class GlassLevels {
    /// The size of the scene.
    let size: SIMD2<Int>
    /// The first level in `texture`: 1, or 2 while no glass needs level 1.
    let first: Int
    let texture: MTLTexture
    /// The pass that draws a level, and the texture to read it.
    let passes: [(pass: MTLRenderPassDescriptor, view: MTLTexture)]

    /// Six reductions cover 3x displays.
    static func last(for scene: MTLTexture) -> Int {
        min(6, Int.bitWidth - max(scene.width, scene.height).leadingZeroBitCount - 1)
    }

    init(for scene: MTLTexture, from first: Int) throws {
        let count = Self.last(for: scene) - first + 1
        let texture = try scene.device.makeSceneTexture(width: max(1, scene.width >> first), height: max(1, scene.height >> first), levels: count)
        passes = try (0..<count).map { level in
            guard let view = texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D,
                                                     levels: level..<level + 1, slices: 0..<1)
            else { throw MetalRenderError.allocation }
            return (MTLRenderPassDescriptor(drawing: texture, level: level), view)
        }
        (size, self.first, self.texture) = (SIMD2(scene.width, scene.height), first, texture)
    }
}

extension MTLDevice {
    func makeSceneTexture(width: Int, height: Int, levels: Int = 1) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.mipmapLevelCount = levels
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        guard let texture = makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        return texture
    }
}

extension SpaceTransform {
    /// The quad of the shader for a shape: one pixel larger on each side, where a layer is smallest.
    func quad(around frame: Rect2D, viewScale: Float) -> Rect2D {
        let border = 1 / (scale * viewScale * max(projection?.minScale ?? 1, 1e-3))
        return Rect2D(x: frame.x - border, y: frame.y - border, width: frame.width + 2 * border, height: frame.height + 2 * border)
    }

    /// The smallest and the largest number of pixels that a point of a shape can have in the shader. Nil when nothing bounds them.
    /// `target` is the size of the target in pixels. While a view changes its size it differs from the view times `viewScale`.
    func pixelsPerPoint(in frame: Rect2D, viewScale: Float, target: SIMD2<Float>) -> ClosedRange<Float>? {
        guard scale > 0, scale * viewScale > 0, (scale * viewScale).isFinite else { return nil }
        guard let projection else { return scale * viewScale...scale * viewScale }
        // `v = inverse * (x, y, 1)` gives the flat point `v.xy / v.z`. Two pixels side by side differ by
        // `(inverse.x.xy * v.z - v.xy * inverse.x.z) / (v.z * next.z)`. The part above the line and `v.z` are linear,
        // so their values at the corners bound them for the whole shape, and their slopes for two pixels around it.
        let quad = quad(around: frame, viewScale: viewScale), flat = toFlat(quad), inverse = projection.invHomography
        let x = inverse.columns.0 * projection.viewport.width / target.x, y = inverse.columns.1 * projection.viewport.height / target.y
        var corners = [SIMD3<Float>]()
        for corner in [Point2D(x: flat.minX, y: flat.minY), Point2D(x: flat.maxX, y: flat.minY),
                       Point2D(x: flat.minX, y: flat.maxY), Point2D(x: flat.maxX, y: flat.maxY)] {
            guard let point = projection.project(flat: corner)?.point else { return nil }
            corners.append(inverse * SIMD3(point.x, point.y, 1))
        }
        let slope = 2 * (abs(x.z) + abs(y.z))
        let far = corners.map(\.z).min()! - slope, near = corners.map(\.z).max()! + slope
        let turn = 2 * simd_length(SIMD2(x.x, x.y) * y.z - SIMD2(y.x, y.y) * x.z)
        var least: Float = 0, most: Float = 0
        for axis in [x, y] {
            let steps = corners.map { SIMD2(axis.x, axis.y) * $0.z - SIMD2($0.x, $0.y) * axis.z }
            let middle = steps.reduce(.zero, +) / 4
            let spread = steps.map { simd_distance($0, middle) }.max()! + turn
            least = max(least, (simd_length(middle) - spread) / (near * near))
            most = max(most, (simd_length(middle) + spread) / (far * far))
        }
        guard far > 0, least > 0, most.isFinite else { return nil }
        // Far from the origin the rounding of a coordinate is no longer small next to a pixel.
        let reach = [quad.minX, quad.maxX, quad.minY, quad.maxY].map(abs).max()!
        guard least / scale > 64 * reach.ulp else { return nil }
        // `spatialPixel` in SwiftalShaders.metal has the same limit.
        return min(1e6, scale / most)...min(1e6, scale / least)
    }
}

/// The smaller copies of the picture behind one glass panel.
struct GlassCopies {
    struct Kinds: OptionSet {
        let rawValue: Int
        /// `GlassLevels`, and the two textures of a `GlassPatch`.
        static let levels = Kinds(rawValue: 1), patch = Kinds(rawValue: 2), quarter = Kinds(rawValue: 4)
    }
    let kinds: Kinds
    let texture: MTLTexture
    /// `copies` of `glassFragment`, or of `glassPatch` for a patch.
    let table: [SIMD4<Float>]
    let drawCount: Int
}

extension FrameBuffers {
    /// Draws the copies that `blur` reads. Nil when it reads only the picture itself.
    /// A pass costs the CPU more than its pixels, so there are as few passes as possible. All are render passes: after a blit or
    /// a compute pass the driver keeps about 70 MB more while frames are drawn.
    /// `squash` is the scale of the picture around its center. While the screen turns on or off (`isMoving`) the shader changes it.
    func drawCopies(of picture: MTLTexture, for blur: GlassBlur, in space: SpaceTransform?, viewport: Size2D, viewScale: Float,
                    squash: SIMD2<Float>, isMoving: Bool, command: MTLCommandBuffer, shaders: SwiftalShaders.Extras.Glass) throws -> GlassCopies? {
        let last = GlassLevels.last(for: picture), whole = SIMD2(picture.width, picture.height)
        let pixels = isMoving && space?.projection != nil ? nil
            : space?.pixelsPerPoint(in: blur.frame, viewScale: viewScale, target: SIMD2<Float>(whole) * squash)
        // Without bounds draw each level.
        let needed = pixels.map { blur.levels(pixelsPerPoint: $0, last: last) } ?? 0...last
        guard needed.upperBound > 0 else { return nil }
        func encode(_ pass: MTLRenderPassDescriptor, _ pipeline: SwiftalShaders.Extras.LazyPipeline, from source: MTLTexture,
                    _ draw: (MTLRenderCommandEncoder) -> Void) throws {
            let state = try pipeline.get()
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw MetalRenderError.allocation }
            encoder.setRenderPipelineState(state)
            encoder.setFragmentTexture(source, index: 0)
            draw(encoder)
            encoder.endEncoding()
        }

        if let space, let pixels, !isMoving, squash == SIMD2(1, 1), needed.lowerBound > (needed.upperBound > 2 ? 1 : 0),
           let part = blur.part(of: whole, in: space, viewport: viewport, pixelsPerPoint: pixels, viewScale: viewScale) {
            // Glass on a patch takes two samples for one, because the hardware cannot mix two levels there. On a small panel
            // this costs the GPU less than more passes cost the CPU.
            if allowsPatches, part.width * part.height < Float(whole.x * whole.y) / 4 {
                let patch = GlassPatch(part, of: whole, levels: needed, last: last)
                let (texture, quarter) = try glassTextures(for: patch, device: picture.device)
                func draw(_ parts: [GlassPatch.Part], into texture: MTLTexture, from source: MTLTexture, _ origin: GlassPatch.Part?) throws {
                    try encode(MTLRenderPassDescriptor(drawing: texture), shaders.shrinkPatch, from: source) { encoder in
                        for part in parts {
                            encoder.setViewport(MTLViewport(originX: Double(part.place.x), originY: Double(part.place.y),
                                                            width: Double(part.size.x), height: Double(part.size.y), znear: 0, zfar: 1))
                            var controls = patch.controls(for: part, from: origin)
                            encoder.setFragmentBytes(&controls, length: MemoryLayout<ShrinkControls>.stride, index: 0)
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                        }
                    }
                }
                if let part = patch.quarter, let quarter { try draw([part], into: quarter, from: picture, nil) }
                try draw(patch.parts, into: texture, from: quarter ?? picture, patch.quarter)
                return GlassCopies(kinds: quarter == nil ? .patch : [.patch, .quarter], texture: texture, table: patch.table,
                                   drawCount: patch.parts.count + (quarter == nil ? 0 : 1))
            }
        }

        let levels = try glassLevels(for: picture, from: min(2, max(1, needed.lowerBound)))
        var level = 0, source = picture, count = 0
        while level < needed.upperBound {
            // Two steps at once take the GPU as long as one after the other. Three take longer.
            let next = level < needed.lowerBound ? min(level + 2, needed.lowerBound) : level + 1
            let (pass, view) = levels.passes[next - levels.first]
            try encode(pass, shaders.shrink, from: source) { encoder in
                var steps = UInt32(next - level)
                encoder.setFragmentBytes(&steps, length: 4, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            (level, source, count) = (next, view, count + 1)
        }
        return GlassCopies(kinds: .levels, texture: levels.texture, table: [SIMD4(Float(levels.first), 0, 0, 0)], drawCount: count)
    }
}

extension MTLRenderPassDescriptor {
    /// A pass that replaces what `texture` holds.
    convenience init(drawing texture: MTLTexture, level: Int = 0) {
        self.init()
        let output = colorAttachments[0]!
        output.texture = texture
        output.level = level
        output.loadAction = .dontCare
        output.storeAction = .store
    }
}
