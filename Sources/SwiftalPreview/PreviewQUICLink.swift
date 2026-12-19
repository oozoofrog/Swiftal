#if os(macOS) || os(iOS)
import CryptoKit
import Foundation
import Network
import Security
import os

/// QUIC transport for `PreviewLiveSession` (`.automatic` and `.quicVideo`).
///
/// Key differences from `PreviewLiveLink` (TCP):
/// - Runs all Network.framework I/O and framing on a dedicated `.userInteractive` queue (off `@MainActor`).
/// - Uses `NWProtocolQUIC` + `NWMultiplexGroup` to separate channels:
///   - 1 reliable bidirectional Control Stream (channel-bound mutual HMAC auth + ordered `LiveEvent`s)
///   - Unidirectional video streams supporting `.perFrame` and `.perGOP` reuse (default `.perGOP` in
///     `PreviewLiveSession`), plus independent one-shot auxiliary streams for lossless idle settle frames
/// - Uses an ephemeral in-memory P-256 TLS 1.3 identity (zero Keychain writes) bound into the
///   invitation key's HMAC transcript, eliminating double application-layer encryption.
package final class PreviewQUICLink: @unchecked Sendable {
    package typealias Ready = @MainActor @Sendable (UInt16, String) -> Void
    package typealias Connected = @MainActor @Sendable () -> Void
    package typealias Message = @Sendable (Data) -> Void

    package enum FrameStreamMode: Sendable {
        case perFrame
        case perGOP
    }

    package enum ConnectFailure: LocalizedError, Equatable {
        case transportUnavailable
        package var errorDescription: String? {
            "QUIC transport is unavailable for this endpoint."
        }
    }

    package static let maximumFrameBytes = PreviewLiveLink.maximumFrameBytes
    package static let maximumEventBytes = PreviewLiveLink.maximumEventBytes
    private static let alpn = "swiftal-live-q1"
    private static let gopMagic: UInt32 = 0x474F5031 // "GOP1"
    private static let auxMagic: UInt32 = 0x41555831 // "AUX1"

    private let loopbackOnly: Bool
    private let mode: FrameStreamMode
    private let state = OSAllocatedUnfairLock<Session?>(initialState: nil)

    package init(loopbackOnly: Bool = false, mode: FrameStreamMode = .perFrame) {
        self.loopbackOnly = loopbackOnly
        self.mode = mode
    }

    package func listen(
        waiting: Duration = .seconds(120),
        lifetime: Duration = .seconds(900),
        secret: SymmetricKey? = nil,
        onReady: @escaping Ready,
        onPeerAttempt: (@Sendable () -> Void)? = nil,
        onConnect: @escaping Connected,
        onEvent: @escaping Message
    ) async throws {
        try Task.checkCancellation()
        let key = secret ?? SymmetricKey(size: .bits256)
        let identity = try EphemeralQUICIdentity.generate()
        let parameters = makeQUICParameters(isServer: true, identity: identity, loopbackOnly: loopbackOnly)
        let listener = try NWListener(using: parameters)
        listener.newConnectionLimit = 1

        let session = Session(
            isHost: true,
            mode: mode,
            secret: key,
            localCertHash: identity.certSHA256,
            lifetime: lifetime,
            fastFailOnRefused: false,
            onPeerAttempt: onPeerAttempt,
            onConnect: onConnect,
            onMessage: onEvent
        )
        let acquired = state.withLock { current -> Bool in
            guard current == nil else { return false }
            current = session
            return true
        }
        guard acquired else {
            listener.cancel()
            throw PreviewLiveLink.Failure.busy
        }
        defer { state.withLock { if $0 === session { $0 = nil } } }

        try await session.run(timeout: waiting) {
            session.startListening(listener, ready: onReady)
        }
    }

    package func connect(
        host: String,
        port: UInt16,
        key: String,
        lifetime: Duration = .seconds(900),
        connectTimeout: Duration = .seconds(15),
        fastFailOnRefused: Bool = false,
        onConnect: @escaping Connected,
        onFrame: @escaping Message
    ) async throws {
        try Task.checkCancellation()
        var address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("["), address.hasSuffix("]") {
            address = String(address.dropFirst().dropLast())
        }
        guard !address.isEmpty, !address.utf8.contains(0), port != 0,
              let nwPort = NWEndpoint.Port(rawValue: port)
        else { throw PreviewTransfer.Failure.invalidEndpoint }

        let secret = try PreviewTransfer.decode(key)
        let peerCertHash = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let parameters = makeQUICParameters(
            isServer: false,
            identity: nil,
            loopbackOnly: loopbackOnly,
            capturePeerCertHash: peerCertHash
        )
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: nwPort)
        let descriptor = NWMultiplexGroup(to: endpoint)
        let group = NWConnectionGroup(with: descriptor, using: parameters)

        let session = Session(
            isHost: false,
            mode: mode,
            secret: secret,
            peerCertHashBox: peerCertHash,
            lifetime: lifetime,
            fastFailOnRefused: fastFailOnRefused,
            onPeerAttempt: nil,
            onConnect: onConnect,
            onMessage: onFrame
        )
        let acquired = state.withLock { current -> Bool in
            guard current == nil else { return false }
            current = session
            return true
        }
        guard acquired else {
            group.cancel()
            throw PreviewLiveLink.Failure.busy
        }
        defer { state.withLock { if $0 === session { $0 = nil } } }

        try await session.run(timeout: connectTimeout) {
            session.startClientGroup(group)
        }
    }

    /// Host sends a video frame (coalesced to latest); Viewer sends an ordered `LiveEvent`.
    package func send(_ data: Data) {
        state.withLock { $0 }?.enqueue(data)
    }

    /// Host sends a video frame with explicit keyframe awareness for `.perGOP` stream reuse.
    package func sendFrame(_ data: Data, isKeyframe: Bool) {
        state.withLock { $0 }?.enqueueFrame(data, isKeyframe: isKeyframe)
    }

    /// Host sends a standalone auxiliary frame (e.g. lossless settle) on a dedicated
    /// unidirectional stream without interrupting the active `.perGOP` video stream.
    package func sendAuxiliaryFrame(_ data: Data) {
        state.withLock { $0 }?.enqueueAuxiliary(data)
    }

    package func stop() {
        state.withLock { $0 }?.finish(.success(()))
    }

    // MARK: - QUIC Parameters

    private func makeQUICParameters(
        isServer: Bool,
        identity: EphemeralQUICIdentity.Bundle?,
        loopbackOnly: Bool,
        capturePeerCertHash: OSAllocatedUnfairLock<Data?>? = nil
    ) -> NWParameters {
        let quic = NWProtocolQUIC.Options(alpn: [Self.alpn])
        quic.direction = .bidirectional
        quic.idleTimeout = 30_000
        // Generous flow-control windows so multi-megabyte Retina frames never stall on credit updates.
        quic.initialMaxData = 16 * 1024 * 1024
        quic.initialMaxStreamDataUnidirectional = 8 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalLocal = 512 * 1024
        quic.initialMaxStreamDataBidirectionalRemote = 512 * 1024
        quic.initialMaxStreamsUnidirectional = 64
        quic.initialMaxStreamsBidirectional = 4

        let sec = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        if isServer, let identity {
            sec_protocol_options_set_local_identity(sec, identity.secIdentity)
        } else if !isServer, let capturePeerCertHash {
            // Ephemeral self-signed cert: accept at TLS layer here, then cryptographically
            // authenticate certSHA256 via channel-bound HMAC using the 256-bit invitation key.
            let verifyQueue = DispatchQueue(label: "swiftal.preview.quic.verify", qos: .userInteractive)
            sec_protocol_options_set_verify_block(sec, { _, secTrust, completion in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                      let leaf = chain.first else {
                    completion(false)
                    return
                }
                let der = SecCertificateCopyData(leaf) as Data
                let digest = Data(SHA256.hash(data: der))
                capturePeerCertHash.withLock { $0 = digest }
                completion(true)
            }, verifyQueue)
        }

        let parameters = NWParameters(quic: quic)
        parameters.serviceClass = .interactiveVideo
        if isServer && loopbackOnly {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            parameters.requiredInterfaceType = .loopback
            #if !targetEnvironment(simulator)
            parameters.acceptLocalOnly = true
            #endif
        } else if !loopbackOnly {
            parameters.includePeerToPeer = true
        }
        return parameters
    }

    // MARK: - Session (Dedicated Network Queue)

    private final class Session: @unchecked Sendable {
        private let queue = DispatchQueue(label: "swiftal.preview.quic.io", qos: .userInteractive)
        private let isHost: Bool
        private let mode: FrameStreamMode
        private let secret: SymmetricKey
        private let localCertHash: Data?
        private let peerCertHashBox: OSAllocatedUnfairLock<Data?>?
        private let lifetime: Duration
        private let fastFailOnRefused: Bool
        private let onPeerAttempt: (@Sendable () -> Void)?
        private let onConnect: Connected
        private let onMessage: Message

        private var listener: NWListener?
        private var group: NWConnectionGroup?
        private var controlStream: NWConnection?
        private var continuation: CheckedContinuation<Void, any Error>?
        private var timeout: DispatchWorkItem?
        private var announced = false
        private var groupReady = false
        private var authenticated = false
        private var closed = false

        // Host frame stream state (`.perFrame`: latest-wins unidirectional stream per frame)
        private var nextFrameID: UInt64 = 1
        private var pendingFrame: Data?
        private var sendingFrame = false
        private var activeFrameStream: NWConnection?
        private var drainingFrameStreams: [NWConnection] = []

        // Host frame stream state (`.perGOP`: one reused unidirectional stream per GOP)
        private var nextGOPID: UInt32 = 0
        private var activeGOPStream: NWConnection?
        private var gopQueue: [(data: Data, isKeyframe: Bool)] = []
        private var sendingGOPFrame = false

        // Viewer frame state (drops stale out-of-order frames / older GOP streams)
        private var highestReceivedFrameID: UInt64 = 0
        private var highestReceivedGOPID: UInt32 = 0
        private var activeInboundStreams: [ObjectIdentifier: NWConnection] = [:]
        private var activeGOPInboundReaders: [ObjectIdentifier: InboundFrameReader] = [:]

        // Viewer control/event send state (ordered queue, max 256)
        private var eventQueue: [Data] = []
        private var sendingEvent = false

        // Control stream read buffer
        private var controlBuffer = Data()

        init(
            isHost: Bool,
            mode: FrameStreamMode,
            secret: SymmetricKey,
            localCertHash: Data? = nil,
            peerCertHashBox: OSAllocatedUnfairLock<Data?>? = nil,
            lifetime: Duration,
            fastFailOnRefused: Bool,
            onPeerAttempt: (@Sendable () -> Void)?,
            onConnect: @escaping Connected,
            onMessage: @escaping Message
        ) {
            self.isHost = isHost
            self.mode = mode
            self.secret = secret
            self.localCertHash = localCertHash
            self.peerCertHashBox = peerCertHashBox
            self.lifetime = lifetime
            self.fastFailOnRefused = fastFailOnRefused
            self.onPeerAttempt = onPeerAttempt
            self.onConnect = onConnect
            self.onMessage = onMessage
        }

        func run(timeout: Duration, start: @escaping @Sendable () -> Void) async throws {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    queue.async {
                        if self.closed {
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        self.continuation = cont
                        self.armDeadline(timeout)
                        start()
                    }
                }
            } onCancel: {
                self.finish(.failure(CancellationError()))
            }
        }

        private func armDeadline(_ duration: Duration) {
            timeout?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let error: any Error = (!self.isHost && !self.groupReady && self.fastFailOnRefused)
                    ? ConnectFailure.transportUnavailable
                    : PreviewLiveLink.Failure.timedOut
                self.finishOnQueue(.failure(error))
            }
            timeout = item
            let comps = duration.components
            let nanos = comps.seconds * 1_000_000_000 + comps.attoseconds / 1_000_000_000
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(max(1, nanos))), execute: item)
        }

        // MARK: Host Listener

        func startListening(_ server: NWListener, ready: @escaping Ready) {
            listener = server
            server.stateUpdateHandler = { [weak self] state in
                guard let self, let listener = self.listener else { return }
                switch state {
                case .ready:
                    guard !self.announced, let port = listener.port else { return }
                    self.announced = true
                    let keyString = self.secret.withUnsafeBytes { Data($0).base64EncodedString() }
                    Task { @MainActor in ready(port.rawValue, keyString) }
                case .failed(let error):
                    self.finishOnQueue(.failure(error))
                default:
                    break
                }
            }
            server.newConnectionGroupHandler = { [weak self] incomingGroup in
                guard let self, self.group == nil, !self.closed else {
                    incomingGroup.cancel()
                    return
                }
                self.onPeerAttempt?()
                // Keep the QUIC NWListener alive for the session lifetime: in UDP-based QUIC,
                // cancelling the listener tears down the underlying UDP demux socket.
                // `newConnectionLimit = 1` and the `self.group == nil` guard reject extra peers.
                self.armDeadline(.seconds(15))
                self.attachGroup(incomingGroup)
            }
            server.start(queue: queue)
        }

        // MARK: Client Multiplex Group

        func startClientGroup(_ clientGroup: NWConnectionGroup) {
            attachGroup(clientGroup)
        }

        private func attachGroup(_ connectionGroup: NWConnectionGroup) {
            group = connectionGroup
            connectionGroup.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.groupReady = true
                    if !self.isHost && self.controlStream == nil {
                        self.armDeadline(.seconds(15))
                        self.openClientControlStream(from: connectionGroup)
                    }
                case .waiting(let error):
                    if !self.isHost && !self.groupReady && self.fastFailOnRefused,
                       case .posix(let code) = error,
                       code == .ECONNREFUSED || code == .ENETUNREACH || code == .EHOSTUNREACH || code == .ECONNRESET {
                        self.finishOnQueue(.failure(ConnectFailure.transportUnavailable))
                    }
                case .failed(let error):
                    if !self.isHost && !self.groupReady && self.fastFailOnRefused {
                        self.finishOnQueue(.failure(ConnectFailure.transportUnavailable))
                    } else {
                        self.finishOnQueue(.failure(self.authenticated ? error : PreviewLiveLink.Failure.authentication))
                    }
                case .cancelled:
                    self.finishOnQueue(self.authenticated ? .success(()) : .failure(PreviewLiveLink.Failure.authentication))
                default:
                    break
                }
            }
            connectionGroup.newConnectionHandler = { [weak self] stream in
                guard let self, !self.closed else { stream.cancel(); return }
                if self.isHost {
                    guard !self.authenticated else { stream.cancel(); return }
                    stream.start(queue: self.queue)
                    // NWMultiplexGroup may present an idle default stream alongside the extracted
                    // bidirectional control stream. Bind whichever stream delivers the client challenge.
                    stream.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self, weak stream] data, _, _, _ in
                        guard let self, let stream, !self.closed else { return }
                        if let data, !data.isEmpty, self.controlStream == nil {
                            self.controlStream = stream
                            self.controlBuffer.append(data)
                            self.startControlStream(stream, alreadyStarted: true)
                        } else {
                            stream.cancel()
                        }
                    }
                } else {
                    // Viewer receives per-frame unidirectional streams after authentication.
                    guard self.authenticated else { stream.cancel(); return }
                    self.receiveFrameStream(stream)
                }
            }
            connectionGroup.start(queue: queue)
        }

        private func openClientControlStream(from connectionGroup: NWConnectionGroup) {
            guard let stream = connectionGroup.extract() else {
                finishOnQueue(.failure(PreviewLiveLink.Failure.authentication))
                return
            }
            controlStream = stream
            startControlStream(stream)
        }

        // MARK: Channel-Bound Mutual Handshake on Control Stream

        private func startControlStream(_ stream: NWConnection, alreadyStarted: Bool = false) {
            stream.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                if case .failed(let error) = state {
                    self.finishOnQueue(.failure(self.authenticated ? error : PreviewLiveLink.Failure.authentication))
                }
            }
            if !alreadyStarted {
                stream.start(queue: queue)
            }

            let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            if isHost {
                guard let certHash = localCertHash else {
                    finishOnQueue(.failure(PreviewLiveLink.Failure.authentication))
                    return
                }
                // In QUIC, a peer stream is only created on the wire once the initiator writes.
                // The viewer opens stream 0 by sending its 32-byte challenge first.
                readControlExact(32) { viewerChallenge in
                    let transcript = certHash + viewerChallenge + challenge
                    self.writeControl(challenge + self.makeProof(transcript, role: "host")) {
                        self.readControlExact(32) { viewerProof in
                            try self.verifyProof(viewerProof, transcript: transcript, role: "viewer")
                            self.activateSession()
                        }
                    }
                }
            } else {
                writeControl(challenge) {
                    self.readControlExact(64) { response in
                        guard let certHash = self.peerCertHashBox?.withLock({ $0 }) else {
                            throw PreviewLiveLink.Failure.authentication
                        }
                        let hostChallenge = response.prefix(32)
                        let hostProof = response.suffix(32)
                        let transcript = certHash + challenge + hostChallenge
                        try self.verifyProof(hostProof, transcript: transcript, role: "host")
                        self.writeControl(self.makeProof(transcript, role: "viewer")) {
                            self.activateSession()
                        }
                    }
                }
            }
        }

        private func makeProof(_ transcript: Data, role: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(
                for: Data("SwiftalPreview/quic/v1/\(role)".utf8) + transcript,
                using: secret
            ))
        }

        private func verifyProof(_ proof: Data, transcript: Data, role: String) throws {
            guard HMAC<SHA256>.isValidAuthenticationCode(
                proof,
                authenticating: Data("SwiftalPreview/quic/v1/\(role)".utf8) + transcript,
                using: secret
            ) else {
                throw PreviewLiveLink.Failure.authentication
            }
        }

        private func activateSession() {
            authenticated = true
            armDeadline(lifetime)
            let callback = onConnect
            Task { @MainActor in callback() }
            if isHost {
                readNextEvent()
            } else {
                // Keep monitoring control stream for clean EOF / disconnect.
                watchControlEOF()
            }
        }

        // MARK: Ordered Reverse Input (`LiveEvent`) on Bidirectional Control Stream

        private func readNextEvent() {
            readControlExact(4, allowEOF: true) { header in
                let size = header.reduce(0) { ($0 << 8) | Int($1) }
                guard size > 0, size <= PreviewQUICLink.maximumEventBytes else {
                    throw PreviewLiveLink.Failure.invalidRecord
                }
                self.readControlExact(size) { payload in
                    self.onMessage(payload)
                    self.readNextEvent()
                }
            }
        }

        private func watchControlEOF() {
            controlStream?.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] _, _, complete, error in
                guard let self, !self.closed else { return }
                if let error {
                    self.finishOnQueue(.failure(error))
                } else if complete {
                    self.finishOnQueue(.success(()))
                } else {
                    self.watchControlEOF()
                }
            }
        }

        // MARK: Send Path (Host: Per-Frame Unidirectional Stream | Viewer: Control Stream)

        func enqueue(_ data: Data) {
            enqueueFrame(data, isKeyframe: false)
        }

        func enqueueFrame(_ data: Data, isKeyframe: Bool) {
            queue.async {
                guard self.authenticated, !self.closed else { return }
                if self.isHost {
                    guard !data.isEmpty, data.count <= PreviewQUICLink.maximumFrameBytes else {
                        self.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                        return
                    }
                    if self.mode == .perGOP {
                        if isKeyframe {
                            // A fresh keyframe supersedes any queued stale frames in the prior GOP.
                            self.gopQueue.removeAll(keepingCapacity: true)
                        } else if self.gopQueue.count >= 64 {
                            self.finishOnQueue(.failure(PreviewLiveLink.Failure.overloaded))
                            return
                        }
                        self.gopQueue.append((data: data, isKeyframe: isKeyframe))
                        self.flushNextGOPFrame()
                    } else {
                        // Latest-frame coalescing: replace any unstarted queued frame.
                        self.pendingFrame = data
                        self.flushNextFrame()
                    }
                } else {
                    guard !data.isEmpty, data.count <= PreviewQUICLink.maximumEventBytes else {
                        self.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                        return
                    }
                    guard self.eventQueue.count < 256 else {
                        self.finishOnQueue(.failure(PreviewLiveLink.Failure.overloaded))
                        return
                    }
                    self.eventQueue.append(data)
                    self.flushNextEvent()
                }
            }
        }

        func enqueueAuxiliary(_ data: Data) {
            queue.async { [weak self] in
                guard let self, self.isHost, self.authenticated, !self.closed, let group = self.group else { return }
                guard !data.isEmpty, data.count <= PreviewQUICLink.maximumFrameBytes else {
                    self.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                    return
                }
                let options = NWProtocolQUIC.Options()
                options.direction = .unidirectional
                guard let stream = NWConnection(from: group, using: options) else { return }
                var packet = Data(capacity: 8 + data.count)
                withUnsafeBytes(of: PreviewQUICLink.auxMagic.bigEndian) { packet.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(data.count).bigEndian) { packet.append(contentsOf: $0) }
                packet.append(data)
                stream.start(queue: self.queue)
                stream.send(
                    content: packet,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self, weak stream] _ in
                        guard let self, let stream else { return }
                        self.drainStream(stream, sendFIN: false)
                    }
                )
            }
        }

        private func drainStream(_ stream: NWConnection, sendFIN: Bool) {
            if sendFIN {
                stream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
            drainingFrameStreams.append(stream)
            if drainingFrameStreams.count > 8 {
                let evicted = drainingFrameStreams.removeFirst()
                evicted.cancel()
            }
        }

        private func flushNextGOPFrame() {
            guard !sendingGOPFrame, !gopQueue.isEmpty, let group else { return }
            let item = gopQueue.removeFirst()
            sendingGOPFrame = true

            let openingNewStream = activeGOPStream == nil || item.isKeyframe
            let stream: NWConnection
            var packet: Data

            if openingNewStream {
                if let previous = activeGOPStream {
                    activeGOPStream = nil
                    drainStream(previous, sendFIN: true)
                }
                let options = NWProtocolQUIC.Options()
                options.direction = .unidirectional
                guard let created = NWConnection(from: group, using: options) else {
                    sendingGOPFrame = false
                    finishOnQueue(.failure(PreviewLiveLink.Failure.overloaded))
                    return
                }
                nextGOPID &+= 1
                if nextGOPID == 0 { nextGOPID = 1 }
                let gopID = nextGOPID

                packet = Data(capacity: 12 + item.data.count)
                withUnsafeBytes(of: PreviewQUICLink.gopMagic.bigEndian) { packet.append(contentsOf: $0) }
                withUnsafeBytes(of: gopID.bigEndian) { packet.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(item.data.count).bigEndian) { packet.append(contentsOf: $0) }
                packet.append(item.data)

                created.stateUpdateHandler = { [weak self, weak created] state in
                    guard let self, !self.closed else { return }
                    if case .failed(let error) = state {
                        if self.activeGOPStream === created {
                            self.activeGOPStream = nil
                            self.sendingGOPFrame = false
                        }
                        if self.group?.state != .ready {
                            self.finishOnQueue(.failure(error))
                        } else {
                            self.flushNextGOPFrame()
                        }
                    }
                }
                created.start(queue: queue)
                activeGOPStream = created
                stream = created
            } else {
                stream = activeGOPStream!
                packet = Data(capacity: 4 + item.data.count)
                withUnsafeBytes(of: UInt32(item.data.count).bigEndian) { packet.append(contentsOf: $0) }
                packet.append(item.data)
            }

            stream.send(
                content: packet,
                contentContext: .defaultMessage,
                isComplete: false,
                completion: .contentProcessed { [weak self, weak stream] error in
                    guard let self, !self.closed else { return }
                    self.sendingGOPFrame = false
                    if let error {
                        if self.activeGOPStream === stream {
                            self.activeGOPStream = nil
                        }
                        if self.group?.state != .ready {
                            self.finishOnQueue(.failure(error))
                            return
                        }
                    }
                    self.flushNextGOPFrame()
                }
            )
        }

        private func flushNextFrame() {
            guard !sendingFrame, let payload = pendingFrame, let group else { return }
            pendingFrame = nil
            sendingFrame = true

            let options = NWProtocolQUIC.Options()
            options.direction = .unidirectional
            guard let stream = NWConnection(from: group, using: options) else {
                sendingFrame = false
                finishOnQueue(.failure(PreviewLiveLink.Failure.overloaded))
                return
            }

            let frameID = nextFrameID
            nextFrameID &+= 1

            var packet = Data(capacity: 12 + payload.count)
            withUnsafeBytes(of: frameID.bigEndian) { packet.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(payload)

            activeFrameStream = stream
            stream.stateUpdateHandler = { [weak self, weak stream] state in
                guard let self, !self.closed else { return }
                if case .failed(let error) = state {
                    if self.activeFrameStream === stream {
                        self.activeFrameStream = nil
                        self.sendingFrame = false
                    }
                    if self.group?.state != .ready {
                        self.finishOnQueue(.failure(error))
                    } else {
                        self.flushNextFrame()
                    }
                }
            }
            stream.start(queue: queue)
            stream.send(
                content: packet,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self, weak stream] error in
                    guard let self else { return }
                    if let stream, self.activeFrameStream === stream {
                        self.activeFrameStream = nil
                        // Keep a small ring of recently-finished streams alive so FIN finishes cleanly
                        // without sending RESET_STREAM immediately on contentProcessed.
                        self.drainingFrameStreams.append(stream)
                        if self.drainingFrameStreams.count > 8 {
                            self.drainingFrameStreams.removeFirst()
                        }
                    }
                    guard !self.closed else { return }
                    self.sendingFrame = false
                    if let error, self.group?.state != .ready {
                        self.finishOnQueue(.failure(error))
                        return
                    }
                    self.flushNextFrame()
                }
            )
        }

        private func flushNextEvent() {
            guard !sendingEvent, !eventQueue.isEmpty, let controlStream else { return }
            let payload = eventQueue.removeFirst()
            sendingEvent = true
            var packet = Data(capacity: 4 + payload.count)
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(payload)
            controlStream.send(content: packet, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if let error {
                    self.finishOnQueue(.failure(error))
                    return
                }
                self.sendingEvent = false
                self.flushNextEvent()
            })
        }

        // MARK: Viewer Unidirectional Stream Receive (Per-Frame or Per-GOP)

        private final class InboundFrameReader: @unchecked Sendable {
            private enum Mode {
                case detecting
                case perFrame
                case gopHeader
                case gopRecords
                case auxRecord
            }

            private let stream: NWConnection
            private let key: ObjectIdentifier
            private weak var session: Session?
            private var mode: Mode = .detecting
            private var accumulator = Data()
            private var expectedFrameID: UInt64?
            private var expectedLength: Int?
            private var cleaned = false

            init(stream: NWConnection, key: ObjectIdentifier, session: Session) {
                self.stream = stream
                self.key = key
                self.session = session
            }

            func cleanup() {
                guard !cleaned else { return }
                cleaned = true
                if let session {
                    session.activeInboundStreams.removeValue(forKey: key)
                    session.activeGOPInboundReaders.removeValue(forKey: key)
                    // Replenish unidirectional stream credit so long-lived sessions never exhaust
                    // `initialMaxStreamsUnidirectional`.
                    if let meta = session.group?.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
                        meta.localMaxStreamsUnidirectional &+= 1
                    }
                }
                stream.cancel()
            }

            private func readU32(at offset: Int) -> UInt32 {
                let start = accumulator.startIndex + offset
                var v: UInt32 = 0
                for i in 0..<4 { v = (v << 8) | UInt32(accumulator[start + i]) }
                return v
            }

            private func readU64(at offset: Int) -> UInt64 {
                let start = accumulator.startIndex + offset
                var v: UInt64 = 0
                for i in 0..<8 { v = (v << 8) | UInt64(accumulator[start + i]) }
                return v
            }

            func pull() {
                let remaining: Int
                if mode == .perFrame, let len = expectedLength {
                    remaining = min(1024 * 1024, max(1, (12 + len) - accumulator.count))
                } else {
                    remaining = 1024 * 1024
                }
                stream.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [self] data, _, complete, error in
                    guard let session = self.session, !session.closed, !self.cleaned else { self.cleanup(); return }
                    if error != nil {
                        self.cleanup()
                        return
                    }
                    if let data, !data.isEmpty {
                        self.accumulator.append(data)
                    }

                    if self.mode == .detecting && self.accumulator.count >= 4 {
                        let magic = self.readU32(at: 0)
                        if magic == PreviewQUICLink.gopMagic {
                            self.mode = .gopHeader
                        } else if magic == PreviewQUICLink.auxMagic {
                            self.mode = .auxRecord
                        } else {
                            self.mode = .perFrame
                        }
                    }

                    if self.mode == .auxRecord && self.accumulator.count >= 8 {
                        let len = Int(self.readU32(at: 4))
                        guard len > 0, len <= PreviewQUICLink.maximumFrameBytes else {
                            self.cleanup()
                            session.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                            return
                        }
                        if self.accumulator.count > 8 + len {
                            self.cleanup()
                            session.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                            return
                        }
                        if self.accumulator.count == 8 + len {
                            let start = self.accumulator.startIndex + 8
                            let payload = Data(self.accumulator[start..<(start + len)])
                            self.cleanup()
                            session.onMessage(payload)
                            return
                        }
                    }

                    if self.mode == .gopHeader && self.accumulator.count >= 8 {
                        let gopID = self.readU32(at: 4)
                        if gopID == 0 || gopID <= session.highestReceivedGOPID {
                            // Stale GOP stream arrived late: drop immediately.
                            self.cleanup()
                            return
                        }
                        session.highestReceivedGOPID = gopID
                        // Cancel any older active GOP readers so stale streams drain immediately.
                        let staleReaders = session.activeGOPInboundReaders.filter { $0.key != self.key }.map(\.value)
                        for stale in staleReaders { stale.cleanup() }
                        session.activeGOPInboundReaders[self.key] = self
                        if self.accumulator.count == 8 {
                            self.accumulator.removeAll(keepingCapacity: true)
                        } else {
                            self.accumulator = Data(self.accumulator.dropFirst(8))
                        }
                        self.mode = .gopRecords
                    }

                    if self.mode == .gopRecords {
                        while self.accumulator.count >= 4 {
                            let len = Int(self.readU32(at: 0))
                            guard len > 0, len <= PreviewQUICLink.maximumFrameBytes else {
                                self.cleanup()
                                session.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                                return
                            }
                            guard self.accumulator.count >= 4 + len else { break }
                            let start = self.accumulator.startIndex + 4
                            let payload = Data(self.accumulator[start..<(start + len)])
                            if self.accumulator.count == 4 + len {
                                self.accumulator.removeAll(keepingCapacity: true)
                            } else {
                                self.accumulator = Data(self.accumulator.dropFirst(4 + len))
                            }
                            session.onMessage(payload)
                        }
                        if complete {
                            self.cleanup()
                            return
                        }
                        self.pull()
                        return
                    }

                    if self.mode == .perFrame {
                        if self.expectedLength == nil && self.accumulator.count >= 12 {
                            let fid = self.readU64(at: 0)
                            let len = Int(self.readU32(at: 8))
                            guard len > 0, len <= PreviewQUICLink.maximumFrameBytes else {
                                self.cleanup()
                                session.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                                return
                            }
                            if fid <= session.highestReceivedFrameID {
                                // Stale frame arrived out-of-order: drop immediately without waiting for remainder.
                                self.cleanup()
                                return
                            }
                            self.expectedFrameID = fid
                            self.expectedLength = len
                            self.accumulator.reserveCapacity(12 + len)
                        }
                        if let len = self.expectedLength, let fid = self.expectedFrameID {
                            if self.accumulator.count > 12 + len {
                                self.cleanup()
                                session.finishOnQueue(.failure(PreviewLiveLink.Failure.invalidRecord))
                                return
                            }
                            if self.accumulator.count == 12 + len {
                                let start = self.accumulator.startIndex + 12
                                let payload = Data(self.accumulator[start..<(start + len)])
                                self.cleanup()
                                if fid > session.highestReceivedFrameID {
                                    session.highestReceivedFrameID = fid
                                    session.onMessage(payload)
                                }
                                return
                            }
                        }
                    }

                    if complete {
                        self.cleanup()
                        return
                    }
                    self.pull()
                }
            }
        }

        private func receiveFrameStream(_ stream: NWConnection) {
            let key = ObjectIdentifier(stream)
            activeInboundStreams[key] = stream
            stream.start(queue: queue)
            let reader = InboundFrameReader(stream: stream, key: key, session: self)
            reader.pull()
        }

        // MARK: Control Stream Primitives

        private func writeControl(_ bytes: Data, then next: @escaping @Sendable () -> Void) {
            controlStream?.send(content: bytes, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if let error {
                    self.finishOnQueue(.failure(error))
                } else {
                    next()
                }
            })
        }

        private func readControlExact(
            _ count: Int,
            allowEOF: Bool = false,
            then next: @escaping @Sendable (Data) throws -> Void
        ) {
            if controlBuffer.count >= count {
                let value = Data(controlBuffer.prefix(count))
                controlBuffer.removeFirst(count)
                do { try next(value) } catch { finishOnQueue(.failure(error)) }
                return
            }
            let need = count - controlBuffer.count
            controlStream?.receive(minimumIncompleteLength: 1, maximumLength: max(need, 4096)) {
                [weak self] data, _, complete, error in
                guard let self, !self.closed else { return }
                if let error {
                    self.finishOnQueue(.failure(self.authenticated ? error : PreviewLiveLink.Failure.authentication))
                    return
                }
                if let data {
                    self.controlBuffer.append(data)
                }
                if self.controlBuffer.count >= count {
                    let value = Data(self.controlBuffer.prefix(count))
                    self.controlBuffer.removeFirst(count)
                    do { try next(value) } catch { self.finishOnQueue(.failure(error)) }
                } else if complete {
                    if allowEOF && self.controlBuffer.isEmpty {
                        self.finishOnQueue(.success(()))
                    } else {
                        self.finishOnQueue(.failure(PreviewLiveLink.Failure.authentication))
                    }
                } else {
                    self.readControlExact(count, allowEOF: allowEOF, then: next)
                }
            }
        }

        // MARK: Teardown

        func finish(_ result: Result<Void, any Error>) {
            queue.async { self.finishOnQueue(result) }
        }

        private func finishOnQueue(_ result: Result<Void, any Error>) {
            guard !closed else { return }
            closed = true
            authenticated = false
            timeout?.cancel()
            timeout = nil
            listener?.cancel()
            listener = nil
            activeFrameStream?.cancel()
            activeFrameStream = nil
            activeGOPStream?.cancel()
            activeGOPStream = nil
            gopQueue.removeAll()
            for stream in drainingFrameStreams { stream.cancel() }
            drainingFrameStreams.removeAll()
            for (_, stream) in activeInboundStreams { stream.cancel() }
            activeInboundStreams.removeAll()
            activeGOPInboundReaders.removeAll()
            controlStream?.cancel()
            controlStream = nil
            group?.cancel()
            group = nil
            pendingFrame = nil
            eventQueue.removeAll()
            controlBuffer = Data()
            if let cont = continuation {
                continuation = nil
                cont.resume(with: result)
            }
        }
    }
}

