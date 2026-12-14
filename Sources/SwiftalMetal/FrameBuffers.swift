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
    private var intermediate: MTLTexture?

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

    let shapes = DynamicBuffer()
    let glyphs = DynamicBuffer()
    let atlas = GlyphAtlas()
    let spark = SparklinePipeline()

    // Only live submissions carry a serial. An offscreen render always prepares
    // its own data, even when the caller uses the same RenderScene.revision.
    var serial: UInt64?
    var shapeCount = 0
    var glyphCount = 0
    var sparkSlots = [RenderPrimitive]()

    @discardableResult
    func prepare(_ scene: RenderScene, serial: UInt64?, device: MTLDevice) throws -> Bool {
        if let serial, serial == self.serial { return false }
        let signpost = SwiftalSignpost.begin("Prepare")
        defer { SwiftalSignpost.end("Prepare", signpost) }
        self.serial = nil
        shapeCount = 0
        glyphCount = 0
        sparkSlots.removeAll(keepingCapacity: true)
        if !scene.primitives.isEmpty {
            let items = ordered(scene.primitives, by: \.zIndex)
            let buffer = try shapes.reserve(items.count * MemoryLayout<Instance>.stride, device: device)
            let destination = buffer.contents().bindMemory(to: Instance.self, capacity: items.count)
            for item in items {
                if item.kind == .sparklineSlot {
                    sparkSlots.append(item)
                } else {
                    destination[shapeCount] = Instance(item)
                    shapeCount += 1
                }
            }
        }
        if !scene.textRuns.isEmpty {
            let runs = ordered(scene.textRuns, by: \.zIndex)
            let prepared = try atlas.prepare(runs, scale: scene.scale, device: device)
            if !prepared.quads.isEmpty {
                if prepared.changed || glyphs.storage == nil {
                    do {
                        _ = try glyphs.upload(prepared.quads, device: device)
                    } catch {
                        atlas.resetBatch()
                        throw error
                    }
                }
                glyphCount = prepared.quads.count
            }
        } else {
            atlas.resetBatch()
        }
        self.serial = serial
        return true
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
    private var slots = [Instance]()

    func encode(_ primitives: [RenderPrimitive], streams: [UInt32: GPURingStream],
                encoder: MTLRenderCommandEncoder, state: MTLRenderPipelineState) throws -> Int {
        var sources = [UInt32: GPURingStream]()
        for p in primitives {
            sources[p.streamID] = streams[p.streamID]
        }
        guard !sources.isEmpty else { return 0 }
        let capacity = sources.values.reduce(0) { $0 + $1.capacity }
        let buffer = try samples.reserve(capacity * MemoryLayout<Float>.stride, device: encoder.device)
        var ranges = [UInt32: (UInt32, UInt32)]()
        var offset = 0
        let base = buffer.contents().assumingMemoryBound(to: Float.self)
        for stream in sources.values {
            let destination = UnsafeMutableBufferPointer(start: base + offset, count: stream.capacity)
            let n = stream.copyNormalized(into: destination)
            guard n >= 2 else { continue }
            ranges[stream.id] = (UInt32(offset), UInt32(n))
            offset += n
        }
        slots.removeAll(keepingCapacity: true)
        for p in primitives where p.frame.width > 0 && p.frame.height > 0 {
            guard let range = ranges[p.streamID] else { continue }
            var slot = Instance(p)
            // Resolve the occupied width at upload time so stream changes never require layout.
            if p.param2 > Float(range.1) {
                let width = p.frame.width * Float(range.1 - 1) / (p.param2 - 1)
                slot.frame.x += p.frame.width - width
                slot.frame.z = width
            }
            slot.info.y = range.0
            slot.info.z = range.1
            slots.append(slot)
        }
        guard !slots.isEmpty else { return 0 }
        encoder.setFragmentBuffer(buffer, offset: 0, index: 1)
        encoder.drawBatch(state, try instances.upload(slots, device: encoder.device), count: slots.count)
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
