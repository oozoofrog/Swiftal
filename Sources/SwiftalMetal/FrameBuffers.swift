import Metal
import simd
import SwiftalCore

final class DynamicBuffer {
    private(set) var storage: MTLBuffer?

    func reserve(_ bytes: Int, device: MTLDevice) throws -> MTLBuffer {
        if let storage, storage.length >= bytes { return storage }
        let length = min(device.maxBufferLength, max(bytes, (storage?.length ?? 2048) * 2))
        guard bytes <= length, let buffer = device.makeBuffer(length: length, options: .storageModeShared)
        else { throw MetalRenderError.allocation }
        storage = buffer
        return buffer
    }

    func release() { storage = nil }

    func upload<T>(_ values: [T], device: MTLDevice) throws -> MTLBuffer {
        let bytes = values.count * MemoryLayout<T>.stride
        let buffer = try reserve(bytes, device: device)
        values.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
        return buffer
    }
}

/// The blur of one glass shape with a profile, and the smaller copies of the scene that it reads.
struct GlassBlur: Equatable {
    /// The smallest and the largest radius in points, as in `glassFace` of SwiftalShaders.metal.
    private let radii: ClosedRange<Float>
    let frame: Rect2D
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
}

extension SpaceTransform {
    /// The smallest and the largest number of pixels that a point of a shape can have in the shader. Nil when nothing bounds them.
    /// `target` is the size of the target in pixels. While a view changes its size it differs from the view times `viewScale`.
    func pixelsPerPoint(in frame: Rect2D, viewScale: Float, target: SIMD2<Float>) -> ClosedRange<Float>? {
        guard scale > 0, scale * viewScale > 0, (scale * viewScale).isFinite else { return nil }
        guard let projection else { return scale * viewScale...scale * viewScale }
        // `v = inverse * (x, y, 1)` gives the flat point `v.xy / v.z`. Two pixels side by side differ by
        // `(inverse.x.xy * v.z - v.xy * inverse.x.z) / (v.z * next.z)`. The part above the line and `v.z` are linear,
        // so their values at the corners bound them for the whole shape, and their slopes for two pixels around it.
        // The quad of the shader is larger by `border` on each side.
        let border = 1 / (scale * viewScale * max(projection.minScale, 1e-3))
        let quad = Rect2D(x: frame.x - border, y: frame.y - border, width: frame.width + 2 * border, height: frame.height + 2 * border)
        let flat = toFlat(quad), inverse = projection.invHomography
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

/// One z band of a frame. Inside a band the renderer draws shapes, then images, then sparklines, then glyphs.
/// A new band starts only when an item must paint *under* a pipeline already used by the current band
/// (e.g. a shape with a higher zIndex than a text run), so single-band scenes keep their v0.6 draw calls.
struct DrawBand: Equatable {
    enum Backdrop: Equatable { case none, base, pyramid(GlassBlur) }
    var backdrop: Backdrop = .none
    var shapes: Range<Int>
    var images: Range<Int>
    /// Indices into `FrameBuffers.sparkSlots`.
    var sparks: Range<Int>
    /// Indices into the z-ordered text runs; map to quads through `FrameBuffers.glyphRange(_:)`.
    var runs: Range<Int>
    /// Indices into `FrameBuffers.numericSlots` (drawn with `shaders.text` & `page.texture`).
    var numeric: Range<Int> = 0..<0
    var morph: Int? = nil
}

final class FrameBuffers {
    private(set) var intermediate: MTLTexture?

    private(set) var backdrop: MTLTexture? { didSet { if backdrop == nil { backdropLevels = [] } } }
    /// The levels of `backdrop`: the pass that draws one, and the texture to read it.
    private(set) var backdropLevels = [(pass: MTLRenderPassDescriptor, view: MTLTexture)]()
    private(set) var hasGlass = false
    private(set) var needsGlassMips = false
    // Shape index -> pairs of vectors (rect, radius) for the merged distance field.
    private(set) var glassContours = [Int: [SIMD4<Float>]]()

    private struct GlassKey: Hashable {
        let id: UInt32
        let space: UInt32
        let clip: Rect2D
        let z: Int32
    }

    /// Coalesce only the material. Children keep their own layout, hit regions and paint order.
    private func mergeGlass(_ items: [RenderPrimitive]) -> [RenderPrimitive] {
        guard let first = items.firstIndex(where: { $0.glassGroup != 0 && $0.requiresBackdrop }) else { return items }
        var result = Array(items[..<first])
        var shape = result.reduce(0) { $0 + ($1.kind == .image || $1.kind == .sparklineSlot ? 0 : 1) }
        var leaders = [GlassKey: (item: Int, shape: Int)]()
        for item in items[first...] {
            if item.glassGroup != 0 && item.requiresBackdrop && item.opacity > 0 {
                let key = GlassKey(id: item.glassGroup, space: item.scrollGroup, clip: item.clipRect, z: item.zIndex)
                let f = item.frame
                let leader = leaders[key] ?? (item: result.count, shape: shape)
                glassContours[leader.shape, default: []].append(SIMD4(f.x, f.y, f.width, f.height))
                glassContours[leader.shape, default: []].append(SIMD4(item.cornerRadius, 0, 0, 0))
                if leader.item < result.count {
                    let a = result[leader.item].frame
                    let x = min(a.x, f.x), y = min(a.y, f.y)
                    result[leader.item].frame = Rect2D(x: x, y: y, width: max(a.maxX, f.maxX) - x,
                                                      height: max(a.maxY, f.maxY) - y)
                    continue
                }
                leaders[key] = leader
            }
            result.append(item)
            if item.kind != .image && item.kind != .sparklineSlot { shape += 1 }
        }
        return result
    }

    func backdropTexture(for target: MTLTexture) throws -> MTLTexture {
        // Only measured profiles use a pyramid. Share the same allocation with explicit glass
        // bands, which copy and sample level zero only. Six reductions cover 3x displays.
        let levels = needsGlassMips ? min(7, Int.bitWidth - max(target.width, target.height).leadingZeroBitCount) : 1
        if let backdrop, backdrop.width == target.width, backdrop.height == target.height,
           backdrop.mipmapLevelCount == levels { return backdrop }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: target.width,
                                                            height: target.height, mipmapped: false)
        desc.storageMode = .private
        desc.mipmapLevelCount = levels
        desc.usage = [.shaderRead, .renderTarget]
        guard let texture = target.device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        backdropLevels = try (0..<levels).map { level in
            let pass = MTLRenderPassDescriptor()
            let output = pass.colorAttachments[0]!
            output.texture = texture
            output.level = level
            output.loadAction = .dontCare
            output.storeAction = .store
            guard let view = texture.makeTextureView(pixelFormat: desc.pixelFormat, textureType: .type2D,
                                                     levels: level..<level + 1, slices: 0..<1)
            else { throw MetalRenderError.allocation }
            return (pass, view)
        }
        backdrop = texture
        return texture
    }

    func sceneTexture(for target: MTLTexture) throws -> MTLTexture {
        if let intermediate, intermediate.width == target.width, intermediate.height == target.height {
            return intermediate
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: target.width,
                                                            height: target.height, mipmapped: false)
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        guard let texture = target.device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        intermediate = texture
        return texture
    }

    /// Depth attachment of 3D scenes (nil for 2D scenes and after a release).
    private(set) var depth: MTLTexture?
    private(set) var depthIsMemoryless = false

    /// `depth32Float` matching `target`. Memoryless textures never touch system memory (Apple GPUs only);
    /// private ones are counted in `MetalResourceSnapshot.depthTextureBytes`.
    func depthTexture(for target: MTLTexture, memoryless: Bool) throws -> MTLTexture {
        if let depth, depth.width == target.width, depth.height == target.height, depthIsMemoryless == memoryless {
            return depth
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: target.width,
                                                            height: target.height, mipmapped: false)
        desc.storageMode = memoryless ? .memoryless : .private
        desc.usage = .renderTarget
        guard let texture = target.device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        depth = texture
        depthIsMemoryless = memoryless
        return texture
    }

    func dropDepth() {
        depth = nil
        depthIsMemoryless = false
    }

    /// One `Mesh3DInstance` inside the shared mesh buffers (byte offsets).
    struct MeshDraw: Equatable {
        var instance: Int
        var vertexOffset: Int
        var approachOffset: Int = 0
        var approachCount: Int = 0
        var indexOffset: Int
        var indexCount: Int
        var lineOffset: Int
        var segmentCount: Int
    }

    private(set) var meshVertices = DynamicBuffer()
    private(set) var meshIndices = DynamicBuffer()
    private(set) var meshLines = DynamicBuffer()
    private(set) var meshDraws = [MeshDraw]()
    /// Per-frame spatial layer table when it exceeds 51 inline layers.
    let layers = DynamicBuffer()

    /// Releases the depth attachment and every 3D buffer. The next frame re-prepares this slot.
    func dropSpatial() {
        dropDepth()
        meshVertices = DynamicBuffer()
        meshIndices = DynamicBuffer()
        meshLines = DynamicBuffer()
        layers.release()
        if !meshDraws.isEmpty { serial = nil }
        meshDraws = []
    }

    private(set) var burstPoints: MTLBuffer?
    private(set) var morphs: [(marker: RenderPrimitive, buffer: MTLBuffer?)] = []
    private(set) var shapes = DynamicBuffer()
    private(set) var images = DynamicBuffer()
    private(set) var glyphs = DynamicBuffer()
    /// Per-frame space table when it exceeds `setVertexBytes`' 4 KB limit.
    let spaces = DynamicBuffer()
    weak var page: GlyphPage?
    private var lastRuns = [TextRun]()
    private var lastNumericKeys = [NumericFontKey]()

    func dropIntermediate() { intermediate = nil; backdrop = nil }
    func dropBackdrop() { backdrop = nil }

    func addResources(to total: inout MetalResourceSnapshot, counted: inout Set<ObjectIdentifier>) {
        if counted.insert(ObjectIdentifier(shapes)).inserted {
            total.geometryBufferBytes += shapes.storage?.length ?? 0
        }
        if counted.insert(ObjectIdentifier(images)).inserted {
            total.geometryBufferBytes += images.storage?.length ?? 0
        }
        if counted.insert(ObjectIdentifier(glyphs)).inserted {
            total.glyphBufferBytes += glyphs.storage?.length ?? 0
        }
        total.glyphBufferBytes += numeric.bufferBytes
        for entry in morphs {
            if let buffer = entry.buffer, counted.insert(ObjectIdentifier(buffer)).inserted {
                total.geometryBufferBytes += buffer.length
            }
        }
        if let burstPoints, counted.insert(ObjectIdentifier(burstPoints)).inserted {
            total.geometryBufferBytes += burstPoints.length
        }
        total.geometryBufferBytes += spaces.storage?.length ?? 0
        total.streamBufferBytes += spark.bufferBytes
        total.intermediateTextureBytes += backdrop?.allocatedSize ?? 0
        total.intermediateTextureBytes += intermediate?.allocatedSize ?? 0
        if !depthIsMemoryless { total.depthTextureBytes += depth?.allocatedSize ?? 0 }
        for buffer in [meshVertices, meshIndices, meshLines] where counted.insert(ObjectIdentifier(buffer)).inserted {
            total.meshBufferBytes += buffer.storage?.length ?? 0
        }
        total.meshBufferBytes += layers.storage?.length ?? 0
    }

    let spark = SparklinePipeline()
    let numeric = NumericGlyphPipeline()

    // Only live submissions carry a serial. An offscreen render always prepares
    // its own data, even when the caller uses the same RenderScene.revision.
    var serial: UInt64?
    var shapeCount = 0
    var imageCount = 0
    var glyphCount = 0
    var sparkSlots = [RenderPrimitive]()
    var numericSlots = [NumericTextSlot]()
    var numericTables = [PrewarmedFontTable]()
    private(set) var bands = [DrawBand]()
    /// `linesBefore[b]` = 3D line draws (in `lineOrder`) painted before `bands[b]`. Lines paint at their
    /// declaration position (zIndex, paint segment), so a link declared between two surfaces sits between them.
    private(set) var linesBefore = [Int]()
    /// Mesh instance indices whose line segments paint in Pass 2, in paint order.
    private(set) var lineOrder = [Int]()
    /// Texture of each image instance.
    private(set) var imageTextures = [TextureReference]()
    /// `runGlyphEnds[i]` = quads emitted for ordered runs `0...i`.
    private(set) var runGlyphEnds = [Int]()

    func glyphRange(_ runs: Range<Int>) -> Range<Int> {
        guard !runs.isEmpty, runs.upperBound <= runGlyphEnds.count else { return 0..<0 }
        let start = runs.lowerBound == 0 ? 0 : runGlyphEnds[runs.lowerBound - 1]
        return start..<runGlyphEnds[runs.upperBound - 1]
    }

    @discardableResult
    func prepare(_ scene: RenderScene, serial: UInt64?, device: MTLDevice, atlas: GlyphAtlas, sharing peer: FrameBuffers? = nil) throws -> (rebuilt: Bool, page: GlyphPage?) {
        var current = page
        if let serial, serial == self.serial, (glyphCount == 0 && numericSlots.isEmpty) || current != nil {
            return (false, current)
        }
        // Flight slots can read the same scroll geometry concurrently. Each
        // slot keeps its references through completion and detaches on write.
        if let serial, let peer, peer !== self, peer.serial == serial {
            let sharedPage = peer.page
            if (peer.glyphCount == 0 && peer.numericSlots.isEmpty) || sharedPage != nil {
                burstPoints = peer.burstPoints
                morphs = peer.morphs
                shapes = peer.shapes
                images = peer.images
                glyphs = peer.glyphs
                shapeCount = peer.shapeCount
                imageCount = peer.imageCount
                glyphCount = peer.glyphCount
                bands = peer.bands
                hasGlass = peer.hasGlass
                needsGlassMips = peer.needsGlassMips
                glassContours = peer.glassContours
                linesBefore = peer.linesBefore
                lineOrder = peer.lineOrder
                meshVertices = peer.meshVertices
                meshIndices = peer.meshIndices
                meshLines = peer.meshLines
                meshDraws = peer.meshDraws
                imageTextures = peer.imageTextures
                runGlyphEnds = peer.runGlyphEnds
                lastRuns = peer.lastRuns
                lastNumericKeys = peer.lastNumericKeys
                numericTables = peer.numericTables
                // The digits of this slot can lie elsewhere on another page.
                if page !== sharedPage { numeric.invalidate() }
                page = sharedPage
                if sparkSlots != peer.sparkSlots {
                    sparkSlots = peer.sparkSlots
                    spark.invalidate()
                }
                if numericSlots != peer.numericSlots {
                    numericSlots = peer.numericSlots
                    numeric.invalidate()
                }
                self.serial = serial
                return (false, sharedPage)
            }
        }
        burstPoints = nil
        if let flow = scene.particleAttraction, flow.playback == .burst,
           let source = flow.burstSource, source.emitterCount > 0, source.scale.isFinite, source.scale > 0 {
            burstPoints = try DynamicBuffer().upload(source.points, device: device)
        }
        let signpost = SwiftalSignpost.begin("Prepare")
        defer { SwiftalSignpost.end("Prepare", signpost) }
        self.serial = nil
        hasGlass = false
        needsGlassMips = false
        shapeCount = 0
        imageCount = 0
        imageTextures.removeAll(keepingCapacity: true)
        bands.removeAll(keepingCapacity: true)
        linesBefore.removeAll(keepingCapacity: true)
        // Screen glyphs, like 3D lines, break the paint band at their declaration.
        lineOrder = scene.meshes3D.indices.filter {
            let mesh = scene.meshes3D[$0].mesh
            return !mesh.lines.isEmpty || mesh.reliefInk?.glyphOverlay == true
        }
            .sorted { (scene.meshes3D[$0].zIndex, scene.meshes3D[$0].paintSegment, $0)
                < (scene.meshes3D[$1].zIndex, scene.meshes3D[$1].paintSegment, $1) }
        let lineKeys = lineOrder.map { (scene.meshes3D[$0].zIndex, scene.meshes3D[$0].paintSegment) }
        var nextSlots = [RenderPrimitive]()
        glassContours.removeAll(keepingCapacity: true)
        let items = mergeGlass(ordered(scene.primitives, by: \.zIndex))
        let runs = scene.textRuns.isEmpty ? [] : ordered(scene.textRuns, by: \.zIndex)
        let numerics = scene.numericTextSlots.isEmpty ? [] : ordered(scene.numericTextSlots, by: \.zIndex)
        var shapeDestination: UnsafeMutablePointer<Instance>?
        if !items.isEmpty {
            if !isKnownUniquelyReferenced(&shapes) { shapes = DynamicBuffer() }
            let buffer = try shapes.reserve(items.count * MemoryLayout<Instance>.stride, device: device)
            shapeDestination = buffer.contents().bindMemory(to: Instance.self, capacity: items.count)
        }
        var imageInstances = [Instance]()
        // Same single pass as v0.6. Banding never reorders items of one pipeline, so each pipeline's
        // instances can be written in z order here and partitioned into bands afterwards.
        morphs.removeAll(keepingCapacity: true)
        for item in items {
            if item.isMorph {
                let index = Int(item.streamID)
                var buffer: MTLBuffer?
                if scene.particleMorphs.indices.contains(index) {
                    buffer = try DynamicBuffer().upload(scene.particleMorphs[index].pairs, device: device)
                }
                morphs.append((item, buffer))
                continue
            }
            switch item.kind {
            case .sparklineSlot:
                nextSlots.append(item)
            case .image:
                imageInstances.append(Instance(item))
                imageTextures.append(TextureReference(id: item.streamID, check: item.textureCheck))
            default:
                if item.requiresBackdrop { hasGlass = true }
                shapeDestination![shapeCount] = Instance(item)
                shapeCount += 1
            }
        }
        if morphs.isEmpty && !hasGlass && runs.isEmpty && numerics.isEmpty && imageInstances.isEmpty && nextSlots.isEmpty && lineKeys.isEmpty {
            if shapeCount > 0 {
                bands.append(DrawBand(shapes: 0..<shapeCount, images: 0..<0, sparks: 0..<0, runs: 0..<0))
                linesBefore.append(0)
            }
        } else {
            computeBands(items, runs, numerics, lines: lineKeys)
        }
        imageCount = imageInstances.count
        if !imageInstances.isEmpty {
            if !isKnownUniquelyReferenced(&images) { images = DynamicBuffer() }
            _ = try images.upload(imageInstances, device: device)
        }
        if nextSlots != sparkSlots {
            sparkSlots = nextSlots
            spark.invalidate()
        }
        let numericChanged = numerics != numericSlots
        if numericChanged {
            numericSlots = numerics
            numeric.invalidate()
        }
        try prepareMeshes(scene.meshes3D, device: device)
        let numericKeys = numerics.map { NumericFontKey(font: $0.font, charset: $0.charset) }
        if scene.textRuns.isEmpty && numerics.isEmpty {
            glyphCount = 0
            lastRuns = []
            lastNumericKeys = []
            numericTables = []
            runGlyphEnds = []
            current = nil
            atlas.release()
        } else if let existing = current, existing.scale == scene.scale,
                  lastRuns == scene.textRuns, lastNumericKeys == numericKeys {
            atlas.batchReuseCount &+= 1
        } else {
            // After an error this slot has no valid glyphs.
            page = nil
            let batch = try atlas.prepare(runs, numericSlots: numerics, scale: scene.scale, device: device)
            guard let next = atlas.page else { throw MetalRenderError.allocation }
            if !batch.quads.isEmpty {
                if !isKnownUniquelyReferenced(&glyphs) { glyphs = DynamicBuffer() }
                _ = try glyphs.upload(batch.quads, device: device)
            }
            glyphCount = batch.quads.count
            runGlyphEnds = batch.runEnds
            lastRuns = scene.textRuns
            lastNumericKeys = numericKeys
            numericTables = batch.numericTables
            if current !== next { numeric.invalidate() }
            current = next
        }
        page = current
        self.serial = serial
        return (true, current)
    }

    /// Packs every mesh instance's triangles and line segments into three shared buffers. 2D scenes hold none.
    private func prepareMeshes(_ instances: [Mesh3DInstance], device: MTLDevice) throws {
        meshDraws.removeAll(keepingCapacity: true)
        guard instances.contains(where: { !$0.mesh.isEmpty }) else {
            meshVertices = DynamicBuffer()
            meshIndices = DynamicBuffer()
            meshLines = DynamicBuffer()
            return
        }
        var vertexBytes = 0, indexBytes = 0, lineBytes = 0
        for instance in instances {
            vertexBytes += instance.mesh.vertices.count * MemoryLayout<Vertex3D>.stride
            vertexBytes += min(instance.mesh.vertices.count, instance.mesh.approachOffsets.count)
                * MemoryLayout<ApproachOffsets>.stride
            indexBytes += instance.mesh.indices.count * MemoryLayout<UInt32>.stride
            lineBytes += instance.mesh.lines.count * MemoryLayout<Line3DVertex>.stride
        }
        if !isKnownUniquelyReferenced(&meshVertices) { meshVertices = DynamicBuffer() }
        if !isKnownUniquelyReferenced(&meshIndices) { meshIndices = DynamicBuffer() }
        if !isKnownUniquelyReferenced(&meshLines) { meshLines = DynamicBuffer() }
        let vertices = vertexBytes > 0 ? try meshVertices.reserve(vertexBytes, device: device) : nil
        let indices = indexBytes > 0 ? try meshIndices.reserve(indexBytes, device: device) : nil
        let lines = lineBytes > 0 ? try meshLines.reserve(lineBytes, device: device) : nil
        var v = 0, i = 0, l = 0
        for (index, instance) in instances.enumerated() where !instance.mesh.isEmpty {
            let mesh = instance.mesh
            var draw = MeshDraw(instance: index, vertexOffset: v, indexOffset: i, indexCount: mesh.indices.count,
                                lineOffset: l, segmentCount: mesh.lines.count / 2)
            mesh.vertices.withUnsafeBytes { bytes in
                if let vertices, let base = bytes.baseAddress {
                    (vertices.contents() + v).copyMemory(from: base, byteCount: bytes.count)
                }
                v += bytes.count
            }
            // Append the optional pose stream to the same allocation. Draw offsets
            // (including the next mesh) stay 16-byte aligned and share its lifetime.
            let approach = mesh.approachOffsets.prefix(mesh.vertices.count)
            if !approach.isEmpty, let vertices {
                draw.approachOffset = v
                draw.approachCount = approach.count
                approach.withUnsafeBytes { bytes in
                    (vertices.contents() + v).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
                    v += bytes.count
                }
            }
            mesh.indices.withUnsafeBytes { bytes in
                if let indices, let base = bytes.baseAddress {
                    (indices.contents() + i).copyMemory(from: base, byteCount: bytes.count)
                }
                i += bytes.count
            }
            mesh.lines.withUnsafeBytes { bytes in
                if let lines, let base = bytes.baseAddress {
                    (lines.contents() + l).copyMemory(from: base, byteCount: bytes.count)
                }
                l += bytes.count
            }
            meshDraws.append(draw)
        }
    }

    /// Merge-walks primitives, text and numeric slots in z order (primitives first, then text runs, then numeric slots
    /// on ties). Pipeline stages: 0 shapes, 1 images, 2 sparklines, 3 glyphs, 4 numeric glyphs. A band closes whenever
    /// an item must paint under a stage the current band already used.
    /// 3D line draws (keys sorted) also close the band: everything before a line's key paints under it.
    private func computeBands(_ items: [RenderPrimitive], _ runs: [TextRun], _ numerics: [NumericTextSlot],
                              lines: [(Int32, UInt32)] = []) {
        var counts = (shapes: 0, images: 0, sparks: 0, runs: 0, numeric: 0)
        var start = counts
        var backdrop = DrawBand.Backdrop.none
        var stage = -1
        var morphIndex = 0
        var lineCursor = 0
        var bandLines = 0
        func close() {
            let band = DrawBand(backdrop: backdrop, shapes: start.shapes..<counts.shapes,
                                images: start.images..<counts.images, sparks: start.sparks..<counts.sparks,
                                runs: start.runs..<counts.runs, numeric: start.numeric..<counts.numeric)
            if !band.shapes.isEmpty || !band.images.isEmpty || !band.sparks.isEmpty
                || !band.runs.isEmpty || !band.numeric.isEmpty {
                bands.append(band)
                linesBefore.append(bandLines)
            }
            backdrop = .none
            start = counts
            bandLines = lineCursor
        }
        func passLines(before key: (Int32, UInt32)) {
            guard lineCursor < lines.count, lines[lineCursor] < key else { return }
            close()
            while lineCursor < lines.count && lines[lineCursor] < key { lineCursor += 1 }
            bandLines = lineCursor
            stage = -1
        }
        var i = 0
        while i < items.count || counts.runs < runs.count || counts.numeric < numerics.count {
            let j = counts.runs
            let n = counts.numeric
            let itemKey: (Int32, UInt32)? = i < items.count ? (items[i].zIndex, items[i].paintSegment) : nil
            let runKey: (Int32, UInt32)? = j < runs.count ? (runs[j].zIndex, runs[j].paintSegment) : nil
            let numKey: (Int32, UInt32)? = n < numerics.count ? (numerics[n].zIndex, numerics[n].paintSegment) : nil

            let pickItem: Bool = if let itemKey {
                (runKey == nil || itemKey <= runKey!) && (numKey == nil || itemKey <= numKey!)
            } else { false }

            if pickItem, let key = itemKey {
                passLines(before: key)
                if items[i].isMorph {
                    close()
                    bands.append(DrawBand(shapes: 0..<0, images: 0..<0, sparks: 0..<0, runs: 0..<0, morph: morphIndex))
                    linesBefore.append(bandLines)
                    morphIndex += 1
                    stage = -1
                    i += 1
                    continue
                }
                let next: Int = switch items[i].kind {
                case .image: 1
                case .sparklineSlot: 2
                default: 0
                }
                let capture = items[i].requiresBackdrop
                if next < stage || backdrop != .none || capture { close() }
                if capture {
                    if let blur = GlassBlur(items[i]) {
                        backdrop = .pyramid(blur)
                        needsGlassMips = true
                    } else {
                        backdrop = .base
                    }
                }
                stage = next
                switch next {
                case 1: counts.images += 1
                case 2: counts.sparks += 1
                default: counts.shapes += 1
                }
                i += 1
            } else if let key = runKey, numKey == nil || key <= numKey! {
                passLines(before: key)
                if 3 < stage { close() }
                stage = 3
                counts.runs += 1
            } else if let key = numKey {
                passLines(before: key)
                stage = 4
                counts.numeric += 1
            }
        }
        close()
    }

    // Stable sort preserves paint order for equal z indices.
    private func ordered<T>(_ items: [T], by z: (T) -> Int32) -> [T] {
        for i in items.indices.dropFirst() where z(items[i]) < z(items[i-1]) {
            return items.sorted { z($0) < z($1) }
        }
        return items
    }
}

final class SparklinePipeline {
    private let samples = DynamicBuffer()
    private let instances = DynamicBuffer()
    private struct PreparedStream {
        let streamID: UInt32
        let source: GPURingStream?
        let sampleOffset: Int
        let capacity: Int
        var uploadedGeneration: UInt64?
        var sampleCount = 0
    }