// MARK: - Ephemeral In-Memory P-256 X.509 Identity (Zero Keychain Writes)

enum EphemeralQUICIdentity {
    struct Bundle: @unchecked Sendable {
        let secIdentity: sec_identity_t
        let certSHA256: Data
    }

    static func generate() throws -> Bundle {
        let privateKey = P256.Signing.PrivateKey()
        let x963 = privateKey.x963Representation as CFData
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        var cfError: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(x963, keyAttrs as CFDictionary, &cfError) else {
            throw PreviewLiveLink.Failure.authentication
        }

        let certDER = try buildSelfSignedDER(privateKey: privateKey)
        guard let certificate = SecCertificateCreateWithData(nil, certDER as CFData),
              let identity = SecIdentityCreate(nil, certificate, secKey),
              let secIdentity = sec_identity_create(identity)
        else {
            throw PreviewLiveLink.Failure.authentication
        }
        return Bundle(secIdentity: secIdentity, certSHA256: Data(SHA256.hash(data: certDER)))
    }

    private static func buildSelfSignedDER(privateKey: P256.Signing.PrivateKey) throws -> Data {
        // Minimal X.509 v3 TBSCertificate signed with ecdsa-with-SHA256
        let version = derTag(0xA0, derInteger(Data([0x02]))) // v3 = 2
        var serial = Data(count: 16)
        _ = serial.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        serial[0] &= 0x7F
        serial[0] |= 0x01 // ensure positive non-zero serial
        let serialNode = derInteger(serial)

        // OID 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
        let ecdsaSHA256Alg = derSequence(derOID([1, 2, 840, 10045, 4, 3, 2]))

        // Issuer / Subject: CN=swiftal-live
        let cnAttr = derSequence(derOID([2, 5, 4, 3]) + derTag(0x0C, Data("swiftal-live".utf8)))
        let name = derSequence(derTag(0x31, cnAttr))

        // Validity: [now - 60s, now + 86400s] in UTCTime
        let now = Date()
        let validity = derSequence(
            derUTCTime(now.addingTimeInterval(-60)) +
            derUTCTime(now.addingTimeInterval(86_400))
        )

        // SubjectPublicKeyInfo: id-ecPublicKey (1.2.840.10045.2.1) + prime256v1 (1.2.840.10045.3.1.7)
        let ecAlg = derSequence(derOID([1, 2, 840, 10045, 2, 1]) + derOID([1, 2, 840, 10045, 3, 1, 7]))
        let spki = derSequence(ecAlg + derBitString(privateKey.publicKey.x963Representation))

        // Basic Constraints (cA = FALSE) + Key Usage (digitalSignature) for strict Apple X.509 validation
        let basicConstraintsExt = derSequence(
            derOID([2, 5, 29, 19]) +
            derTag(0x01, Data([0xFF])) + // critical = true
            derTag(0x04, derSequence(Data()))
        )
        let extensions = derTag(0xA3, derSequence(basicConstraintsExt))

        let tbs = derSequence(version + serialNode + ecdsaSHA256Alg + name + validity + name + spki + extensions)
        let sigDER = try privateKey.signature(for: tbs).derRepresentation
        return derSequence(tbs + ecdsaSHA256Alg + derBitString(sigDER))
    }

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var value = count
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.append(UInt8(value & 0xFF))
            value >>= 8
        }
        bytes.reverse()
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derTag(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derSequence(_ content: Data) -> Data { derTag(0x30, content) }

    private static func derInteger(_ raw: Data) -> Data {
        var bytes = raw
        while bytes.count > 1 && bytes.first == 0x00 && (bytes[bytes.index(after: bytes.startIndex)] & 0x80) == 0 {
            bytes.removeFirst()
        }
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTag(0x02, bytes)
    }

    private static func derBitString(_ bits: Data) -> Data {
        var out = Data([0x00]) // 0 unused bits
        out.append(bits)
        return derTag(0x03, out)
    }

    private static func derOID(_ arc: [UInt32]) -> Data {
        var body = Data([UInt8(arc[0] * 40 + arc[1])])
        for component in arc.dropFirst(2) {
            var val = component
            var chunks: [UInt8] = [UInt8(val & 0x7F)]
            val >>= 7
            while val > 0 {
                chunks.append(UInt8((val & 0x7F) | 0x80))
                val >>= 7
            }
            chunks.reverse()
            body.append(contentsOf: chunks)
        }
        return derTag(0x06, body)
    }

    private static func derUTCTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return derTag(0x17, Data(formatter.string(from: date).utf8))
    }
}
#endif
