#if os(macOS) || os(iOS)
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Swiftal

/// One session owns one explicitly selected Swiftal surface. There is no
/// fallback to window capture, global input, app menus or first-responder keys.
@MainActor public final class PreviewLiveSession {
    #if os(macOS)
    public typealias RootView = NSView
    public typealias Controller = NSViewController
    private var selectionIsVisible: (@MainActor () -> Bool)?
    #else
    public typealias RootView = UIView
    public typealias Controller = UIViewController
    private var inactivityObservers: [NSObjectProtocol] = []
    #endif

    public enum Failure: LocalizedError {
        case selectOneView, invalidFrame
        public var errorDescription: String? {
            switch self {
            case .selectOneView: "Select one visible Swiftal view to share."
            case .invalidFrame: "The live frame is invalid or too large."
            }
        }
    }

    private let link: PreviewLiveLink
    private var active = false
    private weak var source: SwiftalHostView?
    private weak var surface: LiveSurface?
    private let input = LiveInput()
    private var watch: HostLease?
    private var failure: Failure?
    private var token: UUID?

    public init() { link = PreviewLiveLink() }
    init(loopbackOnly: Bool) { link = PreviewLiveLink(loopbackOnly: loopbackOnly) }

    #if os(macOS)
    convenience init(loopbackOnly: Bool, selectionIsVisible: @escaping @MainActor () -> Bool) {
        self.init(loopbackOnly: loopbackOnly)
        self.selectionIsVisible = selectionIsVisible
    }
    #endif

    static func isAvailable(_ host: SwiftalHostView) -> Bool {
        !host.subviews.contains(where: { $0 is HostLease })
    }

    public func share(root: RootView, onReady: @escaping PreviewLiveLink.Ready,
                      onConnect: @escaping PreviewLiveLink.Connected) async throws {
        guard !active else { throw PreviewLiveLink.Failure.busy }
        func find(_ view: RootView) -> [SwiftalHostView] {
            #if os(macOS)
            guard !view.isHidden, view.alphaValue > 0 else { return [] }
            #else
            guard !view.isHidden, view.alpha > 0 else { return [] }
            #endif
            if let host = view as? SwiftalHostView { return [host] }
            return view.subviews.flatMap { find($0) }
        }
        let hosts = find(root)
        guard hosts.count == 1, let host = hosts.first, host.window != nil, !host.bounds.isEmpty,
              Self.isAvailable(host) else { throw Failure.selectOneView }
        active = true
        failure = nil
        let id = UUID()
        token = id
        observeInactivity(id)
        defer { clear() }
        let lease = HostLease()
        host.addSubview(lease)
        watch = lease
        lease.onDetach = { [weak self] in
            Task { @MainActor in
                if self?.token == id { self?.stop() }
            }
        }
        try await link.listen(onReady: onReady, onConnect: { [weak self, weak host] in
            guard let self, let host, host.window != nil, self.token == id else { self?.stop(); return }
            self.source = host
            host.metalView.renderer.setPreviewFrameHandler { [weak self] image in
                let encoded = LiveFrame.encode(image)
                Task { @MainActor [weak self] in
                    guard let self, self.token == id, let host = self.source,
                          host.window != nil, self.isVisible(host) else { return }
                    guard let encoded else { self.failure = .invalidFrame; self.stop(); return }
                    self.link.send(encoded)
                }
            }
            onConnect()
        }, onMessage: { [weak self] data in
            guard let self, self.token == id, let view = self.source, view.window != nil,
                  self.isVisible(view),
                  let event = try? JSONDecoder().decode(LiveEvent.self, from: data) else { return }
            self.input.apply(event, to: view)
        })
        if let failure { throw failure }
    }

    public func connect(host: String, port: UInt16, key: String,
                        onConnect: @escaping @MainActor @Sendable (Controller) -> Void) async throws {
        guard !active else { throw PreviewLiveLink.Failure.busy }
        active = true
        failure = nil
        let id = UUID()
        token = id
        observeInactivity(id)
        defer { clear() }
        let controller = Controller()
        let view = LiveSurface()
        controller.view = view
        surface = view
        view.emit = { [weak self] event in
            guard let self, self.token == id, let bytes = try? JSONEncoder().encode(event) else { return }
            self.link.send(bytes)
        }
        #if os(iOS)
        view.detached = { [weak self] in
            guard self?.token == id else { return }
            self?.stop()
        }
        #endif
        view.invalidFrame = { [weak self] in self?.failure = .invalidFrame; self?.stop() }
        try await link.connect(host: host, port: port, key: key, onConnect: { onConnect(controller) },
                               onMessage: { [weak view] bytes in view?.accept(bytes) })
        if let failure { throw failure }
    }

    public func stop() {
        token = nil
        link.stop()
        detach()
    }

    private func isVisible(_ view: SwiftalHostView) -> Bool {
        #if os(macOS)
        if let selectionIsVisible { return selectionIsVisible() }
        return !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
        #else
        guard let window = view.window, window.windowScene?.activationState == .foregroundActive,
              !view.bounds.isEmpty, window.bounds.intersects(view.convert(view.bounds, to: window)) else { return false }
        var ancestor: UIView? = view
        while let current = ancestor {
            if current.isHidden || current.alpha <= 0 { return false }
            ancestor = current.superview
        }
        return true
        #endif
    }

