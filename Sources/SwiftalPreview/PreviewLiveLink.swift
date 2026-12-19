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

    private var session: Session?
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
        guard session == nil else { throw Failure.busy }
        try Task.checkCancellation()
        let parameters = NWParameters.tcp
        let nwPort: NWEndpoint.Port? = port.flatMap { NWEndpoint.Port(rawValue: $0) }
        if loopbackOnly {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort ?? .any)
            parameters.requiredInterfaceType = .loopback
            // Simulator treats its own TCP client as external to this filter.
            // Both the listener endpoint and interface remain loopback-only.
            #if !targetEnvironment(simulator)
            parameters.acceptLocalOnly = true
            #endif
        }
        let listener: NWListener
        if !loopbackOnly, let nwPort {
            listener = try NWListener(using: parameters, on: nwPort)
        } else {
            listener = try NWListener(using: parameters)
        }
        listener.newConnectionLimit = 1
        let active = Session(isHost: true, secret: secret ?? SymmetricKey(size: .bits256),
                             lifetime: lifetime, peerAttempt: onPeerAttempt,
                             connected: onConnect, message: onMessage)
        session = active
        defer { session = nil }
        try await active.run(timeout: waiting) { active.listen(listener, ready: onReady) }
    }

    public func connect(host: String, port: UInt16, key: String, onConnect: @escaping Connected,
                        onMessage: @escaping Message) async throws {
        guard session == nil else { throw Failure.busy }
        try Task.checkCancellation()
        var address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("["), address.hasSuffix("]") { address = String(address.dropFirst().dropLast()) }
        guard !address.isEmpty, !address.utf8.contains(0), port != 0, let port = NWEndpoint.Port(rawValue: port)
        else { throw PreviewTransfer.Failure.invalidEndpoint }
        let active = Session(isHost: false, secret: try PreviewTransfer.decode(key),
                             lifetime: .seconds(900), peerAttempt: nil,
                             connected: onConnect, message: onMessage)
        session = active
        defer { session = nil }
        try await active.run(timeout: .seconds(15)) {
            active.start(NWConnection(host: NWEndpoint.Host(address), port: port, using: .tcp))
        }
    }

    /// Messages sent outside the authenticated interval have no effect.
    public func send(_ data: Data) { session?.enqueue(data) }
    package func sendVideoFrame(_ data: Data, isKeyframe: Bool, onDrop: (() -> Void)? = nil) {
        session?.enqueueVideoFrame(data, isKeyframe: isKeyframe, onDrop: onDrop)
    }
    package func sendAuxiliaryFrame(_ data: Data) {
        session?.enqueueAuxiliaryFrame(data)
    }
    public func stop() { session?.finish(.success(())) }

    @MainActor
    private final class Session {
        let isHost: Bool
        let secret: SymmetricKey
        let lifetime: Duration
        let peerAttempt: (@MainActor @Sendable () -> Void)?
        let connected: Connected
        let message: Message
        var listener: NWListener?
        var peer: NWConnection?
        var continuation: CheckedContinuation<Void, any Error>?
        var timeout: Task<Void, Never>?
        var announced = false
        var outgoing: LiveRecords?
        var incoming: LiveRecords?
        var sending = false
        var videoDropUntilKeyframe = false
        var queue: [Data] = []
        var buffer = Data()

        init(isHost: Bool, secret: SymmetricKey, lifetime: Duration,
             peerAttempt: (@MainActor @Sendable () -> Void)?,
             connected: @escaping Connected, message: @escaping Message) {
            self.isHost = isHost
            self.secret = secret
            self.lifetime = lifetime
            self.peerAttempt = peerAttempt
            self.connected = connected
            self.message = message
        }

        func run(timeout: Duration, start: () -> Void) async throws {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    deadline(timeout)
                    start()
                }
            } onCancel: {
                Task { @MainActor in self.finish(.failure(CancellationError())) }
            }
        }

        func deadline(_ duration: Duration) {
            timeout?.cancel()
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: duration) } catch { return }
                if !Task.isCancelled { self?.finish(.failure(Failure.timedOut)) }
            }
        }

        func listen(_ server: NWListener, ready: @escaping Ready) {
            listener = server
            server.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, let listener = self.listener else { return }
                    switch state {
                    case .ready:
                        guard !self.announced, let port = listener.port else { return }
                        self.announced = true
                        ready(port.rawValue, self.secret.withUnsafeBytes { Data($0).base64EncodedString() })
                    case .failed(let error): self.finish(.failure(error))
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] peer in
                Task { @MainActor in
                    guard let self, let listener = self.listener else { peer.cancel(); return }
                    self.listener = nil
                    listener.cancel()
                    self.peerAttempt?()
                    self.deadline(.seconds(15))
                    self.start(peer)
                }
            }
            server.start(queue: .main)
        }

        func start(_ peer: NWConnection) {
            self.peer = peer
            peer.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    Task { @MainActor in self?.finish(.failure(error)) }
                }
            }
            peer.start(queue: .main)
            let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            if isHost {
                write(challenge) {
                    self.read(64) { response in
                        let transcript = challenge + response.prefix(32)
                        try self.verify(response.suffix(32), transcript: transcript, role: "viewer")
                        self.write(self.proof(transcript, role: "host")) { self.activate(transcript) }
                    }
                }
            } else {
                read(32) { hostChallenge in
                    let transcript = hostChallenge + challenge
                    self.write(challenge + self.proof(transcript, role: "viewer")) {
                        self.read(32) { response in
                            try self.verify(response, transcript: transcript, role: "host")
                            self.activate(transcript)
                        }
                    }
                }
            }
        }

        func proof(_ transcript: Data, role: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(
                for: Data("SwiftalPreview/live/v1/\(role)".utf8) + transcript, using: secret))
        }

        func verify(_ proof: Data, transcript: Data, role: String) throws {
            guard HMAC<SHA256>.isValidAuthenticationCode(proof,
                authenticating: Data("SwiftalPreview/live/v1/\(role)".utf8) + transcript, using: secret)
            else { throw Failure.authentication }
        }

        func activate(_ transcript: Data) {
            outgoing = LiveRecords(secret: secret, transcript: transcript, frames: isHost)
            incoming = LiveRecords(secret: secret, transcript: transcript, frames: !isHost)
            deadline(lifetime)
            connected()
            readHeader()
        }

        func readHeader() {
            read(4, allowEOF: true) { header in
                let size = header.reduce(0) { ($0 << 8) | Int($1) }
                let limit = self.isHost ? maximumEventBytes : maximumFrameBytes
                guard size > 0, size <= limit else { throw Failure.invalidRecord }
                self.read(size + 16) { sealed in
                    guard let plain = try self.incoming?.open(header: header, sealed: sealed)
                    else { throw Failure.authentication }
                    self.message(plain)
                    self.readHeader()
                }
            }
        }

        func enqueue(_ data: Data) {
            guard outgoing != nil, continuation != nil else { return }
            guard !data.isEmpty, data.count <= (isHost ? maximumFrameBytes : maximumEventBytes)
            else { finish(.failure(Failure.invalidRecord)); return }
            if isHost { queue.removeAll(keepingCapacity: true) }
            guard queue.count < 256 else { finish(.failure(Failure.overloaded)); return }
            queue.append(data)
            flush()
        }

        func enqueueVideoFrame(_ data: Data, isKeyframe: Bool, onDrop: (() -> Void)?) {
            guard outgoing != nil, continuation != nil else { return }
            guard !data.isEmpty, data.count <= maximumFrameBytes
            else { finish(.failure(Failure.invalidRecord)); return }
            if isKeyframe {
                queue.removeAll(keepingCapacity: true)
                videoDropUntilKeyframe = false
                queue.append(data)
                flush()
            } else {
                if videoDropUntilKeyframe { return }
                if queue.count >= 60 {
                    queue.removeAll(keepingCapacity: true)
                    videoDropUntilKeyframe = true
                    onDrop?()
                    return
                }
                queue.append(data)
                flush()
            }
        }

        func enqueueAuxiliaryFrame(_ data: Data) {
            guard outgoing != nil, continuation != nil else { return }
            guard !data.isEmpty, data.count <= maximumFrameBytes, queue.count < 64 else { return }
            queue.append(data)
            flush()
        }

        func flush() {
            guard !sending, !queue.isEmpty else { return }
            do {
                guard let packet = try outgoing?.seal(queue.removeFirst()) else { return }
                sending = true
                write(packet) {
                    self.sending = false
                    self.flush()
                }
            } catch { finish(.failure(error)) }
        }

        func write(_ bytes: Data, then next: @escaping @MainActor @Sendable () -> Void) {
            peer?.send(content: bytes, completion: .contentProcessed { [weak self] error in
                Task { @MainActor in
                    guard let self, self.continuation != nil else { return }
                    if let error { self.finish(.failure(error)) }
                    else { next() }
                }
            })
        }

        func read(_ count: Int, allowEOF: Bool = false,
                  then next: @escaping @MainActor @Sendable (Data) throws -> Void) {
            let chunk = min(65536, count - buffer.count)
            peer?.receive(minimumIncompleteLength: chunk, maximumLength: chunk) {
                [weak self] data, _, complete, error in
                Task { @MainActor in
                    guard let self, self.continuation != nil else { return }
                    if let error { self.finish(.failure(error)); return }
                    if let data { self.buffer.append(data) }
                    if self.buffer.count == count {
                        let value = self.buffer
                        self.buffer = Data()
                        do { try next(value) } catch { self.finish(.failure(error)) }
                    } else if complete {
                        if allowEOF && self.buffer.isEmpty { self.finish(.success(())) }
                        else { self.finish(.failure(Failure.authentication)) }
                    } else { self.read(count, allowEOF: allowEOF, then: next) }
                }
            }
        }

        func finish(_ result: Result<Void, any Error>) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel()
            timeout = nil
            listener?.cancel()
            listener = nil
            peer?.cancel()
            peer = nil
            videoDropUntilKeyframe = false
            queue.removeAll()
            buffer = Data()
            incoming = nil
            outgoing = nil
            continuation.resume(with: result)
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
