import Metal
import SwiftalCore
import os

public enum ResourceReleasePolicy: Sendable {
    case transient, allRecreatable
}

struct GlyphBatch {
    let page: GlyphPage
    let quads: [GlyphQuad]
    let runEnds: [Int]
    let numericTables: [PrewarmedFontTable]
    let reuses, hits, misses, rasters: UInt64
}

/// Metal objects are immutable after initialization. Only cold text preparation
/// takes the atlas lock. Frame telemetry never waits for CoreText.
public final class SwiftalMetalContext: @unchecked Sendable {
    private static let singleton = Result {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MetalRenderError.noDevice }
        return try SwiftalMetalContext(device: device)
    }

    /// The process-wide context. The first call creates it. If that fails, every later call throws the same error.
    public static func shared() throws -> SwiftalMetalContext { try singleton.get() }

    public let device: MTLDevice
    let commands: MTLCommandQueue
    let shaders: SwiftalShaders
    /// Textures for `ImageView` / `PrimitiveEmitter.image`, shared by every renderer on this context.
    public let textures: SwiftalTextureRegistry

    public init(device: MTLDevice) throws {
        // The first text of a process waits some milliseconds for the system font. Get the font while this thread creates
        // the pipelines, so that the first layout pass has it.
        Task.detached(priority: .interactive) { _ = CoreTextMeasurer.shared.measure("0", font: FontSpec(size: 12)) }
        guard let queue = device.makeCommandQueue() else { throw MetalRenderError.allocation }
        self.device = device
        commands = queue
        shaders = try SwiftalShaders(device: device)
        textures = SwiftalTextureRegistry(device: device)
    }

    private struct Retired {
        weak var page: GlyphPage?
    }

    private struct TextStorage {
        var lines = GlyphAtlas.Lines()
        var atlases = [Float: GlyphAtlas]()
        var scales = [ObjectIdentifier: Float]()
        var retired = [Retired]()

        mutating func retire(_ page: GlyphPage?) {
            retired.removeAll { $0.page == nil }
            if let page { retired.append(Retired(page: page)) }
        }

        mutating func prune() {
            for scale in atlases.keys where !scales.values.contains(scale) {
                retire(atlases.removeValue(forKey: scale)?.page)
            }
        }
    }
    private let text = OSAllocatedUnfairLock(uncheckedState: TextStorage())

    func prepare(_ runs: [TextRun], numericSlots: [NumericTextSlot] = [], scale: Float, owner: ObjectIdentifier) throws -> GlyphBatch {
        try text.withLockUnchecked { storage in
            if storage.scales.updateValue(scale, forKey: owner) != scale { storage.prune() }
            let atlas = storage.atlases[scale] ?? GlyphAtlas(lines: storage.lines)
            storage.atlases[scale] = atlas
            let previous = atlas.page
            let hits = atlas.shapedHitCount
            let misses = atlas.shapeMissCount
            let rasters = atlas.glyphRasterMissCount
            defer {
                if previous !== atlas.page { storage.retire(previous) }
            }
            let result = try atlas.prepare(runs, numericSlots: numericSlots, scale: scale, device: device)
            guard let page = atlas.page else { throw MetalRenderError.allocation }
            return GlyphBatch(page: page, quads: result.quads, runEnds: result.runEnds,
                              numericTables: result.numericTables, reuses: result.changed ? 0 : 1,
                              hits: atlas.shapedHitCount &- hits, misses: atlas.shapeMissCount &- misses,
                              rasters: atlas.glyphRasterMissCount &- rasters)
        }
    }

    func clearScale(_ owner: ObjectIdentifier) {
        text.withLockUnchecked { storage in
            if storage.scales.removeValue(forKey: owner) != nil { storage.prune() }
        }
    }

    public func purgeUnusedResources() {
        text.withLockUnchecked { storage in
            storage.prune()
            storage.retired.removeAll { $0.page == nil }
            if storage.atlases.isEmpty { storage.lines = GlyphAtlas.Lines() }
        }
    }

    private struct Registry {
        var resources = [ObjectIdentifier: MetalResourceSnapshot]()
        var timing = FrameTimingSnapshot()
    }
    private let registry = OSAllocatedUnfairLock(initialState: Registry())

    func update(_ id: ObjectIdentifier, resources: MetalResourceSnapshot?) {
        registry.withLock { $0.resources[id] = resources }
    }

    func record(_ timing: FrameTimingSnapshot) {
        registry.withLock { registry in
            // A frame ends after the next one began, so the GPU time comes on its own.
            let gpuUS = registry.timing.gpuUS
            registry.timing = timing
            registry.timing.gpuUS = gpuUS
        }
    }

    func record(gpuUS: Double) {
        registry.withLock { $0.timing.gpuUS = gpuUS }
    }

    /// Creates the pipelines of another device on the thread of the caller. Views of the default device share one context.
    package static func shared(for device: MTLDevice?) throws -> SwiftalMetalContext {
        if let device, device.registryID != MTLCreateSystemDefaultDevice()?.registryID {
            return try SwiftalMetalContext(device: device)
        }
        return try shared()
    }

    /// Most recent sample from any renderer using this context.
    public func frameTimingSnapshot() -> FrameTimingSnapshot { registry.withLock { $0.timing } }

    public func resourceSnapshot() -> MetalResourceSnapshot { resources(for: nil) }

    func resources(for owner: ObjectIdentifier?) -> MetalResourceSnapshot {
        var total = registry.withLock { state in
            var total = MetalResourceSnapshot()
            total.activeRendererCount = state.resources.count
            for (id, local) in state.resources where owner == nil || owner == id {
                total.geometryBufferBytes += local.geometryBufferBytes
                total.glyphBufferBytes += local.glyphBufferBytes
                total.streamBufferBytes += local.streamBufferBytes
                total.intermediateTextureBytes += local.intermediateTextureBytes
                total.depthTextureBytes += local.depthTextureBytes
                total.meshBufferBytes += local.meshBufferBytes
            }
            return total
        }
        // The image, morph and 3D pipelines compile on first use.
        total.pipelineCount = 5 + (shaders.image.isLoaded ? 1 : 0) + shaders.spatialPipelineCount
            + (shaders.morph.isLoaded ? 1 : 0) + (shaders.morphDepth.isLoaded ? 1 : 0)
        total.usedPrecompiledLibrary = shaders.usedPrecompiledLibrary
        text.withLockUnchecked { storage in
            func count(_ page: GlyphPage?) {
                guard let page else { return }
                total.atlasPageCount += 1
                total.atlasBytes += page.texture.width * page.texture.height * (page.texture.pixelFormat == .rgba8Unorm ? 4 : 1)
            }
            for atlas in storage.atlases.values { count(atlas.page) }
            for retired in storage.retired { count(retired.page) }
        }
        return total
    }
}
