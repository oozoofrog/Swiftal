import Metal
import SwiftalCore
import os

public enum ResourceReleasePolicy: Sendable {
    case transient, allRecreatable
}

/// Metal objects are immutable after initialization. The views of a context share them.
public final class SwiftalMetalContext: Sendable {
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

    private struct AtlasPage {
        /// Nil after the view closed, because another view can get the same identifier.
        var owner: ObjectIdentifier?
        weak var lease: GlyphPage.Lease?
    }

    private struct Registry {
        var resources = [ObjectIdentifier: MetalResourceSnapshot]()
        /// Also replaced pages, until the last command that reads them is complete.
        var pages = [AtlasPage]()
        var timing = FrameTimingSnapshot()
    }
    private let registry = OSAllocatedUnfairLock(initialState: Registry())

    func update(_ id: ObjectIdentifier, resources: MetalResourceSnapshot?) {
        registry.withLock {
            $0.resources[id] = resources
            guard resources == nil else { return }
            for i in $0.pages.indices where $0.pages[i].owner == id { $0.pages[i].owner = nil }
        }
    }

    func add(_ page: GlyphPage, owner: ObjectIdentifier) {
        registry.withLock { [lease = page.lease] in
            $0.pages.removeAll { $0.lease == nil }
            $0.pages.append(AtlasPage(owner: owner, lease: lease))
        }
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
            for page in state.pages where owner == nil || owner == page.owner {
                guard let lease = page.lease else { continue }
                total.atlasPageCount += 1
                total.atlasBytes += lease.bytes
            }
            return total
        }
        // The image, morph and 3D pipelines compile on first use.
        total.pipelineCount = 5 + (shaders.image.isLoaded ? 1 : 0) + shaders.spatialPipelineCount
            + (shaders.morph.isLoaded ? 1 : 0) + (shaders.morphDepth.isLoaded ? 1 : 0)
        total.usedPrecompiledLibrary = shaders.usedPrecompiledLibrary
        return total
    }
}
