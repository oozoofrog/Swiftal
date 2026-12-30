#if os(macOS) || os(iOS) || os(tvOS) || os(visionOS)
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import QuartzCore
import Swiftal

/// Schedule simulation time from the display containing this window. Swiftal
/// presents the resulting scene on its own Metal render thread.
@MainActor
final class PlaybackLink: NSObject {
    private let model: Expedition
    private var link: CADisplayLink?
    private var subscription: SignalSubscription?
    private var visible = false
    private var rate = 0

    init(model: Expedition) {
        self.model = model
        super.init()
    }

    #if os(macOS)
    func start(in window: NSWindow) {
        install(window.displayLink(target: self, selector: #selector(frame(_:))))
    }
    #else
    func start() {
        install(CADisplayLink(target: self, selector: #selector(frame(_:))))
    }
    #endif

    private func install(_ link: CADisplayLink) {
        stop()
        self.link = link
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        subscription = model.state.subscribe { [weak self] _ in
            Task { @MainActor [weak self] in self?.synchronize() }
        }
        synchronize()
    }

    func stop() {
        subscription?.cancel()
        subscription = nil
        link?.invalidate()
        link = nil
        model.resetClock()
        rate = 0
    }

    func setVisible(_ visible: Bool) {
        self.visible = visible
        synchronize()
    }

    private func synchronize() {
        guard let link else { return }
        let state = model.state.peek()
        let fps = visible && state.playing ? (state.continuous ? state.fps : 15) : 0
        guard rate != fps else { return }
        if rate == 0 || fps == 0 { model.resetClock() }
        rate = fps
        if fps > 0 {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: Float(fps),
                                                            preferred: Float(fps))
        }
        link.isPaused = fps == 0
    }

    @objc private func frame(_ sender: CADisplayLink) {
        model.pulse(now: sender.targetTimestamp)
    }
}
#endif
