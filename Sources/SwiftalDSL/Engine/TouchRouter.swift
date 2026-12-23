import SwiftalCore

/// Deliver the resulting batches only after the mutating call returns: a handler can call the engine again.
struct TouchRouter: Sendable {
    typealias Handler = @MainActor @Sendable ([TouchEvent]) -> Void

    struct Batch: Sendable {
        let handler: Handler
        var events: [TouchEvent] = []
    }

    private struct Capture: Sendable {
        let nodeID: UInt64
        let handler: Handler
        var last: TouchEvent
        var order: Int

        func appendCancellation(to batches: inout [UInt64: Batch]) {
            var event = last
            event.phase = .cancelled
            event.delta = .zero
            batches[nodeID, default: Batch(handler: handler)].events.append(event)
        }
    }

    private var captures: [UInt64: Capture] = [:]
    private var pendingCancellations: [UInt64: Batch] = [:]

    // A node can disappear and return between two geometry updates of the host.
    // Retire its contacts at publication, but call the handlers with the next input.
    mutating func detachMissing(from handlers: [UInt64: InteractionHandlers]) {
        for (id, contact) in captures where handlers[contact.nodeID]?.touches == nil {
            captures.removeValue(forKey: id)
            contact.appendCancellation(to: &pendingCancellations)
        }
    }

    mutating func takeCancellations() -> [UInt64: Batch] {
        defer { pendingCancellations = [:] }
        return pendingCancellations
    }

    mutating func route(_ events: [TouchEvent], scene: RenderScene, spaces: [SpaceTransform],
                        handlers: [UInt64: InteractionHandlers]) -> [UInt64: Batch] {
        var batches = [UInt64: Batch]()
        for var event in events {
            let region: HitRegion
            let handler: Handler
            if event.phase == .began {
                guard captures[event.id] == nil else { continue }
                // A button or drag target painted above the surface must block it.
                let hit = scene.hitRegion(at: event.location, spaces: spaces) { candidate in
                    guard let actions = handlers[candidate.nodeID] else { return false }
                    return actions.touches != nil || actions.takesPress
                }
                guard let hit, let action = handlers[hit.nodeID]?.touches else { continue }
                region = hit
                // Fingers joining a live gesture share its original callback,
                // even if a layout pass has rebuilt the closure in the meantime.
                handler = batches[hit.nodeID]?.handler
                    ?? captures.values.first { $0.nodeID == hit.nodeID }?.handler
                    ?? action
                event.delta = .zero
            } else {
                guard let capture = captures[event.id] else { continue }
                let regions = scene.hitRegions
                // The paint slot may change on relayout. Never transfer a live
                // contact to a replacement node that happens to occupy that slot.
                let current = regions.indices.contains(capture.order) && regions[capture.order].nodeID == capture.nodeID
                    ? regions[capture.order] : regions.first { $0.nodeID == capture.nodeID }
                guard let current else {
                    captures.removeValue(forKey: event.id)?.appendCancellation(to: &batches)
                    continue
                }
                region = current
                handler = capture.handler
                event.delta = Point2D(x: event.location.x - capture.last.location.x,
                                      y: event.location.y - capture.last.location.y)
            }
            let group = Int(region.scrollGroup)
            let content = (spaces.indices.contains(group) ? spaces[group] : .identity).toContent(event.location)
            guard content.x.isFinite, content.y.isFinite else {
                captures.removeValue(forKey: event.id)?.appendCancellation(to: &batches)
                continue
            }
            event.localLocation = Point2D(x: content.x - region.frame.x, y: content.y - region.frame.y)
            event.nodeSize = region.frame.size
            if event.phase == .ended || event.phase == .cancelled {
                captures.removeValue(forKey: event.id)
            } else {
                captures[event.id] = Capture(nodeID: region.nodeID, handler: handler, last: event, order: region.order)
            }
            batches[region.nodeID, default: Batch(handler: handler)].events.append(event)
        }
        return batches
    }
}
