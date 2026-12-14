import SwiftalCore

/// Tap / hover closures registered for one hit-region `nodeID`.
struct InteractionHandlers: Sendable {
    var focusID: String?
    var activate: (@Sendable () -> Void)?
    var adjust: (@Sendable (Int) -> Void)?
    var cursor: PointerCursor?
    var accessibility: AccessibilityNode?
    var tap: (@Sendable () -> Void)?
    var hover: (@Sendable (Bool) -> Void)?
}

/// Mutable sink for the emit pass; carries the inherited clip / opacity / zIndex state.
final class Emitter {
    var scrollViewport = Rect2D.zero
    var scrollContentHeight: Float = 0
    var accessibilityNodes = [AccessibilityNode]()
    var primitives: [RenderPrimitive] = []
    var textRuns: [TextRun] = []
    var hitRegions: [HitRegion] = []
    var handlers: [UInt64: InteractionHandlers] = [:]
    private(set) var streams: [GPURingStream] = []
    private var streamIDs: Set<UInt32> = []

    var clip: Rect2D = .infinite
    var opacity: Float = 1
    var zIndex: Int32 = 0
    var needsZSort = false

    func register(_ stream: GPURingStream) {
        if streamIDs.insert(stream.id).inserted {
            streams.append(stream)
        }
    }

    func addHitRegion(nodeID: UInt64, frame: Rect2D, handlers newHandlers: InteractionHandlers) {
        var actions = newHandlers
        if actions.accessibility != nil || actions.focusID != nil {
            var node = actions.accessibility ?? AccessibilityNode(id: nodeID, frame: frame, label: actions.focusID)
            node.id = nodeID
            node.frame = frame
            node.clipRect = clip
            node.focusID = actions.focusID
            node.pressAction = node.pressAction ?? actions.activate ?? actions.tap
            node.adjustAction = node.adjustAction ?? actions.adjust
            accessibilityNodes.append(node)
            if !node.isEnabled { return }
            actions.tap = actions.tap ?? node.pressAction
        }
        guard actions.tap != nil || actions.hover != nil || actions.cursor != nil else { return }
        var region = HitRegion(nodeID: nodeID, frame: frame, clipRect: clip, zIndex: zIndex, order: hitRegions.count)
        region.cursor = actions.cursor ?? (actions.tap == nil ? .arrow : .pointingHand)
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