    private var prepared = [PreparedStream]()
    private var indices = [UInt32: Int]()
    private var slots = [Instance]()
    /// `slotEnds[k]` = drawable slots for primitives `0...k` (empty sparklines draw nothing).
    private var slotEnds = [Int]()
    private var needsLayout = true
    private var needsInstances = true
    private(set) var uploadBytes = 0
    var bufferBytes: Int { (samples.storage?.length ?? 0) + (instances.storage?.length ?? 0) }

    func invalidate() {
        prepared.removeAll(keepingCapacity: true)
        needsLayout = true
    }

    /// Uploads changed ring-buffer samples and, when needed, the slot instances. Call once per frame.
    func update(_ primitives: [RenderPrimitive], streams: [UInt32: GPURingStream], device: MTLDevice) throws {
        uploadBytes = 0
        if needsLayout || prepared.contains(where: { streams[$0.streamID] !== $0.source }) {
            needsLayout = true
            prepared.removeAll(keepingCapacity: true)
            indices.removeAll(keepingCapacity: true)
            var capacity = 0
            for p in primitives where indices[p.streamID] == nil {
                let source = streams[p.streamID]
                indices[p.streamID] = prepared.count
                prepared.append(PreparedStream(streamID: p.streamID, source: source,
                                               sampleOffset: capacity, capacity: source?.capacity ?? 0))
                capacity += source?.capacity ?? 0
            }
            if capacity > 0 { _ = try samples.reserve(capacity * MemoryLayout<Float>.stride, device: device) }
            needsLayout = false
            needsInstances = true
        }
        guard let buffer = samples.storage else {
            slots.removeAll(keepingCapacity: true)
            slotEnds = Array(repeating: 0, count: primitives.count)
            return
        }
        let base = buffer.contents().assumingMemoryBound(to: Float.self)
        for i in prepared.indices {
            let entry = prepared[i]
            let destination = UnsafeMutableBufferPointer(start: base + entry.sampleOffset, count: entry.capacity)
            guard let update = entry.source?.copyNormalized(into: destination, unlessGeneration: entry.uploadedGeneration)
            else { continue }
            prepared[i].uploadedGeneration = update.generation
            prepared[i].sampleCount = update.count
            uploadBytes += update.count * MemoryLayout<Float>.stride
            if entry.sampleCount != update.count { needsInstances = true }
        }
        if needsInstances {
            slots.removeAll(keepingCapacity: true)
            slotEnds.removeAll(keepingCapacity: true)
            for p in primitives {
                defer { slotEnds.append(slots.count) }
                guard p.frame.width > 0 && p.frame.height > 0 else { continue }
                let entry = prepared[indices[p.streamID]!]
                guard entry.sampleCount >= 2 else { continue }
                var slot = Instance(p)
                if p.param2 > Float(entry.sampleCount) {
                    let width = p.frame.width * Float(entry.sampleCount - 1) / (p.param2 - 1)
                    slot.frame.x += p.frame.width - width
                    slot.frame.z = width
                }
                slot.info.y = UInt32(entry.sampleOffset)
                slot.info.z = UInt32(entry.sampleCount)
                slots.append(slot)
            }
            if !slots.isEmpty {
                _ = try instances.upload(slots, device: device)
                uploadBytes += slots.count * MemoryLayout<Instance>.stride
            }
            needsInstances = false
        }
    }

