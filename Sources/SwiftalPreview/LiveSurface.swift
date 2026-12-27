#if os(macOS)
import AppKit
import CoreVideo
import IOSurface

/// The receiver displays only its peer's pixel buffer (`IOSurface` for hardware HEVC
/// frames or `CGImage` for lossless settle / legacy LZFSE frames). Letterboxing never
/// becomes a click target. No NSEvent crosses the wire in either direction.
@MainActor package final class LiveSurface: NSView {
    var emit: ((LiveEvent) -> Void)?
    var invalidFrame: (() -> Void)?
    private var tracker: NSTrackingArea?
    private var currentPixelBuffer: CVPixelBuffer?
    private var pixels: CGSize = .zero
    private var dragging = false
    private var alive = true
    private lazy var feed = LiveFeed(show: { [weak self] in self?.show($0) },
                                     onInvalidFrame: { [weak self] in self?.invalidFrame?() })
    package private(set) var received: UInt64 = 0
    package private(set) var settled: UInt64 = 0

    package override var isFlipped: Bool { true }
    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        setAccessibilityIdentifier("swiftal.live")
    }
    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    private func show(_ update: LiveFeed.Update) {
        guard alive else { return }
        let contents: Any
        switch update {
        case .frame(let frame):
            guard let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() else { return }
            currentPixelBuffer = frame.pixelBuffer
            pixels = CGSize(width: frame.width, height: frame.height)
            contents = surface
        case .image(let image, let isSettled):
            currentPixelBuffer = nil
            pixels = CGSize(width: image.width, height: image.height)
            contents = image
            if isSettled { settled &+= 1 }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = contents
        CATransaction.commit()
        received &+= 1
    }

    /// Takes packets on any thread.
    func prepareReceiver() -> LiveMediaReceiver {
        alive = true
        return feed.receiver
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracker { removeTrackingArea(tracker) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracker = area
    }

    func clear() {
        alive = false
        feed.stop()
        currentPixelBuffer = nil
        emit = nil
        invalidFrame = nil
        layer?.contents = nil
    }

    package func send(_ kind: LiveEvent.Kind, location: CGPoint, dx: Float = 0, dy: Float = 0) {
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
    package override func mouseDown(with event: NSEvent) { send(.down, location: point(event)) }
    package override func mouseDragged(with event: NSEvent) { send(.drag, location: point(event)) }
    package override func mouseUp(with event: NSEvent) { send(.up, location: point(event)) }
    package override func mouseMoved(with event: NSEvent) { send(.hover, location: point(event)) }
    package override func mouseExited(with event: NSEvent) { emit?(.init(kind: .leave, x: 0, y: 0)) }
    package override func scrollWheel(with event: NSEvent) {
        let factor: Float = event.hasPreciseScrollingDeltas ? 1 : 16
        send(.scroll, location: point(event), dx: Float(event.scrollingDeltaX) * factor,
             dy: Float(event.scrollingDeltaY) * factor)
    }
}
#endif
