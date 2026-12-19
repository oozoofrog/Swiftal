#if os(iOS)
import CoreVideo
import IOSurface
import UIKit
import os

/// A single aspect-fit image (`IOSurface` for hardware HEVC frames or `CGImage` for
/// lossless settle / legacy LZFSE frames) and one local touch. No synthetic UITouch is
/// dispatched. The viewer emits only normalized events for the selected view.
@MainActor final class LiveSurface: UIView {
    var emit: ((LiveEvent) -> Void)?
    var invalidFrame: (() -> Void)?
    var detached: (() -> Void)?
    private weak var finger: UITouch?
    private var gesture: LiveTouch?
    private var currentPixelBuffer: CVPixelBuffer?
    private var pixels: CGSize = .zero
    private var lastBounds: CGRect = .zero
    private let alive = OSAllocatedUnfairLock(initialState: true)
    private lazy var mediaReceiver: LiveMediaReceiver = makeReceiver()
    private(set) var received: UInt64 = 0
    private(set) var settled: UInt64 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .black
        contentMode = .scaleAspectFit
        layer.contentsGravity = .resizeAspect
        accessibilityIdentifier = "swiftal.live"
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func makeReceiver() -> LiveMediaReceiver {
        LiveMediaReceiver(
            onPixelBuffer: { [weak self] frame, _ in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.alive.withLock({ $0 }) else { return }
                        guard let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() else { return }
                        let size = CGSize(width: frame.width, height: frame.height)
                        if size != self.pixels { self.cancelTouch(); self.pixels = size }
                        self.currentPixelBuffer = frame.pixelBuffer
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.layer.contents = surface
                        CATransaction.commit()
                        self.received &+= 1
                    }
                }
            },
            onImage: { [weak self] image, isSettle in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.alive.withLock({ $0 }) else { return }
                        let size = CGSize(width: image.width, height: image.height)
                        if size != self.pixels { self.cancelTouch(); self.pixels = size }
                        self.currentPixelBuffer = nil
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.layer.contents = image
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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelTouch(); detached?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastBounds { cancelTouch(); lastBounds = bounds }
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
        detached = nil
        cancelTouch()
        pixels = .zero
        layer.contents = nil
    }

    private func cancelTouch() {
        let events = gesture?.cancel() ?? []
        gesture = nil
        finger = nil
        for event in events { emit?(event) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard finger == nil, touches.count == 1, let touch = touches.first,
              event?.touches(for: self)?.count == 1 else { cancelTouch(); return }
        gesture = LiveTouch(at: touch.location(in: self), time: touch.timestamp, pixels: pixels, bounds: bounds)
        if gesture != nil { finger = touch }
    }

    private func update(_ touches: Set<UITouch>, end: Bool) {
        guard let finger, touches.contains(finger) else { return }
        let events = gesture?.move(to: finger.location(in: self), time: finger.timestamp, end: end) ?? []
        if gesture?.ended == true { gesture = nil; self.finger = nil }
        for event in events { emit?(event) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, end: false) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, end: true) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelTouch() }
}
#endif