    /// Draws the slots of primitives `range` (indices into the primitives passed to `update`).
    func draw(_ range: Range<Int>, encoder: MTLRenderCommandEncoder, state: MTLRenderPipelineState) -> Int {
        guard !range.isEmpty, range.upperBound <= slotEnds.count,
              let storage = instances.storage, let values = samples.storage else { return 0 }
        let start = range.lowerBound == 0 ? 0 : slotEnds[range.lowerBound - 1]
        let end = slotEnds[range.upperBound - 1]
        guard end > start else { return 0 }
        encoder.setFragmentBuffer(values, offset: 0, index: 1)
        encoder.drawBatch(state, storage, from: start, count: end - start)
        return 1
    }
}

final class NumericGlyphPipeline {
    private let quads = DynamicBuffer()
    private struct PreparedSlot {
        let streamID: UInt32
        let source: GPUNumericStream?
        let quadOffset: Int
        let maxSlots: Int
        var uploadedGeneration: UInt64?
        var activeCount: Int = 0
    }

    private var prepared = [PreparedSlot]()
    private var unitScratch = [UInt16]()
    private var needsLayout = true
    private(set) var uploadBytes = 0
    private(set) var activeQuadCount = 0
    var bufferBytes: Int { quads.storage?.length ?? 0 }

