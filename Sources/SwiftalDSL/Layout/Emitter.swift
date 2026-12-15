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
    var pointer: (@Sendable (PointerEvent) -> Void)?
    var rightClick: (@Sendable (Point2D, KeyModifiers) -> Void)?
    var scroll: (@Sendable (ScrollEvent) -> Void)?
    var magnify: (@Sendable (MagnifyEvent) -> Void)?
    var menu: MenuSpec?
    var textInput: TextInputSpec?
    var panZoom: PanZoomSpec?

    var isInteractive: Bool {
        tap != nil || hover != nil || cursor != nil || pointer != nil || rightClick != nil || scroll != nil
            || magnify != nil || menu != nil || textInput != nil || panZoom != nil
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
    var textRuns: [TextRun] = []
    var hitRegions: [HitRegion] = []
    var handlers: [UInt64: InteractionHandlers] = [:]
    var scrollRegions: [ScrollRegionInfo] = []
    var transformRegions: [TransformRegionInfo] = []
    var textInputRegions: [TextInputRegion] = []
    private(set) var streams: [GPURingStream] = []
    private var streamIDs: Set<UInt32> = []

    /// Content clip in the coordinate space of `space` (reset to `.infinite` on entering a new space).
    var clip: Rect2D = .infinite
    var opacity: Float = 1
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

    func addHitRegion(nodeID: UInt64, frame: Rect2D, handlers newHandlers: InteractionHandlers) {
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

    func finalizeZOrder() {
        guard needsZSort else { return }
        primitives = primitives.enumerated()
            .sorted { ($0.element.zIndex, $0.offset) < ($1.element.zIndex, $1.offset) }
            .map(\.element)
        textRuns = textRuns.enumerated()
            .sorted { ($0.element.zIndex, $0.offset) < ($1.element.zIndex, $1.offset) }
            .map(\.element)
    }
}
