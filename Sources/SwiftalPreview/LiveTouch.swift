#if os(macOS) || os(iOS)
import CoreGraphics
import Foundation

/// A tap is only committed on release. Moving before the hold threshold can
/// never press a button, even if the finger pauses while scrolling.
struct LiveTouch {
    private enum Mode { case undecided, scroll, drag }
    private let rect: CGRect
    private let origin: CGPoint
    private let began: TimeInterval
    private var previous: CGPoint
    private var mode = Mode.undecided
    private(set) var ended = false

    init?(at point: CGPoint, time: TimeInterval, pixels: CGSize, bounds: CGRect) {
        guard !bounds.isEmpty, pixels.width > 0, pixels.height > 0 else { return nil }
        let scale = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let w = pixels.width * scale, h = pixels.height * scale
        rect = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
        guard rect.contains(point) else { return nil }
        origin = point
        previous = point
        began = time
    }

    private func event(_ kind: LiveEvent.Kind, _ point: CGPoint) -> LiveEvent {
        .init(kind: kind, x: Float((point.x - rect.minX) / rect.width),
              y: Float((point.y - rect.minY) / rect.height))
    }

    mutating func move(to point: CGPoint, time: TimeInterval, end: Bool = false) -> [LiveEvent] {
        guard !ended else { return [] }
        guard rect.contains(point) else { return cancel() }
        let held = time - began >= 0.4
        let delta = CGPoint(x: point.x - previous.x, y: point.y - previous.y)
        var output: [LiveEvent] = []
        if mode == .undecided {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 8 else {
                ended = end
                if end && !held { return [event(.down, point), event(.up, point)] }
                return []
            }
            mode = held ? .drag : .scroll
            if held { output.append(event(.down, origin)) }
        }
        if delta != .zero {
            if mode == .drag { output.append(event(.drag, point)) }
            else {
                var scroll = event(.scroll, point)
                scroll.dx = Float(delta.x)
                scroll.dy = Float(delta.y)
                output.append(scroll)
            }
        }
        previous = point
        ended = end
        if end && mode == .drag { output.append(event(.up, point)) }
        return output
    }

    mutating func cancel() -> [LiveEvent] {
        guard !ended else { return [] }
        ended = true
        return mode == .drag ? [event(.up, previous), event(.leave, previous)] : []
    }
}
#endif
