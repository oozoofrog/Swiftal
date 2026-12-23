#if os(macOS) || os(iOS)
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CryptoKit
import Network
import Swiftal
import os

/// One session owns one explicitly selected Swiftal surface. There is no
/// fallback to window capture, global input, app menus or first-responder keys.
///
/// Defaults to `.automatic`, which negotiates zero-copy `IOSurface` + hardware
/// VideoToolbox HEVC over QUIC (with debounced lossless LZFSE idle settle).
/// On TCP-only relays or fallbacks, it upgrades to `.tcpVideo` (hardware HEVC +
/// lossless idle settle over authenticated TCP) when supported by both peers,
/// and falls back to `.tcpLossless` for legacy peers.
@MainActor public final class PreviewLiveSession {
    public enum Transport: Sendable, Equatable {
        /// Automatically uses QUIC + hardware VideoToolbox (`IOSurface`) with
        /// lossless idle settle, upgrading TCP fallbacks/relays to `.tcpVideo`
        /// and falling back to `.tcpLossless` for legacy peers.
        case automatic
        /// Requires QUIC + hardware VideoToolbox (`IOSurface`) with lossless idle settle.
        case quicVideo
        /// Uses authenticated TCP + hardware VideoToolbox (`IOSurface`) with
        /// lossless idle settle (useful for TCP-only relays).
        case tcpVideo
        /// Uses the legacy TCP + LZFSE lossless transport.
        case tcpLossless
    }

    private static let tcpVideoCapability = Data(#"{"cap":"hevc1"}"#.utf8)

    #if os(macOS)
    public typealias RootView = NSView
    public typealias Controller = NSViewController
    private var selectionIsVisible: (@MainActor () -> Bool)?
    #else
    public typealias RootView = UIView
    public typealias Controller = UIViewController
    private var inactivityObservers: [NotificationCenter.ObservationToken] = []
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

    private let preferredTransport: Transport
    private let loopbackOnly: Bool
    private let tcpLink: PreviewLiveLink
    private var quicLink: PreviewQUICLink?
    private var senderPipeline: LiveVideoSenderPipeline?
    private let sourceVisibleBox = OSAllocatedUnfairLock(initialState: false)
    private var visibilityTask: Task<Void, Never>?
    private var tcpFallbackTask: Task<Void, Never>?
    private var active = false
    private weak var source: SwiftalHostView?
    private weak var surface: LiveSurface?
    private let input = LiveInput()
    private var watch: HostLease?
    private var failure: Failure?
    private var token: UUID?
    public private(set) var activeTransport: Transport?
    /// Receives the port of the QUIC listener before the TCP listener binds the same number.
    package var willBindTCP: (@MainActor (UInt16) -> Void)?

    public convenience init() {
        self.init(transport: .automatic)
    }

    public init(transport: Transport) {
        self.preferredTransport = transport
        self.loopbackOnly = false
        self.tcpLink = PreviewLiveLink()
    }

    package init(loopbackOnly: Bool, transport: Transport = .automatic) {
        self.preferredTransport = transport
        self.loopbackOnly = loopbackOnly
        self.tcpLink = PreviewLiveLink(loopbackOnly: loopbackOnly)
    }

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
        activeTransport = nil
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

        switch preferredTransport {
        case .tcpLossless:
            try await shareTCPOnly(host: host, id: id, onReady: onReady, onConnect: onConnect)
        case .tcpVideo:
            try await shareTCPVideoOnly(host: host, id: id, onReady: onReady, onConnect: onConnect)
        case .quicVideo:
            try await shareQUICOnly(host: host, id: id, onReady: onReady, onConnect: onConnect)
        case .automatic:
            try await shareDualStack(host: host, id: id, onReady: onReady, onConnect: onConnect)
        }
        if let failure { throw failure }
    }

    // MARK: - Host Transport Modes

    private func shareTCPOnly(
        host: SwiftalHostView,
        id: UUID,
        onReady: @escaping PreviewLiveLink.Ready,
        onConnect: @escaping PreviewLiveLink.Connected
    ) async throws {
        try await tcpLink.listen(
            loopbackOnly: loopbackOnly,
            onReady: onReady,
            onConnect: { [weak self, weak host] in
                guard let self, let host, host.window != nil, self.token == id else { self?.stop(); return }
                self.activeTransport = .tcpLossless
                self.startTCPPublisher(host: host, id: id)
                onConnect()
            },
            onMessage: { [weak self] data in
                self?.handleIncomingEventData(data, id: id)
            }
        )
    }

