#if os(macOS) || os(iOS)
import CryptoKit
import Foundation
import Network

/// A single explicitly invited peer. Only the embedding view interprets events.
/// This channel has no system input, capture, filesystem, or execution APIs.
@MainActor
public final class PreviewLiveLink {
    public typealias Ready = @MainActor @Sendable (UInt16, String) -> Void
    public typealias Connected = @MainActor @Sendable () -> Void
    public typealias Message = @MainActor @Sendable (Data) -> Void
    public nonisolated static let maximumFrameBytes = 4 * 1024 * 1024
    public nonisolated static let maximumEventBytes = 4096

    public enum Failure: LocalizedError, Equatable {
        case busy, authentication, invalidRecord, overloaded, timedOut
        public var errorDescription: String? {
            switch self {
            case .busy: "This live link already has an active session."
            case .authentication: "Live preview authentication failed."
            case .invalidRecord: "The live preview record is invalid or too large."
            case .overloaded: "The receiver cannot keep up with preview events."
            case .timedOut: "The live preview invitation or session expired."
            }
        }
    }

    /// Takes the commands for the running session. Nil without one.
    private var outbox: AsyncStream<LiveCommand>.Continuation?
    private var isStopped = false
    private let loopbackOnly: Bool
    public init() { loopbackOnly = false }
    package init(loopbackOnly: Bool) { self.loopbackOnly = loopbackOnly }

    public func listen(onReady: @escaping Ready, onConnect: @escaping Connected,
                       onMessage: @escaping Message) async throws {
        try await listen(loopbackOnly: loopbackOnly, onReady: onReady, onConnect: onConnect, onMessage: onMessage)
    }

    package func listen(loopbackOnly: Bool, port: UInt16? = nil, secret: SymmetricKey? = nil,
                waiting: Duration = .seconds(120), lifetime: Duration = .seconds(900),
                onReady: @escaping Ready,
                onPeerAttempt: (@MainActor @Sendable () -> Void)? = nil,
                onConnect: @escaping Connected,
                onMessage: @escaping Message) async throws {
        let secret = secret ?? SymmetricKey(size: .bits256)
        let onReady: Ready = { [weak self] in if self?.isLive == true { onReady($0, $1) } }
        try await hold(Session(isHost: true, secret: secret, lifetime: lifetime), onConnect, onMessage) { run in
            let parameters = NWParameters.listening(loopbackOnly: loopbackOnly, port: port.flatMap { .init(rawValue: $0) })
            let listener = try NetworkListener(using: .parameters(initialParameters: parameters) { TCP() }).newConnectionLimit(1)
            let peer = try await within(waiting, else: Failure.timedOut) {
                try await listener.firstPeer { port in
                    await onReady(port, secret.withUnsafeBytes { Data($0).base64EncodedString() })
                }
            }
            await onPeerAttempt?()
            try await run(peer)
        }
    }

    public func connect(host: String, port: UInt16, key: String, onConnect: @escaping Connected,
                        onMessage: @escaping Message) async throws {
        let host = try NWEndpoint.peer(host: host, port: port)
        let session = Session(isHost: false, secret: try PreviewTransfer.decode(key), lifetime: .seconds(900))
        try await hold(session, onConnect, onMessage) { run in
            try await run(NetworkConnection(to: host) { TCP() })
        }
    }

    /// Runs one session until it ends, fails or stops. `body` finds the peer and passes it on.
    private func hold(
        _ session: Session, _ onConnect: @escaping Connected, _ onMessage: @escaping Message,
        _ body: @escaping @Sendable (_ run: @Sendable (NetworkConnection<TCP>) async throws -> Void) async throws -> Void
    ) async throws {
        guard outbox == nil else { throw Failure.busy }
        try Task.checkCancellation()
        let (commands, outbox) = AsyncStream<LiveCommand>.outbox()
        self.outbox = outbox
        isStopped = false
        defer {
            outbox.finish()
            self.outbox = nil
        }
        _ = try await racing([{ try await session.accept(commands) }]) { [weak self] in
            try await body { peer in
                try await session.run(peer, onConnect: { if self?.isLive == true { onConnect() } },
                                      onMessage: { if self?.isLive == true { onMessage($0) } })
            }
        }
    }

    /// False for a call that was on its way at the moment of the stop.
    private var isLive: Bool { !isStopped && !Task.isCancelled }

    /// Messages sent outside the authenticated interval have no effect.
    public func send(_ data: Data) { outbox?.submit(.message(data)) }
    /// Nil without a session.
    package var video: VideoSender? { outbox.map(VideoSender.init) }
    public func stop() {
        isStopped = true
        outbox?.submit(.stop)
    }

    /// Sends video of one session from any thread. It has no effect after the session.
    package struct VideoSender: Sendable {
        fileprivate let outbox: AsyncStream<LiveCommand>.Continuation

        /// `onDrop` runs when the peer was too slow and the next frame has to be a keyframe.
        package func send(_ packet: Data, isKeyframe: Bool, onDrop: (@Sendable () -> Void)? = nil) {
            outbox.submit(.video(packet, isKeyframe: isKeyframe, onDrop: onDrop))
        }
        package func sendAuxiliary(_ packet: Data) { outbox.submit(.auxiliary(packet)) }
    }

