import SwiftalCore

/// Tap / hover closures registered for one hit-region `nodeID`.
struct InteractionHandlers: Sendable {
    var tap: (@Sendable () -> Void)?
    var hover: (@Sendable (Bool) -> Void)?
}

/// Mutable sink for the emit pass; carries the inherited clip / opacity / zIndex state.
final class Emitter {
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
        hitRegions.append(HitRegion(nodeID: nodeID, frame: frame, clipRect: clip, zIndex: zIndex, order: hitRegions.count))
        var merged = handlers[nodeID] ?? InteractionHandlers()
        if let tap = newHandlers.tap { merged.tap = tap }
        if let hover = newHandlers.hover { merged.hover = hover }
        handlers[nodeID] = merged
    }

    /// Stable sort by `zIndex`, preserving paint order among equal z (no-op when nothing used `zIndex`).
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
