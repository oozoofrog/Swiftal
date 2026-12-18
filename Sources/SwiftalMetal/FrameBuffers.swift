import Metal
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

/// One z band of a frame. Inside a band the renderer draws shapes, then images, then sparklines, then glyphs.
/// A new band starts only when an item must paint *under* a pipeline already used by the current band
/// (e.g. a shape with a higher zIndex than a text run), so single-band scenes keep their v0.6 draw calls.
struct DrawBand: Equatable {
    enum Backdrop { case none, base, pyramid }
    var backdrop: Backdrop = .none
    var shapes: Range<Int>
    var images: Range<Int>
    /// Indices into `FrameBuffers.sparkSlots`.
    var sparks: Range<Int>
    /// Indices into the z-ordered text runs; map to quads through `FrameBuffers.glyphRange(_:)`.
    var runs: Range<Int>
    var morph: Int? = nil
}

final class FrameBuffers {
    private(set) var intermediate: MTLTexture?

    private(set) var backdrop: MTLTexture?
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
    var batchReuseCount: UInt64 = 0
    var shapedHitCount: UInt64 = 0
    var shapeMissCount: UInt64 = 0
    var glyphRasterMissCount: UInt64 = 0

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

    // Only live submissions carry a serial. An offscreen render always prepares
    // its own data, even when the caller uses the same RenderScene.revision.
    var serial: UInt64?
    var shapeCount = 0
    var imageCount = 0
    var glyphCount = 0
    var sparkSlots = [RenderPrimitive]()
    private(set) var bands = [DrawBand]()
    /// `linesBefore[b]` = 3D line draws (in `lineOrder`) painted before `bands[b]`. Lines paint at their
    /// declaration position (zIndex, paint segment), so a link declared between two surfaces sits between them.
    private(set) var linesBefore = [Int]()
    /// Mesh instance indices whose line segments paint in Pass 2, in paint order.
    private(set) var lineOrder = [Int]()
    /// Texture id (`TextureKey.id`) of each image instance.
    private(set) var imageTextures = [UInt32]()
    /// `runGlyphEnds[i]` = quads emitted for ordered runs `0...i`.
    private(set) var runGlyphEnds = [Int]()

    func glyphRange(_ runs: Range<Int>) -> Range<Int> {
        guard !runs.isEmpty, runs.upperBound <= runGlyphEnds.count else { return 0..<0 }
        let start = runs.lowerBound == 0 ? 0 : runGlyphEnds[runs.lowerBound - 1]
        return start..<runGlyphEnds[runs.upperBound - 1]
    }

    @discardableResult
    func prepare(_ scene: RenderScene, serial: UInt64?, context: SwiftalMetalContext,
                 owner: ObjectIdentifier, sharing peer: FrameBuffers? = nil) throws -> (rebuilt: Bool, page: GlyphPage?) {
        let device = context.device
        var current = page
        if let serial, serial == self.serial, glyphCount == 0 || current != nil {
            return (false, current)
        }
        // Flight slots can read the same scroll geometry concurrently. Each
        // slot keeps its references through completion and detaches on write.
        if let serial, let peer, peer !== self, peer.serial == serial {
            let sharedPage = peer.page
            if peer.glyphCount == 0 || sharedPage != nil {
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
                page = sharedPage
                if sparkSlots != peer.sparkSlots {
                    sparkSlots = peer.sparkSlots
                    spark.invalidate()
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
                imageTextures.append(item.streamID)
            default:
                if item.requiresBackdrop { hasGlass = true }
                shapeDestination![shapeCount] = Instance(item)
                shapeCount += 1
            }
        }
        if morphs.isEmpty && !hasGlass && runs.isEmpty && imageInstances.isEmpty && nextSlots.isEmpty && lineKeys.isEmpty {
            if shapeCount > 0 {
                bands.append(DrawBand(shapes: 0..<shapeCount, images: 0..<0, sparks: 0..<0, runs: 0..<0))
                linesBefore.append(0)
            }
        } else {
            computeBands(items, runs, lines: lineKeys)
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
        try prepareMeshes(scene.meshes3D, device: device)
        if scene.textRuns.isEmpty {
            glyphCount = 0
            lastRuns = []
            runGlyphEnds = []
            current = nil
            context.clearScale(owner)
        } else if let existing = current, existing.scale == scene.scale, lastRuns == scene.textRuns {
            batchReuseCount &+= 1
        } else {
            let batch = try context.prepare(runs, scale: scene.scale, owner: owner)
            if !batch.quads.isEmpty {
                if !isKnownUniquelyReferenced(&glyphs) { glyphs = DynamicBuffer() }
                _ = try glyphs.upload(batch.quads, device: device)
            }
            glyphCount = batch.quads.count
            runGlyphEnds = batch.runEnds
            lastRuns = scene.textRuns
            current = batch.page
            batchReuseCount &+= batch.reuses
            shapedHitCount &+= batch.hits
            shapeMissCount &+= batch.misses
            glyphRasterMissCount &+= batch.rasters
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

    /// Merge-walks primitives and text in z order (primitives first on ties, matching v0.6 where text always
    /// painted last). Pipeline stages: 0 shapes, 1 images, 2 sparklines, 3 glyphs. A band closes whenever an
    /// item must paint under a stage the current band already used.
    /// 3D line draws (keys sorted) also close the band: everything before a line's key paints under it.
    private func computeBands(_ items: [RenderPrimitive], _ runs: [TextRun], lines: [(Int32, UInt32)] = []) {
        var counts = (shapes: 0, images: 0, sparks: 0, runs: 0)
        var start = counts
        var backdrop = DrawBand.Backdrop.none
        var stage = -1
        var morphIndex = 0
        var lineCursor = 0
        var bandLines = 0
        func close() {
            let band = DrawBand(backdrop: backdrop, shapes: start.shapes..<counts.shapes,
                                images: start.images..<counts.images, sparks: start.sparks..<counts.sparks, runs: start.runs..<counts.runs)
            if !band.shapes.isEmpty || !band.images.isEmpty || !band.sparks.isEmpty || !band.runs.isEmpty {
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
        while i < items.count || counts.runs < runs.count {
            let j = counts.runs
            if j >= runs.count || (i < items.count
                && (items[i].zIndex, items[i].paintSegment) <= (runs[j].zIndex, runs[j].paintSegment)) {
                passLines(before: (items[i].zIndex, items[i].paintSegment))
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
                    backdrop = items[i].glassProfile == nil ? .base : .pyramid
                    if backdrop == .pyramid { needsGlassMips = true }
                }
                stage = next
                switch next {
                case 1: counts.images += 1
                case 2: counts.sparks += 1
                default: counts.shapes += 1
                }
                i += 1
            } else {
                passLines(before: (runs[j].zIndex, runs[j].paintSegment))
                stage = 3
                counts.runs += 1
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
