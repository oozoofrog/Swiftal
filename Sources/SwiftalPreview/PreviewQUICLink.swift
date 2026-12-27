#if os(macOS) || os(iOS)
import CryptoKit
import Foundation
import Network
import Security

/// QUIC transport for `PreviewLiveSession` (`.automatic` and `.quicVideo`). One link runs one session.
///
/// Key differences from `PreviewLiveLink` (TCP):
/// - One connection carries separate channels:
///   - 1 reliable bidirectional control stream (channel-bound mutual HMAC auth + ordered `LiveEvent`s)
///   - Unidirectional video streams supporting `.perFrame` and `.perGOP` reuse (default `.perGOP` in
///     `PreviewLiveSession`), plus independent one-shot auxiliary streams for lossless idle settle frames
/// - Uses an ephemeral in-memory P-256 TLS 1.3 identity (zero Keychain writes) bound into the
///   invitation key's HMAC transcript, eliminating double application-layer encryption.
package final class PreviewQUICLink: Sendable {
    package typealias Ready = @MainActor @Sendable (UInt16, String) -> Void
    package typealias Connected = @MainActor @Sendable () -> Void
    package typealias Event = @MainActor @Sendable (Data) -> Void
    /// Runs outside the main actor and must return at once.
    package typealias Frame = @Sendable (Data) -> Void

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
    private static let gopMagic: UInt32 = 0x474F5031 // "GOP1"
    private static let auxMagic: UInt32 = 0x41555831 // "AUX1"

    private let loopbackOnly: Bool
    private let session: Session
    private let outbox: AsyncStream<LiveCommand>.Continuation

    package init(loopbackOnly: Bool = false, mode: FrameStreamMode = .perFrame) {
        self.loopbackOnly = loopbackOnly
        let (commands, outbox) = AsyncStream<LiveCommand>.outbox()
        self.outbox = outbox
        session = Session(mode: mode, commands: commands, outbox: outbox)
    }

    package func listen(
        waiting: Duration = .seconds(120),
        lifetime: Duration = .seconds(900),
        secret: SymmetricKey? = nil,
        onReady: @escaping Ready,
        onPeerAttempt: (@MainActor @Sendable () -> Void)? = nil,
        onConnect: @escaping Connected,
        onEvent: @escaping Event
    ) async throws {
        try Task.checkCancellation()
        try await session.begin()
        let secret = secret ?? SymmetricKey(size: .bits256)
        let identity = try EphemeralQUICIdentity.generate()
        let builder = NWParametersBuilder.parameters(initialParameters: .listening(loopbackOnly: loopbackOnly)) {
            Self.options().tls.localIdentity(identity.secIdentity)
        }
        let listener = try NetworkListener(using: builder.serviceClass(.interactiveVideo).peerToPeerIncluded(!loopbackOnly))
            .newConnectionLimit(1)
        let ports = listener.ports()
        let (peers, arrival) = AsyncStream<NetworkConnection<QUIC>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        try await session.hold([
            // The listener owns the UDP socket of the connection, so it runs as long as the session.
            { try await listener.run { arrival.yield($0) } }
        ]) { [session] in
            let peer = try await within(waiting, else: PreviewLiveLink.Failure.timedOut) {
                for await port in ports {
                    await onReady(port, secret.withUnsafeBytes { Data($0).base64EncodedString() })
                    break
                }
                for await peer in peers { return peer }
                throw CancellationError()
            }
            await onPeerAttempt?()
            try await session.host(peer, certificate: identity.certSHA256, secret: secret, lifetime: lifetime,
                                   onConnect: onConnect, onEvent: onEvent)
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
        onFrame: @escaping Frame
    ) async throws {
        try Task.checkCancellation()
        let host = try NWEndpoint.peer(host: host, port: port)
        let secret = try PreviewTransfer.decode(key)
        try await session.begin()
        // The certificate is new for each session and signed by itself. TLS accepts any here, then the
        // HMAC of the 256-bit invitation key proves that this one belongs to the host.
        let builder = NWParametersBuilder.parameters { Self.options().tls.certificateValidator { _, _ in true } }
        let peer = NetworkConnection(to: host, using: builder.serviceClass(.interactiveVideo).peerToPeerIncluded(!loopbackOnly))
        try await session.hold { [session] in
            try await session.view(peer, secret: secret, connectTimeout: connectTimeout, fastFailOnRefused: fastFailOnRefused,
                                   lifetime: lifetime, onConnect: onConnect, onFrame: onFrame)
        }
    }

    /// Host sends a video frame (coalesced to latest); Viewer sends an ordered `LiveEvent`.
    package func send(_ data: Data) { outbox.submit(.message(data)) }

    /// Host sends a video frame with explicit keyframe awareness for `.perGOP` stream reuse.
    /// `onDrop` runs when a frame was lost and the next one has to be a keyframe.
    package func sendFrame(_ data: Data, isKeyframe: Bool, onDrop: (@Sendable () -> Void)? = nil) {
        outbox.submit(.video(data, isKeyframe: isKeyframe, onDrop: onDrop))
    }

    /// Host sends a standalone auxiliary frame (e.g. lossless settle) on a dedicated
    /// unidirectional stream without interrupting the active `.perGOP` video stream.
    package func sendAuxiliaryFrame(_ data: Data) { outbox.submit(.auxiliary(data)) }

    package func stop() { outbox.submit(.stop) }

    private static func options() -> QUIC {
        QUIC(alpn: ["swiftal-live-q1"])
            .idleTimeout(30_000)
            // Generous flow-control windows so multi-megabyte Retina frames never stall on credit updates.
            .initialMaxData(16 * 1024 * 1024)
            .initialMaxStreamDataUnidirectional(8 * 1024 * 1024)
            .initialMaxStreamDataBidirectionalLocal(512 * 1024)
            .initialMaxStreamDataBidirectionalRemote(512 * 1024)
            .initialMaxUnidirectionalStreams(64)
            .initialMaxBidirectionalStreams(4)
    }

    // MARK: - Session

    private actor Session {
        typealias Peer = NetworkConnection<QUIC>
        typealias Channel = QUIC.Stream<QUICStream>
        private typealias Failure = PreviewLiveLink.Failure

        private let mode: FrameStreamMode
        private let commands: AsyncStream<LiveCommand>
        private let outbox: AsyncStream<LiveCommand>.Continuation
        private var hasBegun = false
        private var isHost = false
        /// When the peer answered at this address.
        private var readyAt: ContinuousClock.Instant?
        /// Set when both sides have proved the invitation key.
        private var control: Channel?

        // Host
        private var frames = LiveQueue<(data: Data, isKeyframe: Bool, onDrop: (@Sendable () -> Void)?)>()
        /// The viewer cannot decode a frame after a lost one before the next keyframe.
        private var needsKeyframe = false
        private var auxiliaries = LiveQueue<Data>()
        /// A stream that goes away too early resets its last bytes, so the newest finished ones stay.
        private var finished: [Channel] = []

        // Viewer
        private var events = LiveQueue<Data>()
        private var newestFrame: UInt64 = 0
        private var newestGOP: UInt32 = 0

        init(mode: FrameStreamMode, commands: AsyncStream<LiveCommand>, outbox: AsyncStream<LiveCommand>.Continuation) {
            self.mode = mode
            self.commands = commands
            self.outbox = outbox
        }

        func begin() throws {
            guard !hasBegun else { throw Failure.busy }
            hasBegun = true
        }

        /// Runs `body` until it ends, fails or stops. Then it lets go of the connection and everything that waits.
        func hold(_ others: [@Sendable () async throws -> Void] = [], _ body: @escaping @Sendable () async throws -> Void) async throws {
            defer {
                outbox.finish()
                control = nil
                finished = []
                frames = LiveQueue()
                auxiliaries = LiveQueue()
                events = LiveQueue()
            }
            _ = try await racing(others + [{ try await self.accept() }], body)
        }

        /// Returns at `stop()`.
        private func accept() async throws {
            for await command in commands {
                switch command {
                case .stop:
                    // The end of the control stream tells the peer that the session ended as planned.
                    if let control {
                        try? await within(.milliseconds(250), else: Failure.timedOut) {
                            try await control.send(Data(), endOfStream: true)
                        }
                    }
                    return
                case .fail(let failure): throw failure
                case _ where control == nil: break
                case .message(let data) where !isHost:
                    guard !data.isEmpty, data.count <= maximumEventBytes else { throw Failure.invalidRecord }
                    guard events.waiting.count < 256 else { throw Failure.overloaded }
                    events.add(data)
                case .message(let data): try add(data, isKeyframe: false, onDrop: nil)
                case .video(let data, let isKeyframe, let onDrop): try add(data, isKeyframe: isKeyframe, onDrop: onDrop)
                case .auxiliary(let data):
                    guard !data.isEmpty, data.count <= maximumFrameBytes else { throw Failure.invalidRecord }
                    auxiliaries.removeWaiting()
                    auxiliaries.add(data)
                }
            }
            // The outbox is full.
            try Task.checkCancellation()
            throw Failure.overloaded
        }

        private func add(_ data: Data, isKeyframe: Bool, onDrop: (@Sendable () -> Void)?) throws {
            guard !data.isEmpty, data.count <= maximumFrameBytes else { throw Failure.invalidRecord }
            if isKeyframe { needsKeyframe = false } else if needsKeyframe { return }
            // A new frame replaces the waiting one. In a GOP only a keyframe can do that.
            if mode == .perFrame || isKeyframe { frames.removeWaiting() }
            guard frames.waiting.count < 64 else { throw Failure.overloaded }
            frames.add((data, isKeyframe, onDrop))
        }

        // MARK: Host

        func host(_ peer: Peer, certificate: Data, secret: SymmetricKey, lifetime: Duration,
                  onConnect: @escaping Connected, onEvent: @escaping Event) async throws {
            isHost = true
            let states = Self.states(of: peer)
            let (channels, offer) = AsyncStream<(Channel, Data)>.makeStream()
            _ = try await racing([
                { try await self.watch(states) },
                {
                    // A viewer can also open an idle stream. The control stream is the one with a challenge.
                    try await peer.inboundStreams { channel in
                        if let challenge = try? await channel.read(32) { offer.yield((channel, challenge)) }
                    }
                    try await untilCancelled()
                }
            ]) {
                let control = try await within(.seconds(15), else: Failure.timedOut) {
                    for await (channel, viewerChallenge) in channels {
                        try await Self.authenticate {
                            let challenge = Self.challenge()
                            let transcript = certificate + viewerChallenge + challenge
                            try await channel.send(challenge + Self.proof(transcript, role: "host", secret))
                            guard let proof = try await channel.read(32) else { throw Failure.authentication }
                            try Self.verify(proof, transcript, role: "viewer", secret)
                        }
                        return channel
                    }
                    throw Failure.authentication
                }
                await self.open(control)
                await onConnect()
                try await within(lifetime, else: Failure.timedOut) {
                    _ = try await racing([
                        { await self.sendFrames(to: peer) },
                        { await self.sendAuxiliaries(to: peer) }
                    ]) {
                        while let header = try await control.read(4) {
                            let size = Int(header.bigEndian(UInt32.self))
                            guard size > 0, size <= maximumEventBytes else { throw Failure.invalidRecord }
                            guard let event = try await control.read(size) else { throw Failure.authentication }
                            await onEvent(event)
                        }
                    }
                }
            }
        }

        private func sendFrames(to peer: Peer) async {
            var gop: Channel?, gopID: UInt32 = 0, frameID: UInt64 = 0
            for await frame in frames.items {
                let size = Data(bigEndian: UInt32(frame.data.count))
                // The connection reports its own end. An error of one stream loses only that stream.
                do {
                    if mode == .perFrame {
                        frameID += 1
                        try await sendOnce(Data(bigEndian: frameID) + size + frame.data, to: peer)
                    } else if let gop, !frame.isKeyframe {
                        try await gop.send(size + frame.data)
                    } else {
                        if let last = gop {
                            gop = nil
                            keep(last)
                            try? await last.send(Data(), endOfStream: true)
                        }
                        let next = try await peer.openStream(directionality: .unidirectional)
                        gopID = gopID == .max ? 1 : gopID + 1
                        gop = next
                        try await next.send(Data(bigEndian: gopMagic) + Data(bigEndian: gopID) + size + frame.data)
                    }
                } catch {
                    gop = nil
                    if mode == .perGOP {
                        frames.removeWaiting()
                        needsKeyframe = true
                        frame.onDrop?()
                    }
                }
                frames.sent()
            }
        }

        private func sendAuxiliaries(to peer: Peer) async {
            for await data in auxiliaries.items {
                try? await sendOnce(Data(bigEndian: auxMagic) + Data(bigEndian: UInt32(data.count)) + data, to: peer)
                auxiliaries.sent()
            }
        }

        private func sendOnce(_ packet: Data, to peer: Peer) async throws {
            let channel = try await peer.openStream(directionality: .unidirectional)
            try await channel.send(packet, endOfStream: true)
            keep(channel)
        }

        private func keep(_ channel: Channel) {
            finished.append(channel)
            if finished.count > 8 { finished.removeFirst() }
        }

        // MARK: Viewer

        func view(_ peer: Peer, secret: SymmetricKey, connectTimeout: Duration, fastFailOnRefused: Bool, lifetime: Duration,
                  onConnect: @escaping Connected, onFrame: @escaping Frame) async throws {
            let states = Self.states(of: peer)
            _ = try await racing([{ try await self.watch(states, fastFailOnRefused: fastFailOnRefused) }]) {
                let control = try await self.openControl(on: peer, connectTimeout, fastFailOnRefused)
                try await within(.seconds(15), else: Failure.timedOut) {
                    try await Self.authenticate {
                        let challenge = Self.challenge()
                        try await control.send(challenge)
                        guard let certificate = Self.certificate(of: peer), let response = try await control.read(64)
                        else { throw Failure.authentication }
                        let transcript = certificate + challenge + response.prefix(32)
                        try Self.verify(response.suffix(32), transcript, role: "host", secret)
                        try await control.send(Self.proof(transcript, role: "viewer", secret))
                    }
                }
                await self.open(control)
                await onConnect()
                try await within(lifetime, else: Failure.timedOut) {
                    _ = try await racing([
                        { try await self.sendEvents(to: control) },
                        {
                            try await peer.inboundStreams { await self.receive($0, onFrame) }
                            try await untilCancelled()
                        }
                    ]) {
                        // The host sends nothing more here. Its end is the end of the session.
                        while try await control.read(1) != nil {}
                    }
                }
            }
        }

        /// The peer has to answer within `limit` and gives the stream 15 s later at most. Another transport can take over only as
        /// long as it has not answered.
        private func openControl(on peer: Peer, _ limit: Duration, _ fastFailOnRefused: Bool) async throws -> Channel {
            do {
                let control = try await racing([{
                    try await Task.sleep(for: limit)
                    if let time = await self.readiness(of: peer) { try await Task.sleep(until: time + .seconds(15)) }
                    throw Failure.timedOut
                }]) {
                    do { return try await peer.openStream() } catch { throw Failure.authentication }
                }
                guard let control else { throw Failure.timedOut }
                return control
            } catch is Failure where fastFailOnRefused && readiness(of: peer) == nil {
                throw ConnectFailure.transportUnavailable
            }
        }

        /// `watch` can still have the news before it.
        private func readiness(of peer: Peer) -> ContinuousClock.Instant? {
            if readyAt == nil, peer.state == .ready { readyAt = .now }
            return readyAt
        }

        private func sendEvents(to control: Channel) async throws {
            for await event in events.items {
                try await control.send(Data(bigEndian: UInt32(event.count)) + event)
                events.sent()
            }
        }

        private func receive(_ channel: Channel, _ onFrame: Frame) async {
            do {
                guard let head = try await channel.read(4)?.bigEndian(UInt32.self) else { return }
                switch head {
                case gopMagic:
                    // Frames of an older GOP are stale as soon as a newer one starts.
                    guard let id = try await channel.read(4)?.bigEndian(UInt32.self), id > newestGOP else { return }
                    newestGOP = id
                    while let frame = try await record(from: channel) {
                        guard id == newestGOP else { return }
                        onFrame(frame)
                    }
                case auxMagic:
                    if let frame = try await record(from: channel) { onFrame(frame) }
                default:
                    guard let low = try await channel.read(4)?.bigEndian(UInt32.self) else { return }
                    let id = UInt64(head) << 32 | UInt64(low)
                    guard id > newestFrame, let frame = try await record(from: channel), id > newestFrame else { return }
                    newestFrame = id
                    onFrame(frame)
                }
            } catch Failure.invalidRecord {
                outbox.submit(.fail(.invalidRecord))
            } catch {}  // Only this stream ended.
        }

        /// Nil at the end of the stream.
        private func record(from channel: Channel) async throws -> Data? {
            guard let size = try await channel.read(4)?.bigEndian(UInt32.self) else { return nil }
            guard size > 0, size <= maximumFrameBytes else { throw Failure.invalidRecord }
            return try await channel.read(Int(size))
        }

        // MARK: Both

        private func open(_ control: Channel) { self.control = control }

        private static func states(of peer: Peer) -> AsyncStream<Peer.State> {
            let (states, writer) = AsyncStream<Peer.State>.makeStream()
            peer.onStateUpdate { _, state in writer.yield(state) }
            return states
        }

        /// Returns when the peer closes an authenticated connection.
        private func watch(_ states: AsyncStream<Peer.State>, fastFailOnRefused: Bool = false) async throws {
            for await state in states {
                switch state {
                case .ready: readyAt = readyAt ?? .now
                case .waiting(.posix(.ECONNREFUSED)), .waiting(.posix(.ENETUNREACH)),
                     .waiting(.posix(.EHOSTUNREACH)), .waiting(.posix(.ECONNRESET)):
                    if fastFailOnRefused && readyAt == nil { throw ConnectFailure.transportUnavailable }
                case .failed(let error):
                    if fastFailOnRefused && readyAt == nil { throw ConnectFailure.transportUnavailable }
                    guard control != nil else { throw Failure.authentication }
                    if error == .posix(.ENOTCONN) { return }
                    throw error
                case .cancelled:
                    guard control != nil else { throw Failure.authentication }
                    return
                default: break
                }
            }
        }

        /// Any network error before the end of `body` means that the peer has not proved the key.
        private static func authenticate(_ body: () async throws -> Void) async throws {
            do { try await body() } catch { throw Failure.authentication }
        }

        private static func challenge() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

        private static func certificate(of peer: Peer) -> Data? {
            var digest: Data?
            _ = sec_protocol_metadata_access_peer_certificate_chain(peer.securityProtocolMetadata) { certificate in
                guard digest == nil else { return }
                let certificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
                digest = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
            }
            return digest
        }

        private static func proof(_ transcript: Data, role: String, _ secret: SymmetricKey) -> Data {
            Data(HMAC<SHA256>.authenticationCode(
                for: Data("SwiftalPreview/quic/v1/\(role)".utf8) + transcript,
                using: secret
            ))
        }

        private static func verify(_ proof: Data, _ transcript: Data, role: String, _ secret: SymmetricKey) throws {
            guard HMAC<SHA256>.isValidAuthenticationCode(
                proof,
                authenticating: Data("SwiftalPreview/quic/v1/\(role)".utf8) + transcript,
                using: secret
            ) else {
                throw Failure.authentication
            }
        }
    }
}

private extension Data {
    init<Value: FixedWidthInteger>(bigEndian value: Value) {
        self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    func bigEndian<Value: FixedWidthInteger>(_: Value.Type) -> Value {
        reduce(0) { ($0 << 8) | Value($1) }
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