    func invalidate() {
        prepared.removeAll(keepingCapacity: true)
        needsLayout = true
    }

    /// Rewrites changed numeric slots directly into the shared `GlyphQuad` buffer (0 CoreText, 0 layout).
    func update(
        _ slots: [NumericTextSlot],
        tables: [PrewarmedFontTable],
        streams: [UInt32: GPUNumericStream],
        device: MTLDevice
    ) throws {
        uploadBytes = 0
        guard !slots.isEmpty, slots.count == tables.count else {
            prepared.removeAll(keepingCapacity: true)
            activeQuadCount = 0
            return
        }
        if needsLayout || prepared.count != slots.count
            || prepared.indices.contains(where: { streams[prepared[$0].streamID] !== prepared[$0].source }) {
            prepared.removeAll(keepingCapacity: true)
            var totalQuads = 0
            var maxSlotWidth = 0
            for slot in slots {
                let cap = max(1, slot.maxSlots)
                prepared.append(PreparedSlot(
                    streamID: slot.streamID,
                    source: streams[slot.streamID],
                    quadOffset: totalQuads,
                    maxSlots: cap
                ))
                totalQuads += cap
                maxSlotWidth = max(maxSlotWidth, cap)
            }
            if totalQuads > 0 {
                let buffer = try quads.reserve(totalQuads * MemoryLayout<GlyphQuad>.stride, device: device)
                let base = buffer.contents().bindMemory(to: GlyphQuad.self, capacity: totalQuads)
                for idx in 0..<totalQuads { base[idx] = .empty }
            }
            if unitScratch.count < maxSlotWidth {
                unitScratch = [UInt16](repeating: 0, count: maxSlotWidth)
            }
            needsLayout = false
        }
        guard let buffer = quads.storage else {
            activeQuadCount = 0
            return
        }
        let totalQuads = prepared.last.map { $0.quadOffset + $0.maxSlots } ?? 0
        let base = buffer.contents().bindMemory(to: GlyphQuad.self, capacity: totalQuads)
        var totalActive = 0
        for i in prepared.indices {
            let entry = prepared[i]
            guard let source = entry.source else {
                if entry.activeCount > 0 {
                    for k in 0..<entry.maxSlots { base[entry.quadOffset + k] = .empty }
                    prepared[i].activeCount = 0
                    prepared[i].uploadedGeneration = nil
                }
                continue
            }
            let updated: (count: Int, colorOverride: ColorRGBA?, generation: UInt64)? =
                unitScratch.withUnsafeMutableBufferPointer { scratch in
                    let slice = UnsafeMutableBufferPointer(start: scratch.baseAddress, count: entry.maxSlots)
                    return source.copyUnits(into: slice, unlessGeneration: entry.uploadedGeneration)
                }
            guard let update = updated else {
                totalActive += entry.activeCount
                continue
            }
            let slot = slots[i]
            let table = tables[i]
            let emitted = writeQuads(
                slot: slot,
                table: table,
                count: update.count,
                colorOverride: update.colorOverride,
                into: base + entry.quadOffset,
                capacity: entry.maxSlots
            )
            prepared[i].uploadedGeneration = update.generation
            prepared[i].activeCount = emitted
            uploadBytes += entry.maxSlots * MemoryLayout<GlyphQuad>.stride
            totalActive += emitted
        }
        activeQuadCount = totalActive
    }

