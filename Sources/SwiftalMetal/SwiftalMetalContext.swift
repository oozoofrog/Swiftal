import Metal
import SwiftalCore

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

    private struct View {
        weak var core: RenderCore?
    }
    @MainActor private var views = [View]()

    /// Returns the other open views.
    @MainActor func add(_ core: RenderCore) -> [RenderCore] {
        let others = views.compactMap(\.core)
        views = (others + [core]).map { View(core: $0) }
        return others
    }

    /// Creates the pipelines of another device on the thread of the caller. Views of the default device share one context.
    package static func shared(for device: MTLDevice?) throws -> SwiftalMetalContext {
        if let device, device.registryID != MTLCreateSystemDefaultDevice()?.registryID {
            return try SwiftalMetalContext(device: device)
        }
        return try shared()
    }

    /// The sample of the view that sent the newest frame. Asks one open view after the other, like `resourceSnapshot()`.
    @MainActor public func frameTimingSnapshot() async -> FrameTimingSnapshot {
        var newest = (time: 0.0, timing: FrameTimingSnapshot())
        for view in views {
            if let sample = await view.core?.lastSample(), sample.time > newest.time { newest = sample }
        }
        return newest.timing
    }

    /// Asks one open view after the other, and each finishes its frame first. So views that change meanwhile can give a sum
    /// that was not true at any one moment.
    @MainActor public func resourceSnapshot() async -> MetalResourceSnapshot {
        var total = MetalResourceSnapshot(), pages = Set<ObjectIdentifier>()
        total.pipelineCount = SwiftalShaders.sharedPipelineCount
        total.usedPrecompiledLibrary = shaders.usedPrecompiledLibrary
        for view in views {
            guard let (local, open) = await view.core?.resourcesAndPages() else { continue }
            for page in open where pages.insert(page.texture).inserted {
                total.atlasBytes += page.bytes
                total.atlasPageCount += 1
            }
            total.activeRendererCount += 1
            total.pipelineCount += local.pipelineCount - SwiftalShaders.sharedPipelineCount
            total.geometryBufferBytes += local.geometryBufferBytes
            total.glyphBufferBytes += local.glyphBufferBytes
            total.streamBufferBytes += local.streamBufferBytes
            total.intermediateTextureBytes += local.intermediateTextureBytes
            total.depthTextureBytes += local.depthTextureBytes
            total.meshBufferBytes += local.meshBufferBytes
        }
        return total
    }
}
