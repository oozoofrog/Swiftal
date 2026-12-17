#if os(iOS)
import UIKit

/// A single aspect-fit image and one local touch. No synthetic UITouch is
/// dispatched. The viewer emits only normalized events for the selected view.
@MainActor final class LiveSurface: UIView {
    var emit: ((LiveEvent) -> Void)?
    var invalidFrame: (() -> Void)?
    var detached: (() -> Void)?
    private weak var finger: UITouch?
    private var gesture: LiveTouch?
    private var pending: Data?
    private var decoding: Task<Void, Never>?
    private var pixels: CGSize = .zero
    private var lastBounds: CGRect = .zero
    private(set) var received: UInt64 = 0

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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelTouch(); detached?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastBounds { cancelTouch(); lastBounds = bounds }
    }

    func accept(_ data: Data) {
        if decoding != nil { pending = data; return }
        decoding = Task { @MainActor [weak self] in
            let image = await Task.detached(priority: .userInitiated) { LiveFrame.decode(data) }.value
            guard let self, !Task.isCancelled else { return }
            decoding = nil
            guard let image else { invalidFrame?(); return }
            let size = CGSize(width: image.width, height: image.height)
            if size != pixels { cancelTouch(); pixels = size }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = image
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
