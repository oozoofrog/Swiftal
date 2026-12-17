#if os(macOS)
import AppKit

/// The receiver displays only its peer's pixel buffer. Letterboxing never
/// becomes a click target. No NSEvent crosses the wire in either direction.
@MainActor final class LiveSurface: NSView {
    var emit: ((LiveEvent) -> Void)?
    var invalidFrame: (() -> Void)?
    private var tracker: NSTrackingArea?
    private var pending: Data?
    private var decoding: Task<Void, Never>?
    private var pixels: CGSize = .zero
    private var dragging = false
    private(set) var received: UInt64 = 0

    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        setAccessibilityIdentifier("swiftal.live")
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracker { removeTrackingArea(tracker) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracker = area
    }

    func accept(_ data: Data) {
        if decoding != nil { pending = data; return }
        decoding = Task { @MainActor [weak self] in
            let image = await Task.detached(priority: .userInitiated) { LiveFrame.decode(data) }.value
            guard let self, !Task.isCancelled else { return }
            decoding = nil
            guard let image else { invalidFrame?(); return }
            pixels = CGSize(width: image.width, height: image.height)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = image
            CATransaction.commit()
            received &+= 1
            if let bytes = pending {
                pending = nil
                accept(bytes)
            }
        }
    }

    func clear() {
        decoding?.cancel()
        decoding = nil
        pending = nil
        emit = nil
        invalidFrame = nil
        layer?.contents = nil
    }

    func send(_ kind: LiveEvent.Kind, location: CGPoint, dx: Float = 0, dy: Float = 0) {
        guard pixels.width > 0, !bounds.isEmpty else { return }
        let scale = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let w = pixels.width * scale, h = pixels.height * scale
        let x = Float((location.x - bounds.midX) / w + 0.5)
        let y = Float((location.y - bounds.midY) / h + 0.5)
        if !dragging && (!(0...1).contains(x) || !(0...1).contains(y)) {
            if kind == .hover { emit?(.init(kind: .leave, x: 0, y: 0)) }
            return
        }
        if kind == .down { dragging = true }
        if kind == .up { dragging = false }
        emit?(.init(kind: kind, x: min(1, max(x, 0)), y: min(1, max(y, 0)), dx: dx, dy: dy))
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    override func mouseDown(with event: NSEvent) { send(.down, location: point(event)) }
    override func mouseDragged(with event: NSEvent) { send(.drag, location: point(event)) }
    override func mouseUp(with event: NSEvent) { send(.up, location: point(event)) }
    override func mouseMoved(with event: NSEvent) { send(.hover, location: point(event)) }
    override func mouseExited(with event: NSEvent) { emit?(.init(kind: .leave, x: 0, y: 0)) }
    override func scrollWheel(with event: NSEvent) {
        let factor: Float = event.hasPreciseScrollingDeltas ? 1 : 16
        send(.scroll, location: point(event), dx: Float(event.scrollingDeltaX) * factor,
             dy: Float(event.scrollingDeltaY) * factor)
    }
}
#endif