    private func shareTCPVideoOnly(
        host: SwiftalHostView,
        id: UUID,
        onReady: @escaping PreviewLiveLink.Ready,
        onConnect: @escaping PreviewLiveLink.Connected
    ) async throws {
        try await tcpLink.listen(
            loopbackOnly: loopbackOnly,
            onReady: onReady,
            onConnect: { [weak self, weak host] in
                guard let self, let host, host.window != nil, self.token == id else { self?.stop(); return }
                self.startTCPVideoPublisher(host: host, id: id)
                onConnect()
            },
            onMessage: { [weak self] data in
                self?.handleIncomingEventData(data, id: id)
            }
        )
    }

    private func shareQUICOnly(
        host: SwiftalHostView,
        id: UUID,
        onReady: @escaping PreviewLiveLink.Ready,
        onConnect: @escaping PreviewLiveLink.Connected
    ) async throws {
        let quic = PreviewQUICLink(loopbackOnly: loopbackOnly, mode: .perGOP)
        quicLink = quic
        try await quic.listen(
            onReady: onReady,
            onConnect: { [weak self, weak host] in
                guard let self, let host, host.window != nil, self.token == id else { self?.stop(); return }
                self.activeTransport = .quicVideo
                self.startQUICPublisher(host: host, id: id, quic: quic)
                onConnect()
            },
            onEvent: { [weak self] data in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleIncomingEventData(data, id: id)
                    }
                }
            }
        )
    }

    @MainActor
    private final class DualStackState {
        var winner: Transport?
        var announced = false
        var quicTask: Task<Result<Void, any Error>, Never>?
        var tcpTask: Task<Result<Void, any Error>, Never>?
        var quicFinished = false
        var tcpFinished = false
        var quicResult: Result<Void, any Error>?
        var tcpResult: Result<Void, any Error>?
        var resolved = false
        var waiter: CheckedContinuation<Result<Void, any Error>, Never>?

        func settle(_ result: Result<Void, any Error>) {
            guard !resolved else { return }
            resolved = true
            waiter?.resume(returning: result)
            waiter = nil
        }

        func checkCompletion() {
            if let winner {
                if winner == .quicVideo, let quicResult { settle(quicResult) }
                if winner == .tcpLossless, let tcpResult { settle(tcpResult) }
            } else if quicFinished && (tcpTask == nil || tcpFinished) {
                settle(quicResult ?? tcpResult ?? .success(()))
            }
        }

        func cancelAll() {
            quicTask?.cancel()
            tcpTask?.cancel()
        }
    }

    /// Both listeners use one port number. The system chooses it for UDP only, so another socket can hold it for TCP.
    private func shareDualStack(
        host: SwiftalHostView,
        id: UUID,
        onReady: @escaping PreviewLiveLink.Ready,
        onConnect: @escaping PreviewLiveLink.Connected
    ) async throws {
        for _ in 0..<7 {
            do {
                return try await shareDualStackOnce(host: host, id: id, onReady: onReady, onConnect: onConnect)
            } catch NWError.posix(.EADDRINUSE) {
                guard token == id else { return }
            }
        }
        try await shareDualStackOnce(host: host, id: id, onReady: onReady, onConnect: onConnect)
    }

    /// Throws `EADDRINUSE` before `onReady` if the TCP listener cannot use the port of the QUIC listener.
    private func shareDualStackOnce(
        host: SwiftalHostView,
        id: UUID,
        onReady: @escaping PreviewLiveLink.Ready,
        onConnect: @escaping PreviewLiveLink.Connected
    ) async throws {
        let secret = SymmetricKey(size: .bits256)
        let quic = PreviewQUICLink(loopbackOnly: loopbackOnly, mode: .perGOP)
        quicLink = quic
        let dual = DualStackState()

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { [weak self, weak host] (cont: CheckedContinuation<Result<Void, any Error>, Never>) in
                dual.waiter = cont
                guard let self, let host else {
                    dual.settle(.success(()))
                    return
                }
                dual.quicTask = Task { @MainActor [weak self, weak host] in
                    guard let self, let host else { return .success(()) }
                    let result: Result<Void, any Error>
                    do {
                        try await quic.listen(
                            secret: secret,
                            onReady: { [weak self, weak host] port, key in
                                guard let self, let host, self.token == id, !dual.announced else { return }
                                let (tcpReadyStream, tcpReadyWriter) = AsyncStream<Void>.makeStream()
                                var tcpReadySignaled = false
                                let signalTCPReady: @MainActor @Sendable () -> Void = {
                                    guard !tcpReadySignaled else { return }
                                    tcpReadySignaled = true
                                    tcpReadyWriter.yield(())
                                    tcpReadyWriter.finish()
                                }
                                dual.tcpTask = Task { @MainActor [weak self, weak host] in
                                    guard let self, let host else {
                                        signalTCPReady()
                                        dual.tcpFinished = true
                                        dual.checkCompletion()
                                        return .success(())
                                    }
                                    let tResult: Result<Void, any Error>
                                    do {
                                        self.willBindTCP?(port)
                                        try await self.tcpLink.listen(
                                            loopbackOnly: self.loopbackOnly,
                                            port: port,
                                            secret: secret,
                                            onReady: { _, _ in signalTCPReady() },
                                            onPeerAttempt: { [weak self] in
                                                guard let self, self.token == id, dual.winner == nil else { return }
                                                dual.winner = .tcpLossless
                                                self.activeTransport = .tcpLossless
                                                quic.stop()
                                            },
                                            onConnect: { [weak self, weak host] in
                                                guard let self, let host, host.window != nil, self.token == id, dual.winner == .tcpLossless else {
                                                    self?.stop()
                                                    return
                                                }
                                                self.source = host
                                                self.activeTransport = .tcpLossless
                                                self.tcpFallbackTask?.cancel()
                                                self.tcpFallbackTask = Task { @MainActor [weak self, weak host] in
                                                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                                                    guard let self, let host, host.window != nil,
                                                          self.token == id, self.activeTransport == .tcpLossless,
                                                          self.senderPipeline == nil else { return }
                                                    self.startTCPPublisher(host: host, id: id)
                                                }
                                                onConnect()
                                            },
                                            onMessage: { [weak self] data in
                                                self?.handleIncomingEventData(data, id: id)
                                            }
                                        )
                                        tResult = .success(())
                                    } catch {
                                        tResult = .failure(error)
                                        if !dual.announced, case NWError.posix(.EADDRINUSE) = error { dual.settle(tResult) }
                                    }
                                    signalTCPReady()
                                    dual.tcpFinished = true
                                    dual.tcpResult = tResult
                                    dual.checkCompletion()
                                    return tResult
                                }
                                // Wait briefly for the sibling TCP listener to bind so legacy TCP peers
                                // connecting immediately upon `onReady` never see ECONNREFUSED.
                                Task { @MainActor [weak self] in
                                    let fallback = Task {
                                        try? await Task.sleep(for: .milliseconds(250))
                                        signalTCPReady()
                                    }
                                    var iter = tcpReadyStream.makeAsyncIterator()
                                    _ = await iter.next()
                                    fallback.cancel()
                                    guard let self, self.token == id, !dual.announced, !dual.resolved else { return }
                                    dual.announced = true
                                    onReady(port, key)
                                }
                            },
                            onPeerAttempt: { [weak self] in
                                DispatchQueue.main.async { [weak self] in
                                    MainActor.assumeIsolated {
                                        guard let self, self.token == id, dual.winner == nil else { return }
                                        dual.winner = .quicVideo
                                        self.activeTransport = .quicVideo
                                        self.tcpLink.stop()
                                    }
                                }
                            },
                            onConnect: { [weak self, weak host] in
                                guard let self, let host, host.window != nil, self.token == id, dual.winner == .quicVideo else {
                                    self?.stop()
                                    return
                                }
                                self.startQUICPublisher(host: host, id: id, quic: quic)
                                onConnect()
                            },
                            onEvent: { [weak self] data in
                                DispatchQueue.main.async { [weak self] in
                                    MainActor.assumeIsolated {
                                        self?.handleIncomingEventData(data, id: id)
                                    }
                                }
                            }
                        )
                        result = .success(())
                    } catch {
                        result = .failure(error)
                    }
                    dual.quicFinished = true
                    dual.quicResult = result
                    dual.checkCompletion()
                    return result
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
                dual.cancelAll()
                dual.settle(.failure(CancellationError()))
            }
        }

        quic.stop()
        tcpLink.stop()
        dual.cancelAll()
        try outcome.get()
    }

    private func startTCPPublisher(host: SwiftalHostView, id: UUID) {
        source = host
        host.metalView.renderer.setPreviewFrameHandler { [weak self] image in
            let encoded = LiveFrame.encode(image)
            Task { @MainActor [weak self] in
                guard let self, self.token == id, let host = self.source,
                      host.window != nil, self.isVisible(host) else { return }
                guard let encoded else { self.failure = .invalidFrame; self.stop(); return }
                self.tcpLink.send(encoded)
            }
        }
    }

    private func startVideoPublisher(
        host: SwiftalHostView,
        id: UUID,
        onVideoFrame: @escaping LiveVideoSenderPipeline.VideoHandler,
        onSettleFrame: @escaping LiveVideoSenderPipeline.SettleHandler
    ) {
        source = host
        host.metalView.renderer.setPreviewFrameHandler(nil)
        let initiallyVisible = isVisible(host)
        let visibleBox = sourceVisibleBox
        visibleBox.withLock { $0 = initiallyVisible }

        let pipeline = LiveVideoSenderPipeline(
            codec: .hevc,
            maxFPS: 60,
            keyFrameInterval: 120,
            maxInFlight: 2,
            settleDelay: 0.150,
            enableLosslessSettle: true,
            onVideoFrame: onVideoFrame,
            onSettleFrame: onSettleFrame
        )
        senderPipeline = pipeline

        // Pause frame submission on transient occlusion without dropping the session,
        // matching `startTCPPublisher`. Window detach ends the session.
        visibilityTask?.cancel()
        visibilityTask = Task { @MainActor [weak self, weak host] in
            while !Task.isCancelled {
                guard let self, self.token == id, let host else { return }
                if host.window == nil {
                    self.stop()
                    return
                }
                let visible = self.isVisible(host)
                visibleBox.withLock { $0 = visible }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }

        host.metalView.renderer.setPreviewPixelBufferHandler(maxFPS: 60, inFlightLimit: 2) { [weak pipeline] surface in
            guard visibleBox.withLock({ $0 }) else { return }
            pipeline?.submit(surface)
        }
    }

    private func startQUICPublisher(host: SwiftalHostView, id: UUID, quic: PreviewQUICLink) {
        startVideoPublisher(
            host: host,
            id: id,
            onVideoFrame: { [weak quic] packet, isKeyframe in
                quic?.sendFrame(packet, isKeyframe: isKeyframe)
            },
            onSettleFrame: { [weak quic] packet in
                quic?.sendAuxiliaryFrame(packet)
            }
        )
    }

    private func startTCPVideoPublisher(host: SwiftalHostView, id: UUID) {
        tcpFallbackTask?.cancel()
        tcpFallbackTask = nil
        activeTransport = .tcpVideo
        startVideoPublisher(
            host: host,
            id: id,
            onVideoFrame: { [weak self] packet, isKeyframe in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.token == id else { return }
                        self.tcpLink.sendVideoFrame(packet, isKeyframe: isKeyframe) { [weak self] in
                            self?.senderPipeline?.requestKeyframe()
                        }
                    }
                }
            },
            onSettleFrame: { [weak self] packet in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.token == id else { return }
                        self.tcpLink.sendAuxiliaryFrame(packet)
                    }
                }
            }
        )
    }

    private func handleIncomingEventData(_ data: Data, id: UUID) {
        guard token == id, let view = source, view.window != nil else { return }
        if data == Self.tcpVideoCapability,
           preferredTransport == .automatic,
           activeTransport == .tcpLossless,
           senderPipeline == nil {
            tcpFallbackTask?.cancel()
            tcpFallbackTask = nil
            startTCPVideoPublisher(host: view, id: id)
            return
        }
        guard isVisible(view),
              let event = try? JSONDecoder().decode(LiveEvent.self, from: data) else { return }
        input.apply(event, to: view)
    }

    // MARK: - Viewer Connect

    public func connect(host: String, port: UInt16, key: String,
                        onConnect: @escaping @MainActor @Sendable (Controller) -> Void) async throws {
        guard !active else { throw PreviewLiveLink.Failure.busy }
        active = true
        failure = nil
        activeTransport = nil
        let id = UUID()
        token = id
        observeInactivity(id)
        defer { clear() }
        let controller = Controller()
        let view = LiveSurface()
        controller.view = view
        surface = view
        let receiver = view.prepareReceiver()
        view.emit = { [weak self] event in
            guard let self, self.token == id, let bytes = try? JSONEncoder().encode(event) else { return }
            if self.activeTransport == .quicVideo {
                self.quicLink?.send(bytes)
            } else {
                self.tcpLink.send(bytes)
            }
        }
        #if os(iOS)
        view.detached = { [weak self] in
            guard self?.token == id else { return }
            self?.stop()
        }
        #endif
        view.invalidFrame = { [weak self] in self?.failure = .invalidFrame; self?.stop() }

        switch preferredTransport {
        case .tcpLossless:
            try await tcpLink.connect(
                host: host, port: port, key: key,
                onConnect: { [weak self] in
                    guard let self, self.token == id else { return }
                    self.activeTransport = .tcpLossless
                    onConnect(controller)
                },
                onMessage: { bytes in receiver.accept(bytes) }
            )

        case .tcpVideo:
            try await tcpLink.connect(
                host: host, port: port, key: key,
                onConnect: { [weak self] in
                    guard let self, self.token == id else { return }
                    self.activeTransport = .tcpVideo
                    self.tcpLink.send(Self.tcpVideoCapability)
                    onConnect(controller)
                },
                onMessage: { bytes in receiver.accept(bytes) }
            )

        case .quicVideo:
            let quic = PreviewQUICLink(loopbackOnly: loopbackOnly, mode: .perGOP)
            quicLink = quic
            try await quic.connect(
                host: host, port: port, key: key,
                onConnect: { [weak self] in
                    guard let self, self.token == id else { return }
                    self.activeTransport = .quicVideo
                    onConnect(controller)
                },
                onFrame: { bytes in receiver.accept(bytes) }
            )

        case .automatic:
            let quic = PreviewQUICLink(loopbackOnly: loopbackOnly, mode: .perGOP)
            quicLink = quic
            var fallbackToTCP = false
            do {
                try await quic.connect(
                    host: host, port: port, key: key,
                    connectTimeout: .milliseconds(600),
                    fastFailOnRefused: true,
                    onConnect: { [weak self] in
                        guard let self, self.token == id else { return }
                        self.activeTransport = .quicVideo
                        onConnect(controller)
                    },
                    onFrame: { bytes in receiver.accept(bytes) }
                )
            } catch PreviewQUICLink.ConnectFailure.transportUnavailable {
                if token == id && !Task.isCancelled {
                    fallbackToTCP = true
                } else {
                    throw PreviewLiveLink.Failure.timedOut
                }
            }
            quicLink = nil
            if fallbackToTCP {
                try await tcpLink.connect(
                    host: host, port: port, key: key,
                    onConnect: { [weak self] in
                        guard let self, self.token == id else { return }
                        self.activeTransport = .tcpLossless
                        self.tcpLink.send(Self.tcpVideoCapability)
                        onConnect(controller)
                    },
                    onMessage: { [weak self] bytes in
                        if let first = bytes.first,
                           first == LiveMediaEnvelope.videoTag || first == LiveMediaEnvelope.settleTag {
                            self?.activeTransport = .tcpVideo
                        }
                        receiver.accept(bytes)
                    }
                )
            }
        }
        if let failure { throw failure }
    }

    public func stop() {
        token = nil
        quicLink?.stop()
        tcpLink.stop()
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
        inactivityObservers = [
            center.addObserver(of: UIApplication.shared, for: .didEnterBackground) { [weak self] _ in
                guard let self, self.token == id else { return }
                self.stop()
            },
            center.addObserver(of: UIApplication.shared, for: .willResignActive) { [weak self] _ in
                guard let self, self.token == id, self.source != nil || self.surface?.window != nil else { return }
                self.stop()
            }
        ]
        #endif
    }

    private func detach() {
        #if os(iOS)
        for observer in inactivityObservers { NotificationCenter.default.removeObserver(observer) }
        inactivityObservers.removeAll()
        #endif
        sourceVisibleBox.withLock { $0 = false }
        tcpFallbackTask?.cancel()
        tcpFallbackTask = nil
        visibilityTask?.cancel()
        visibilityTask = nil
        senderPipeline?.cancel()
        senderPipeline = nil
        watch?.onDetach = nil
        watch?.removeFromSuperview()
        watch = nil
        if let host = source {
            host.metalView.renderer.setPreviewFrameHandler(nil)
            host.metalView.renderer.setPreviewPixelBufferHandler(nil)
            input.cancel(host)
        }
        source = nil
        surface?.clear()
        surface = nil
        quicLink = nil
        activeTransport = nil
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