    private actor Session {
        private let isHost: Bool
        private let secret: SymmetricKey
        private let lifetime: Duration
        private var isAuthenticated = false
        private var queue = LiveQueue<Data>()
        /// The peer cannot decode a frame after a dropped one before the next keyframe.
        private var needsKeyframe = false

        init(isHost: Bool, secret: SymmetricKey, lifetime: Duration) {
            self.isHost = isHost
            self.secret = secret
            self.lifetime = lifetime
        }

        /// Returns at `stop()`.
        func accept(_ commands: AsyncStream<LiveCommand>) async throws {
            for await command in commands {
                switch command {
                case .stop: return
                case .fail(let failure): throw failure
                case _ where !isAuthenticated: break
                case .message(let data):
                    guard !data.isEmpty, data.count <= (isHost ? maximumFrameBytes : maximumEventBytes)
                    else { throw Failure.invalidRecord }
                    if isHost { queue.removeWaiting() }
                    guard queue.waiting.count < 256 else { throw Failure.overloaded }
                    queue.add(data)
                case .video(let data, let isKeyframe, let onDrop):
                    guard !data.isEmpty, data.count <= maximumFrameBytes else { throw Failure.invalidRecord }
                    if isKeyframe {
                        queue.removeWaiting()
                        needsKeyframe = false
                    } else if needsKeyframe {
                        continue
                    } else if queue.waiting.count >= 60 {
                        queue.removeWaiting()
                        needsKeyframe = true
                        onDrop?()
                        continue
                    }
                    queue.add(data)
                case .auxiliary(let data):
                    guard !data.isEmpty, data.count <= maximumFrameBytes, queue.waiting.count < 64 else { continue }
                    queue.add(data)
                }
            }
            // The outbox is full.
            try Task.checkCancellation()
            throw Failure.overloaded
        }

        func run(_ peer: NetworkConnection<TCP>, onConnect: @escaping Connected, onMessage: @escaping Message) async throws {
            let transcript = try await within(.seconds(15), else: Failure.timedOut) { try await self.authenticate(peer) }
            isAuthenticated = true
            await onConnect()
            try await within(lifetime, else: Failure.timedOut) {
                _ = try await racing([{ try await self.send(to: peer, transcript) }]) {
                    try await self.receive(from: peer, transcript, onMessage)
                }
            }
        }

        private func authenticate(_ peer: NetworkConnection<TCP>) async throws -> Data {
            let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            func read(_ count: Int) async throws -> Data {
                guard let bytes = try await peer.read(count) else { throw Failure.authentication }
                return bytes
            }
            if isHost {
                try await peer.send(challenge)
                let response = try await read(64)
                let transcript = challenge + response.prefix(32)
                try verify(response.suffix(32), transcript: transcript, role: "viewer")
                try await peer.send(proof(transcript, role: "host"))
                return transcript
            }
            let transcript = try await read(32) + challenge
            try await peer.send(challenge + proof(transcript, role: "viewer"))
            try verify(try await read(32), transcript: transcript, role: "host")
            return transcript
        }

        private func proof(_ transcript: Data, role: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(
                for: Data("SwiftalPreview/live/v1/\(role)".utf8) + transcript, using: secret))
        }

        private func verify(_ proof: Data, transcript: Data, role: String) throws {
            guard HMAC<SHA256>.isValidAuthenticationCode(proof,
                authenticating: Data("SwiftalPreview/live/v1/\(role)".utf8) + transcript, using: secret)
            else { throw Failure.authentication }
        }

        private func send(to peer: NetworkConnection<TCP>, _ transcript: Data) async throws {
            var records = LiveRecords(secret: secret, transcript: transcript, frames: isHost)
            for await data in queue.items {
                try await peer.send(records.seal(data))
                queue.sent()
            }
        }

        /// Returns when the peer closes the connection between two records.
        private func receive(from peer: NetworkConnection<TCP>, _ transcript: Data, _ onMessage: Message) async throws {
            var records = LiveRecords(secret: secret, transcript: transcript, frames: !isHost)
            while let header = try await peer.read(4) {
                let size = header.reduce(0) { ($0 << 8) | Int($1) }
                guard size > 0, size <= (isHost ? maximumEventBytes : maximumFrameBytes) else { throw Failure.invalidRecord }
                guard let sealed = try await peer.read(size + 16) else { throw Failure.authentication }
                await onMessage(try records.open(header: header, sealed: sealed))
            }
        }
    }
}

/// A direction-specific key binds both random challenges. Each side independently
/// tracks the next nonce, so reordering, reflection and replay fail authentication.
package struct LiveRecords {
    private let key: SymmetricKey
    private var sequence: UInt64 = 0

    package init(secret: SymmetricKey, transcript: Data, frames: Bool) {
        let direction = frames ? "frame" : "event"
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: transcript,
            info: Data("SwiftalPreview/live/v1/\(direction)".utf8), outputByteCount: 32)
    }

    private func nonce() throws -> ChaChaPoly.Nonce {
        guard sequence < .max else { throw PreviewLiveLink.Failure.invalidRecord }
        return try ChaChaPoly.Nonce(data: Data(count: 4) + withUnsafeBytes(of: sequence.bigEndian) { Data($0) })
    }

    package mutating func seal(_ bytes: Data) throws -> Data {
        let header = withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) }
        let box = try ChaChaPoly.seal(bytes, using: key, nonce: nonce(), authenticating: header)
        sequence += 1
        return header + box.ciphertext + box.tag
    }

    package mutating func open(header: Data, sealed: Data) throws -> Data {
        guard sealed.count > 16,
              let box = try? ChaChaPoly.SealedBox(nonce: nonce(), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let bytes = try? ChaChaPoly.open(box, using: key, authenticating: header)
        else { throw PreviewLiveLink.Failure.authentication }
        sequence += 1
        return bytes
    }
}
#endif
