#if os(iOS)
import CoreVideo
import IOSurface
import UIKit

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
    private var alive = true
    private lazy var feed = LiveFeed(show: { [weak self] in self?.show($0) },
                                     onInvalidFrame: { [weak self] in self?.invalidFrame?() })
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

    private func show(_ update: LiveFeed.Update) {
        guard alive else { return }
        let contents: Any, size: CGSize
        switch update {
        case .frame(let frame):
            guard let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() else { return }
            currentPixelBuffer = frame.pixelBuffer
            size = CGSize(width: frame.width, height: frame.height)
            contents = surface
        case .image(let image, let isSettled):
            currentPixelBuffer = nil
            size = CGSize(width: image.width, height: image.height)
            contents = image
            if isSettled { settled &+= 1 }
        }
        if size != pixels {
            cancelTouch()
            pixels = size
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = contents
        CATransaction.commit()
        received &+= 1
    }

    /// Takes packets on any thread.
    func prepareReceiver() -> LiveMediaReceiver {
        alive = true
        return feed.receiver
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelTouch(); detached?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastBounds { cancelTouch(); lastBounds = bounds }
    }

    func clear() {
        alive = false
        feed.stop()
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
