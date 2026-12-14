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

    func upload<T>(_ values: [T], device: MTLDevice) throws -> MTLBuffer {
        let bytes = values.count * MemoryLayout<T>.stride
        let buffer = try reserve(bytes, device: device)
        values.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
        return buffer
    }
}

final class FrameBuffers {
    private(set) var intermediate: MTLTexture?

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

    private(set) var shapes = DynamicBuffer()
    private(set) var glyphs = DynamicBuffer()
    weak var page: GlyphPage?
    private var lastRuns = [TextRun]()
    var batchReuseCount: UInt64 = 0
    var shapedHitCount: UInt64 = 0
    var shapeMissCount: UInt64 = 0
    var glyphRasterMissCount: UInt64 = 0

    func dropIntermediate() { intermediate = nil }

    func addResources(to total: inout MetalResourceSnapshot, counted: inout Set<ObjectIdentifier>) {
        if counted.insert(ObjectIdentifier(shapes)).inserted {
            total.geometryBufferBytes += shapes.storage?.length ?? 0
        }
        if counted.insert(ObjectIdentifier(glyphs)).inserted {
            total.glyphBufferBytes += glyphs.storage?.length ?? 0
        }
        total.streamBufferBytes += spark.bufferBytes
        total.intermediateTextureBytes += intermediate?.allocatedSize ?? 0
    }

    let spark = SparklinePipeline()

    // Only live submissions carry a serial. An offscreen render always prepares
    // its own data, even when the caller uses the same RenderScene.revision.
    var serial: UInt64?
    var shapeCount = 0
    var glyphCount = 0
    var sparkSlots = [RenderPrimitive]()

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
                shapes = peer.shapes
                glyphs = peer.glyphs
                shapeCount = peer.shapeCount
                glyphCount = peer.glyphCount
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
        let signpost = SwiftalSignpost.begin("Prepare")
        defer { SwiftalSignpost.end("Prepare", signpost) }
        self.serial = nil
        shapeCount = 0
        var nextSlots = [RenderPrimitive]()
        if !scene.primitives.isEmpty {
            let items = ordered(scene.primitives, by: \.zIndex)
            if !isKnownUniquelyReferenced(&shapes) { shapes = DynamicBuffer() }
            let buffer = try shapes.reserve(items.count * MemoryLayout<Instance>.stride, device: device)
            let destination = buffer.contents().bindMemory(to: Instance.self, capacity: items.count)
            for item in items {
                if item.kind == .sparklineSlot {
                    nextSlots.append(item)
                } else {
                    destination[shapeCount] = Instance(item)
                    shapeCount += 1
                }
            }
        }
        if nextSlots != sparkSlots {
            sparkSlots = nextSlots
            spark.invalidate()
        }
        if scene.textRuns.isEmpty {
            glyphCount = 0
            lastRuns = []
            current = nil
            context.clearScale(owner)
        } else if let existing = current, existing.scale == scene.scale, lastRuns == scene.textRuns {
            batchReuseCount &+= 1
        } else {
            let runs = ordered(scene.textRuns, by: \.zIndex)
            let batch = try context.prepare(runs, scale: scene.scale, owner: owner)
            if !batch.quads.isEmpty {
                if !isKnownUniquelyReferenced(&glyphs) { glyphs = DynamicBuffer() }
                _ = try glyphs.upload(batch.quads, device: device)
            }
            glyphCount = batch.quads.count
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
    private var needsLayout = true
    private var needsInstances = true
    private(set) var uploadBytes = 0
    var bufferBytes: Int { (samples.storage?.length ?? 0) + (instances.storage?.length ?? 0) }

    func invalidate() {
        prepared.removeAll(keepingCapacity: true)
        needsLayout = true
    }

    func encode(_ primitives: [RenderPrimitive], streams: [UInt32: GPURingStream],
                encoder: MTLRenderCommandEncoder, state: MTLRenderPipelineState) throws -> Int {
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
            if capacity > 0 { _ = try samples.reserve(capacity * MemoryLayout<Float>.stride, device: encoder.device) }
            needsLayout = false
            needsInstances = true
        }
        guard let buffer = samples.storage else { return 0 }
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
            for p in primitives where p.frame.width > 0 && p.frame.height > 0 {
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
                _ = try instances.upload(slots, device: encoder.device)
                uploadBytes += slots.count * MemoryLayout<Instance>.stride
            }
            needsInstances = false
        }
        guard !slots.isEmpty, let storage = instances.storage else { return 0 }
        encoder.setFragmentBuffer(buffer, offset: 0, index: 1)
        encoder.drawBatch(state, storage, count: slots.count)
        return 1
    }
}

extension MTLRenderCommandEncoder {
    func drawBatch(_ state: MTLRenderPipelineState, _ buffer: MTLBuffer, count: Int) {
        setRenderPipelineState(state)
        setVertexBuffer(buffer, offset: 0, index: 0)
        setFragmentBuffer(buffer, offset: 0, index: 0)
        drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
    }
}