    private func observeInactivity(_ id: UUID) {
        #if os(iOS)
        // A system network permission prompt may briefly deactivate the app
        // during setup. Always stop on background entry, even during setup.
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willResignActiveNotification] {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.token == id else { return }
                    if name == UIApplication.didEnterBackgroundNotification || self.source != nil || self.surface?.window != nil {
                        self.stop()
                    }
                }
            }
            inactivityObservers.append(observer)
        }
        #endif
    }

    private func detach() {
        #if os(iOS)
        for observer in inactivityObservers { NotificationCenter.default.removeObserver(observer) }
        inactivityObservers.removeAll()
        #endif
        watch?.onDetach = nil
        watch?.removeFromSuperview()
        watch = nil
        if let host = source {
            host.metalView.renderer.setPreviewFrameHandler(nil)
            input.cancel(host)
        }
        source = nil
        surface?.clear()
        surface = nil
    }

    private func clear() {
        token = nil
        active = false
        detach()
    }
}

#if os(iOS)
@MainActor private final class HostLease: UIView {
    var onDetach: (() -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { onDetach?() }
    }
}
#else
@MainActor private final class HostLease: NSView {
    var onDetach: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { onDetach?() }
    }
}
#endif

#if os(macOS)
@MainActor private final class LiveInput {
    private var pressed: Point2D?
    private var captured = false

    func apply(_ event: LiveEvent, to host: SwiftalHostView) {
        guard (0...1).contains(event.x), (0...1).contains(event.y),
              abs(event.dx) <= 4096, abs(event.dy) <= 4096 else { return }
        let metal = host.metalView
        let point = Point2D(x: event.x * Float(metal.bounds.width), y: event.y * Float(metal.bounds.height))
        switch event.kind {
        case .down:
            guard pressed == nil else { return }
            pressed = point
            metal.renderer.setGlassPointer(point, pressed: true)
            _ = metal.onPointerTap?(point)
            captured = metal.onPointerEvent?(.init(phase: .began, location: point)) == true
        case .drag, .up:
            guard let previous = pressed else { return }
            let end = event.kind == .up
            pressed = end ? nil : point
            metal.renderer.setGlassPointer(point, pressed: !end)
            if captured {
                _ = metal.onPointerEvent?(.init(phase: end ? .ended : .changed, location: point,
                                               delta: .init(x: point.x - previous.x, y: point.y - previous.y)))
            } else { metal.onPointerMove?(point) }
            if end { captured = false }
        case .hover, .leave:
            let hover = event.kind == .hover ? point : nil
            metal.renderer.setGlassPointer(hover)
            metal.onPointerMove?(hover)
        case .scroll:
            if metal.onScrollEvent?(.init(location: point, deltaX: event.dx, deltaY: event.dy)) != true,
               let scene = metal.renderer.submittedScene, scene.scrollOverflow > 0, scene.scrollViewport.contains(point) {
                metal.onScroll?(-event.dy)
            }
        }
    }

    func cancel(_ host: SwiftalHostView) {
        if let point = pressed, captured { _ = host.metalView.onPointerEvent?(.init(phase: .cancelled, location: point)) }
        host.metalView.renderer.setGlassPointer(nil)
        host.metalView.onPointerMove?(nil)
        captured = false
        pressed = nil
    }
}
#else
@MainActor private final class LiveInput {
    private var origin: Point2D?
    private var previous: Point2D?
    private var captured = false
    private var dragged = false

    func apply(_ event: LiveEvent, to host: SwiftalHostView) {
        guard (0...1).contains(event.x), (0...1).contains(event.y),
              abs(event.dx) <= 4096, abs(event.dy) <= 4096 else { return }
        let engine = host.engine
        let renderer = host.metalView.renderer
        let point = Point2D(x: event.x * Float(host.bounds.width), y: event.y * Float(host.bounds.height))
        switch event.kind {
        case .down:
            guard origin == nil else { return }
            origin = point
            previous = point
            dragged = false
            renderer.setGlassPointer(point, pressed: true)
            captured = engine.handlePointer(.init(phase: .began, location: point))
        case .drag, .up:
            guard let origin, let previous else { return }
            let end = event.kind == .up
            let delta = Point2D(x: point.x - previous.x, y: point.y - previous.y)
            if !end || hypot(point.x - origin.x, point.y - origin.y) > 8 { dragged = true }
            self.previous = point
            renderer.setGlassPointer(end ? nil : point, pressed: !end)
            if captured {
                _ = engine.handlePointer(.init(phase: end ? .ended : .changed, location: point, delta: delta))
            } else if end && !dragged && engine.hitRegion(at: origin)?.nodeID == engine.hitRegion(at: point)?.nodeID {
                _ = engine.handleTap(at: point)
            } else if dragged && !end {
                engine.scrollBy(deltaY: -delta.y)
            }
            if end { self.previous = nil; self.origin = nil; captured = false }
        case .scroll:
            if !engine.handleScroll(.init(location: point, deltaX: event.dx, deltaY: event.dy)) {
                engine.scrollBy(deltaY: -event.dy)
            }
        case .hover, .leave:
            let hover = event.kind == .hover ? point : nil
            renderer.setGlassPointer(hover)
            _ = engine.handleHover(at: hover)
        }
    }

    func cancel(_ host: SwiftalHostView) {
        if let previous, captured {
            _ = host.engine.handlePointer(.init(phase: .cancelled, location: previous))
        }
        host.metalView.renderer.setGlassPointer(nil)
        _ = host.engine.handleHover(at: nil)
        origin = nil
        previous = nil
        captured = false
    }
}
#endif
#endif
