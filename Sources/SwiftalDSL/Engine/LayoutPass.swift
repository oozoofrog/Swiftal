import SwiftalCore

struct PassConfiguration: Equatable, Sendable {
    var viewport: Size2D
    var scale: Float
    var clearColor: ColorRGBA

    static func == (a: Self, b: Self) -> Bool {
        a.viewport.isSame(as: b.viewport) && a.scale.isSame(as: b.scale) && a.clearColor.isSame(as: b.clearColor)
    }
}

// With `==`, a NaN differs from itself. A scene that shows one would always look out of date, and passes would never end.

extension Float {
    func isSame(as other: Float) -> Bool { self == other || (isNaN && other.isNaN) }
}

extension Size2D {
    func isSame(as other: Size2D) -> Bool { width.isSame(as: other.width) && height.isSame(as: other.height) }
}

extension ColorRGBA {
    func isSame(as other: ColorRGBA) -> Bool {
        r.isSame(as: other.r) && g.isSame(as: other.g) && b.isSame(as: other.b) && a.isSame(as: other.a)
    }
}

/// Everything a pass reads, captured on the main actor in one step.
struct PassInput: Sendable {
    let root: AnySwiftalView
    let measurer: any TextMeasurer
    let configuration: PassConfiguration
    /// Invalidations that this input answers.
    let invalidations: UInt64
    let editingTextInputID: String?
    let signals: [SignalKey: any SignalCell]
    /// Text sizes of another engine.
    let knownSizes: TextSizes
    /// Number of text sizes that this engine may keep.
    let textRoom: Int
    /// Revision of a result to release before the pass.
    let retired: UInt64?
    let place: ScenePlace?
    /// A frame can show the scene before the main actor publishes it.
    let isEarly: Bool
    /// Menus and text inputs need the host, so their accessibility press goes through the engine.
    let activate: @MainActor @Sendable (UInt64) -> Void
}

final class PassOutput: Sendable {
    let configuration: PassConfiguration
    let invalidations: UInt64
    let reads: Set<SignalKey>
    let scene: RenderScene
    let handlers: [UInt64: InteractionHandlers]
    let streams: [GPURingStream]
    let numericStreams: [GPUNumericStream]
    let richEditors: [RichTextPlacement]
    let textInputs: [String: TextInputSpec]
    /// The scene as the consumer needs it.
    let prepared: (any Sendable)?
    /// Text sizes for other engines.
    let sizes: TextSizes?
    /// Number of text sizes that the engine holds after the pass.
    let textSizeCount: Int

    fileprivate init(_ input: PassInput, reads: Set<SignalKey>, scene: RenderScene, textInputs: [String: TextInputSpec],
                     emitter: Emitter, text: TextCaches) {
        configuration = input.configuration
        invalidations = input.invalidations
        self.reads = reads
        self.scene = scene
        self.textInputs = textInputs
        // The host moves its native text views together with the scene that main publishes.
        prepared = input.place?.prepare(scene, emitter.streams, emitter.numericStreams,
                                        input.isEarly && emitter.richEditors.isEmpty)
        handlers = emitter.handlers
        streams = emitter.streams
        numericStreams = emitter.numericStreams
        richEditors = emitter.richEditors
        sizes = text.share()
        textSizeCount = text.sizes.count
    }
}

extension LayoutDomain {
    /// Runs one pass. `task` is the handle of the calling task.
    func run(_ input: PassInput, in task: some Sendable) async -> PassOutput {
        precondition(!isRunning, "A layout domain runs one pass at a time")
        isRunning = true
        if let retired = input.retired { release(retired) }
        signals = input.signals
        text.beginPass(known: input.knownSizes, room: input.textRoom)
        reads.reserveCapacity(lastCounts.reads)
        defer {
            signals = [:]
            reads = []
            text.endPass()
            isRunning = false
        }
        let output = await withPass(in: task) { await output(for: input) }
        results[output.scene.revision] = output
        return output
    }

    /// Call it when the engine no longer holds the result.
    func release(_ revision: UInt64) {
        results[revision] = nil
    }

    private func output(for input: PassInput) async -> PassOutput {
        let signpost = SwiftalSignpost.begin("Layout")
        defer { SwiftalSignpost.end("Layout", signpost) }
        let start = SuspendingClock.now
        let emitter = Emitter()
        emitter.editingTextInputID = input.editingTextInputID
        emitter.primitives.reserveCapacity(lastCounts.primitives)
        emitter.textRuns.reserveCapacity(lastCounts.textRuns)
        var nodes = await layOut(input, emitter)
        while nodes.popLast() != nil {}
        emitter.finalizeZOrder()

        var textInputs = [String: TextInputSpec]()
        for handlers in emitter.handlers.values {
            if let spec = handlers.textInput { textInputs[spec.id] = spec }
        }
        let activate = input.activate
        for index in emitter.accessibilityNodes.indices {
            let nodeID = emitter.accessibilityNodes[index].id
            guard let handlers = emitter.handlers[nodeID], handlers.menu != nil || handlers.textInput != nil else { continue }
            emitter.accessibilityNodes[index].pressAction = { activate(nodeID) }
        }

        revision &+= 1
        lastCounts = (emitter.primitives.count, emitter.textRuns.count, reads.count)
        let elapsedUs = start.duration(to: .now) / .microseconds(1)
        var scene = RenderScene(
            viewport: input.configuration.viewport,
            scale: input.configuration.scale,
            clearColor: input.configuration.clearColor,
            primitives: emitter.primitives,
            textRuns: emitter.textRuns,
            hitRegions: emitter.hitRegions,
            revision: revision,
            layoutDurationUs: elapsedUs,
            accessibilityNodes: emitter.accessibilityNodes,
            scrollViewport: emitter.scrollViewport,
            scrollContentHeight: emitter.scrollContentHeight,
            scrollRegions: emitter.scrollRegions,
            transformRegions: emitter.transformRegions,
            textInputRegions: emitter.textInputRegions,
            viewports3D: emitter.viewports3D,
            spatialLayers: emitter.spatialLayers,
            meshes3D: emitter.meshes3D,
            particleAttraction: emitter.particleAttraction,
            numericTextSlots: emitter.numericTextSlots
        )
        scene.particleMorphs = emitter.particleMorphs
        return PassOutput(input, reads: reads, scene: scene, textInputs: textInputs, emitter: emitter, text: text)
    }

    /// Lays the root view out into `emitter`. Returns the nodes that the caller has to release one by one from the end.
    private func layOut(_ input: PassInput, _ emitter: Emitter) async -> [LayoutNode] {
        let viewport = input.configuration.viewport
        var nodes: [LayoutNode] = []
        await resolveView(input.root, ResolveContext(sizer: TextSizer(measurer: input.measurer, caches: text)), into: &nodes)
        let root: LayoutNode
        switch nodes.count {
        case 0: return []
        case 1: root = nodes[0]
        default: root = ZStackNode(id: Identity.mix(Identity.root, NodeTag.implicitGroup.rawValue),
                                   alignment: .topLeading, children: nodes)
        }
        var size = await root.measure(ProposedSize(viewport))
        if !size.width.isFinite { size.width = viewport.width }
        if !size.height.isFinite { size.height = viewport.height }
        await root.place(in: Rect2D(origin: .zero, size: size))
        await root.emit(emitter)
        // A node that still owns its children releases them recursively. That is the fastest way, but a deep tree
        // overflows the stack of a pool thread, so there the parents go first.
        return root.height > 100 ? root.flattened().reversed() : []
    }
}
