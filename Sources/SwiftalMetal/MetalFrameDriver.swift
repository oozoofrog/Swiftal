#if os(macOS)
import AppKit
#else
import UIKit
#endif
import QuartzCore
import SwiftalCore
import os

/// The host creates the display link. After start, only its worker run loop
/// touches the link. The layer is used solely for background drawable acquisition.
final class MetalFrameDriver: NSObject, @unchecked Sendable {
    struct Policy: Sendable {
        let visible: Bool
        let fps: Int
    }

    private struct State {
        var policy = Policy(visible: false, fps: 0)
        var dirty = true
        var stopped = false
        var queued = false
        var loop: CFRunLoop?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let renderer: MetalBackgroundRenderer
    private let layer: CAMetalLayer
    private var link: CADisplayLink?
    // Display-link thread only. Submit the settled endpoint once before pausing.
    private var wasAnimating = false
    private var currentFPS = 0

    @MainActor
    init(view: SwiftalMetalView, renderer: MetalBackgroundRenderer, layer: CAMetalLayer) {
        self.renderer = renderer
        self.layer = layer
        super.init()
        #if os(macOS)
        link = view.displayLink(target: self, selector: #selector(tick(_:)))
        #else
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        #endif
        renderer.onDemand { [weak self] in self?.wake() }
        let thread = Thread { [self] in run() }
        thread.name = "swiftal.metal.vsync"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run() {
        guard let link else { return }
        // Keep a source installed even when a paused display link has no timers.
        let keepAlive = Port()
        RunLoop.current.add(keepAlive, forMode: .default)
        defer { keepAlive.invalidate() }
        link.isPaused = true
        link.add(to: .current, forMode: .default)
        state.withLockUnchecked { $0.loop = CFRunLoopGetCurrent() }
        reconcile()
        while !state.withLockUnchecked({ $0.stopped }) {
            autoreleasepool { _ = RunLoop.current.run(mode: .default, before: .distantFuture) }
        }
        link.invalidate()
        self.link = nil
        state.withLockUnchecked { $0.loop = nil }
    }

    func stop() {
        state.withLockUnchecked {
            $0.stopped = true
            if let loop = $0.loop {
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
                CFRunLoopWakeUp(loop)
            }
        }
    }

    func wake(_ policy: Policy? = nil) {
        state.withLockUnchecked { state in
            if let policy { state.policy = policy }
            state.dirty = true
            guard !state.stopped, !state.queued, let loop = state.loop else { return }
            state.queued = true
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                guard let self else { return }
                self.state.withLockUnchecked { $0.queued = false }
                self.reconcile()
            }
            CFRunLoopWakeUp(loop)
        }
    }

    private func reconcile() {
        guard let link else { return }
        let (policy, dirty) = state.withLockUnchecked { ($0.policy, $0.dirty) }
        let fps = dirty ? 120 : (wasAnimating || renderer.isAnimating ? policy.fps : 0)
        let active = policy.visible && fps > 0
        if active && currentFPS != fps {
            currentFPS = fps
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(15, Float(fps)),
                                                            maximum: Float(fps), preferred: Float(fps))
        }
        if link.isPaused == active { link.isPaused = !active }
    }

    @objc private func tick(_ sender: CADisplayLink) {
        let continuous = renderer.isAnimating
        // Serialize enqueue with visibility publication so a final tick cannot
        // race past a hide followed by releaseResources.
        state.withLockUnchecked { state in
            let finalFrame = wasAnimating && !continuous
            wasAnimating = continuous
            guard !state.stopped, state.policy.visible, finalFrame ||
                  state.dirty || (continuous && state.policy.fps > 0) else { return }
            SwiftalSignpost.event("VsyncTick")
            if Thread.isMainThread { renderer.recordMainThreadTick() }
            state.dirty = !renderer.render(to: layer, at: GPUMotionClock.displayTime(sender.targetTimestamp))
        }
        reconcile()
    }
}
