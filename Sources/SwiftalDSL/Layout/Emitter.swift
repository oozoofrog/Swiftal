import SwiftalCore

/// Built-in pan / zoom behaviour of an interactive `TransformGroup`.
struct PanZoomSpec: Sendable {
    let id: String
    let minScale: Float
    let maxScale: Float
}

/// Native popup menu presented by the host for `PickerButton`.
struct MenuSpec: Sendable {
    let options: [String]
    let selectedIndex: Int
    let onSelect: @Sendable (Int) -> Void
}

/// Editing callbacks of a `TextField` / `TextArea`.
struct TextInputSpec: Sendable {
    let id: String
    let onChange: (@Sendable (String) -> Void)?
    let onCommit: (@Sendable (String) -> Void)?
}

/// Tap / hover / pointer closures registered for one hit-region `nodeID`.
struct InteractionHandlers: Sendable {
    var focusID: String?
    var activate: (@Sendable () -> Void)?
    var adjust: (@Sendable (Int) -> Void)?
    var cursor: PointerCursor?
    var accessibility: AccessibilityNode?
    var tap: (@Sendable () -> Void)?
    var hover: (@Sendable (Bool) -> Void)?
    var touches: (@Sendable ([TouchEvent]) -> Void)?
    var pointer: (@Sendable (PointerEvent) -> Void)?
    var rightClick: (@Sendable (Point2D, KeyModifiers) -> Void)?
    var scroll: (@Sendable (ScrollEvent) -> Void)?
    var magnify: (@Sendable (MagnifyEvent) -> Void)?
    var menu: MenuSpec?
    var textInput: TextInputSpec?
    var panZoom: PanZoomSpec?

    var isInteractive: Bool {
        tap != nil || hover != nil || cursor != nil || pointer != nil || rightClick != nil || scroll != nil
            || touches != nil || magnify != nil || menu != nil || textInput != nil || panZoom != nil
    }

    /// Whether a primary-button press on this region does something (tap, capture, menu, text, pan).
    var takesPress: Bool { tap != nil || pointer != nil || menu != nil || textInput != nil || panZoom != nil }
}

/// Mutable sink for the emit pass; carries the inherited clip / opacity / zIndex / coordinate-space state.
final class Emitter {
    var scrollViewport = Rect2D.zero
    var scrollContentHeight: Float = 0
    var accessibilityNodes = [AccessibilityNode]()
    var primitives: [RenderPrimitive] = []
    var particleMorphs: [ParticleMorph] = []
    var textRuns: [TextRun] = []
    var numericTextSlots: [NumericTextSlot] = []
    var hitRegions: [HitRegion] = []
    var handlers: [UInt64: InteractionHandlers] = [:]
    var scrollRegions: [ScrollRegionInfo] = []
    var transformRegions: [TransformRegionInfo] = []
    var richEditors: [RichTextPlacement] = []
    var textInputRegions: [TextInputRegion] = []
    var viewports3D: [Viewport3DInfo] = []
    var spatialLayers: [SpatialLayerInfo] = []
    var particleAttraction: ParticleAttraction?
    var meshes3D: [Mesh3DInstance] = []
    /// Innermost enclosing `Viewport3D` (frame in the content space of its parent group).
    var viewport3D: (id: String, frame: Rect2D)?
    /// Innermost enclosing `Surface3D`; meshes emitted inside ride on it.
    var layer3D: String?
    private(set) var streams: [GPURingStream] = []
    private var streamIDs: Set<UInt32> = []
    private(set) var numericStreams: [GPUNumericStream] = []
    private var numericStreamIDs: Set<UInt32> = []

    /// Content clip in the coordinate space of `space` (reset to `.infinite` on entering a new space).
    var clip: Rect2D = .infinite
    var opacity: Float = 1
    var inert = false
    var zIndex: Int32 = 0
    var needsZSort = false
    /// Innermost scroll / transform group id; stamped into every emitted element's `scrollGroup`.
    var space: UInt32 = 0
    private var nextSpace: UInt32 = 1
    /// Text input currently edited through the host's AppKit portal (its Metal text is suppressed).
    var editingTextInputID: String?

    func register(_ stream: GPURingStream) {
        if streamIDs.insert(stream.id).inserted {
            streams.append(stream)
        }
    }

    func register(_ stream: GPUNumericStream) {
        if numericStreamIDs.insert(stream.id).inserted {
            numericStreams.append(stream)
        }
    }

