#if os(macOS)
import AppKit
import CoreVideo
import IOSurface
import os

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
    private let alive = OSAllocatedUnfairLock(initialState: true)
    private lazy var mediaReceiver: LiveMediaReceiver = makeReceiver()
    package private(set) var received: UInt64 = 0
    package private(set) var settled: UInt64 = 0

    /// Thread-safe handle allowing `PreviewQUICLink` to deliver packets directly off its network queue.
    nonisolated var packetReceiver: LiveMediaReceiver {
        MainActor.assumeIsolated { mediaReceiver }
    }

    package override var isFlipped: Bool { true }
    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        setAccessibilityIdentifier("swiftal.live")
    }
    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    private func makeReceiver() -> LiveMediaReceiver {
        LiveMediaReceiver(
            onPixelBuffer: { [weak self] frame, _ in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.alive.withLock({ $0 }) else { return }
                        guard let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() else { return }
                        self.currentPixelBuffer = frame.pixelBuffer
                        self.pixels = CGSize(width: frame.width, height: frame.height)
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.layer?.contents = surface
                        CATransaction.commit()
                        self.received &+= 1
                    }
                }
            },
            onImage: { [weak self] image, isSettle in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.alive.withLock({ $0 }) else { return }
                        self.currentPixelBuffer = nil
                        self.pixels = CGSize(width: image.width, height: image.height)
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.layer?.contents = image
                        CATransaction.commit()
                        self.received &+= 1
                        if isSettle { self.settled &+= 1 }
                    }
                }
            },
            onInvalidFrame: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.alive.withLock({ $0 }) else { return }
                        self.invalidFrame?()
                    }
                }
            }
        )
    }

    func prepareReceiver() -> LiveMediaReceiver {
        alive.withLock { $0 = true }
        return mediaReceiver
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracker { removeTrackingArea(tracker) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracker = area
    }

    func accept(_ data: Data) {
        mediaReceiver.accept(data)
    }

    func clear() {
        alive.withLock { $0 = false }
        mediaReceiver.clear()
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