    private func writeQuads(
        slot: NumericTextSlot,
        table: PrewarmedFontTable,
        count: Int,
        colorOverride: ColorRGBA?,
        into dst: UnsafeMutablePointer<GlyphQuad>,
        capacity: Int
    ) -> Int {
        let cellAdvance = slot.slotAdvance > 0 ? slot.slotAdvance : table.cellAdvance
        let scale = table.scale
        let scaleDouble = Double(scale)
        var totalWidth: Float = 0
        for j in 0..<count {
            let cu = unitScratch[j]
            if let g = table.glyphs[cu] {
                totalWidth += max(cellAdvance, g.advance)
            } else {
                totalWidth += cellAdvance
            }
        }
        let slack = slot.frame.width - totalWidth
        let startX: Float = switch slot.alignment {
        case .leading: slot.frame.x
        case .center: slot.frame.x + slack * 0.5
        case .trailing: slot.frame.x + slack
        }
        let baseline = Double(slot.frame.midY + table.baselineFromMidY)
        let resolvedColor = (colorOverride ?? slot.color).opacity(slot.opacity).simd
        let clip = slot.clipRect.vector
        let scrollGroup = min(slot.scrollGroup, 0xFFFF)
        var cursorX = startX
        var emitted = 0
        for j in 0..<count {
            let cu = unitScratch[j]
            guard let g = table.glyphs[cu] else {
                cursorX += cellAdvance
                continue
            }
            let step = max(cellAdvance, g.advance)
            let glyphX = cursorX + (step - g.advance) * 0.5
            cursorX += step
            guard g.offset.z > 0, emitted < capacity else { continue }
            let px = Float((Double(glyphX) * scaleDouble).rounded())
            let py = Float((baseline * scaleDouble).rounded())
            let frame = (g.offset + SIMD4(px, py, 0, 0)) / scale
            let crop = Rect2D(x: frame.x, y: frame.y, width: frame.z, height: frame.w)
                .intersected(with: slot.frame).vector
            guard crop.z > 0, crop.w > 0 else { continue }
            let ratio = SIMD4(g.uv.z, g.uv.w, g.uv.z, g.uv.w) / SIMD4(frame.z, frame.w, frame.z, frame.w)
            let uv = g.uv + (crop - frame) * ratio
            let color = g.intrinsicColor ? SIMD4(1, 1, 1, resolvedColor.w) : resolvedColor
            dst[emitted] = GlyphQuad(
                frame: crop,
                clip: clip,
                color: color,
                uv: uv,
                scrollGroup: scrollGroup,
                intrinsicColor: g.intrinsicColor ? 1 : 0
            )
            emitted += 1
        }
        for k in emitted..<capacity {
            dst[k] = .empty
        }
        return emitted
    }

    /// Draws the numeric slots in `range` with one instanced `shaders.text` draw call.
    func draw(_ range: Range<Int>, encoder: MTLRenderCommandEncoder,
              state: MTLRenderPipelineState, texture: MTLTexture?) -> Int {
        guard !range.isEmpty, range.upperBound <= prepared.count,
              let storage = quads.storage, let texture else { return 0 }
        let start = prepared[range.lowerBound].quadOffset
        let last = prepared[range.upperBound - 1]
        let end = last.quadOffset + last.maxSlots
        guard end > start else { return 0 }
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawBatch(state, storage, from: start, count: end - start,
                          stride: MemoryLayout<GlyphQuad>.stride)
        return 1
    }
}

extension MTLRenderCommandEncoder {
    func drawBatch(_ state: MTLRenderPipelineState, _ buffer: MTLBuffer, from first: Int = 0, count: Int,
                   stride: Int = MemoryLayout<Instance>.stride) {
        let offset = first * stride
        setRenderPipelineState(state)
        setVertexBuffer(buffer, offset: offset, index: 0)
        setFragmentBuffer(buffer, offset: offset, index: 0)
        drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
    }
}