    /// Allocates the next coordinate-space id. Children always receive larger ids than their parents.
    func allocateSpace() -> UInt16 {
        let id = nextSpace
        nextSpace = min(nextSpace + 1, UInt32(UInt16.max))
        return UInt16(id)
    }

    /// Emits `body` inside a new coordinate space with a fresh content clip.
    func within(space id: UInt16, _ body: () -> Void) {
        let (savedClip, savedSpace) = (clip, space)
        clip = .infinite
        space = UInt32(id)
        body()
        clip = savedClip
        space = savedSpace
    }

    /// Emits `body` inside a 3D viewport rooted at `frame` (its flat children live on the world's `z == 0` plane).
    func within(viewport id: String, frame: Rect2D, camera: Camera3D?, depthBuffer: DepthBufferMode,
                debugDepthBuffer: Bool, _ body: () -> Void) {
        let groupId = allocateSpace()
        viewports3D.append(Viewport3DInfo(id: id, groupId: groupId, frame: frame,
                                          camera: camera ?? .standard2D(viewport: frame.size), depthBuffer: depthBuffer,
                                          parentGroup: UInt16(truncatingIfNeeded: space), clipRect: clip,
                                          debugDepthBuffer: debugDepthBuffer, zIndex: zIndex, order: viewports3D.count))
        let saved = (viewport3D, layer3D)
        viewport3D = (id, frame)
        layer3D = nil
        within(space: groupId, body)
        (viewport3D, layer3D) = saved
    }

    func addHitRegion(nodeID: UInt64, frame: Rect2D, handlers newHandlers: InteractionHandlers) {
        guard !inert else { return }
        var actions = newHandlers
        if actions.accessibility != nil || actions.focusID != nil {
            var node = actions.accessibility ?? AccessibilityNode(id: nodeID, frame: frame, label: actions.focusID)
            node.id = nodeID
            node.frame = frame
            node.clipRect = clip
            node.scrollGroup = space
            node.focusID = actions.focusID
            node.pressAction = node.pressAction ?? actions.activate ?? actions.tap
            node.adjustAction = node.adjustAction ?? actions.adjust
            accessibilityNodes.append(node)
            if !node.isEnabled { return }
            actions.tap = actions.tap ?? node.pressAction
        }
        guard actions.isInteractive else { return }
        var region = HitRegion(nodeID: nodeID, frame: frame, clipRect: clip, zIndex: zIndex, order: hitRegions.count,
                               scrollGroup: space)
        region.cursor = actions.cursor ?? (actions.textInput != nil ? .iBeam
            : actions.panZoom != nil ? .openHand
            : actions.takesPress ? .pointingHand : .arrow)
        hitRegions.append(region)
        handlers[nodeID] = actions
    }

    /// (primitive count, text count, numeric count) at every `Surface3D` boundary, in emission order.
    private var paintBreaks: [(primitives: Int, runs: Int, numerics: Int)] = []

    /// Segment stamped on items emitted now (bumped by every `breakPaintSegment()`).
    var paintSegment: UInt32 { UInt32(paintBreaks.count) }

    /// Starts a new paint segment: items emitted after this call never band with text emitted before it.
    func breakPaintSegment() {
        paintBreaks.append((primitives.count, textRuns.count, numericTextSlots.count))
    }

    func finalizeZOrder() {
        for (k, mark) in paintBreaks.enumerated() {
            let segment = UInt32(k + 1)
            let next = k + 1 < paintBreaks.count
                ? paintBreaks[k + 1]
                : (primitives.count, textRuns.count, numericTextSlots.count)
            for i in mark.primitives..<next.primitives { primitives[i].paintSegment = segment }
            for i in mark.runs..<next.runs { textRuns[i].paintSegment = segment }
            for i in mark.numerics..<next.numerics { numericTextSlots[i].paintSegment = segment }
        }
        guard needsZSort else { return }
        primitives = primitives.enumerated()
            .sorted { ($0.element.zIndex, $0.offset) < ($1.element.zIndex, $1.offset) }
            .map(\.element)
        textRuns = textRuns.enumerated()
            .sorted { ($0.element.zIndex, $0.offset) < ($1.element.zIndex, $1.offset) }
            .map(\.element)
        numericTextSlots = numericTextSlots.enumerated()
            .sorted { ($0.element.zIndex, $0.offset) < ($1.element.zIndex, $1.offset) }
            .map(\.element)
    }
}
