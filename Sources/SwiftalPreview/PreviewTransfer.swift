#if canImport(CryptoKit) && canImport(Network)
import CryptoKit
import Foundation
import Network

/// Transfers one UTF-8 document. Receiving cannot write files, build or run code.
@MainActor
public final class PreviewTransfer {
    public nonisolated static let maximumSourceBytes = 1_048_576
    public nonisolated static let maximumCiphertextBytes = maximumSourceBytes + 28
    private nonisolated static let document = Data("SwiftalPreview/source/v1".utf8)
    private nonisolated static let admission = Data("SwiftalPreview/tcp/receiver/v1".utf8)

    public enum Failure: LocalizedError, Equatable {
        case invalidKey, invalidSource, tooLarge, invalidEndpoint, authentication, timedOut

        public var errorDescription: String? {
            switch self {
            case .invalidKey: "Enter the complete 256-bit Base64 transfer key."
            case .invalidSource: "A nonempty UTF-8 source document is required."
            case .tooLarge: "The source exceeds 1 MiB."
            case .invalidEndpoint: "Enter a host name or IP address and a valid TCP port."
            case .authentication: "Check the transfer key and the integrity of the encrypted document."
            case .timedOut: "The transfer timed out."
            }
        }
    }

    /// Transport-independent ChaCha20-Poly1305 envelope. Each call creates a fresh key.
    /// Supply the key through a separate trusted channel.
    public nonisolated static func seal(source: String) throws -> (ciphertext: Data, key: String) {
        guard !source.isEmpty else { throw Failure.invalidSource }
        guard source.utf8.count <= maximumSourceBytes else { throw Failure.tooLarge }
        let key = SymmetricKey(size: .bits256)
        let box = try ChaChaPoly.seal(Data(source.utf8), using: key, authenticating: document)
        return (box.combined, key.withUnsafeBytes { Data($0).base64EncodedString() })
    }

    /// The document has no expiry. Live TCP and XPC rendezvous have their own deadlines.
    public nonisolated static func open(_ ciphertext: Data, key: String) throws -> String {
        guard ciphertext.count <= maximumCiphertextBytes else { throw Failure.tooLarge }
        let secret = try decode(key)
        guard let box = try? ChaChaPoly.SealedBox(combined: ciphertext),
              let bytes = try? ChaChaPoly.open(box, using: secret, authenticating: document)
        else { throw Failure.authentication }
        guard !bytes.isEmpty, let text = String(data: bytes, encoding: .utf8) else { throw Failure.invalidSource }
        return text
    }

    nonisolated static func decode(_ key: String) throws -> SymmetricKey {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 44, let bytes = Data(base64Encoded: value),
              bytes.count == 32, bytes.base64EncodedString() == value else { throw Failure.invalidKey }
        return SymmetricKey(data: bytes)
    }

    /// Call only on explicit user request. The first connection consumes the invitation.
    public static func share(source: String, onReady: @escaping @MainActor @Sendable (UInt16, String) -> Void) async throws {
        try await share(source: source, loopbackOnly: false, onReady: onReady)
    }

    static func share(source: String, loopbackOnly: Bool, waiting: Duration = .seconds(120),
                      onReady: @escaping @MainActor @Sendable (UInt16, String) -> Void) async throws {
        try Task.checkCancellation()
        let sealed = try seal(source: source)
        let secret = try decode(sealed.key)
        let parameters = NWParameters.tcp
        if loopbackOnly {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            parameters.requiredInterfaceType = .loopback
            parameters.acceptLocalOnly = true
        }
        let server = try NWListener(using: parameters)
        server.newConnectionLimit = 1
        let session = PreviewTransfer()
        _ = try await session.run(timeout: waiting) {
            session.listener = server
            server.stateUpdateHandler = { [weak session] state in
                Task { @MainActor in
                    guard let session, let listener = session.listener else { return }
                    switch state {
                    case .ready:
                        guard !session.announced, let port = listener.port else { return }
                        session.announced = true
                        onReady(port.rawValue, sealed.key)
                    case .failed(let error): session.finish(.failure(error))
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak session] peer in
                Task { @MainActor in
                    guard let session, let listener = session.listener else { peer.cancel(); return }
                    session.listener = nil
                    listener.cancel()
                    session.setDeadline(.seconds(30))
                    session.start(peer)
                    session.verifyReceiver(secret, ciphertext: sealed.ciphertext)
                }
            }
            server.start(queue: .main)
        }
    }

    public static func receive(host: String, port: UInt16, key: String) async throws -> String {
        try Task.checkCancellation()
        let secret = try decode(key)
        var address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("["), address.hasSuffix("]") { address = String(address.dropFirst().dropLast()) }
        guard !address.isEmpty, !address.utf8.contains(0), port != 0, let port = NWEndpoint.Port(rawValue: port)
        else { throw Failure.invalidEndpoint }
        // A fresh encrypted empty record proves possession without transmitting the key.
        let proof = try ChaChaPoly.seal(Data(), using: secret, authenticating: admission).combined
        let peer = NWConnection(host: NWEndpoint.Host(address), port: port, using: .tcp)
        let session = PreviewTransfer()
        return try await session.run(timeout: .seconds(30)) {
            session.start(peer)
            peer.send(content: proof, completion: .contentProcessed { [weak session] error in
                Task { @MainActor in
                    if let error { session?.finish(.failure(error)) }
                    else { session?.readDocument(key: key) }
                }
            })
        }
    }

    private var listener: NWListener?
    private var connection: NWConnection?
    private var announced = false
    private var deadline: Task<Void, Never>?
    private var pending: CheckedContinuation<String, any Error>?
    private var buffer = Data()

    private init() {}

    private func run(timeout: Duration, _ start: () -> Void) async throws -> String {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                setDeadline(timeout)
                start()
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func setDeadline(_ duration: Duration) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finish(.failure(Failure.timedOut))
        }
    }

    private func start(_ peer: NWConnection) {
        connection = peer
        peer.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in self?.finish(.failure(error)) }
            }
        }
        peer.start(queue: .main)
    }

    private func verifyReceiver(_ secret: SymmetricKey, ciphertext: Data) {
        connection?.receive(minimumIncompleteLength: 28, maximumLength: 28) { [weak self] data, _, _, error in
            Task { @MainActor in
                guard let self, let peer = self.connection else { return }
                if let error { self.finish(.failure(error)); return }
                guard let data, let box = try? ChaChaPoly.SealedBox(combined: data),
                      let proof = try? ChaChaPoly.open(box, using: secret, authenticating: Self.admission),
                      proof.isEmpty else { self.finish(.failure(Failure.authentication)); return }
                peer.send(content: ciphertext, contentContext: .finalMessage, isComplete: true,
                          completion: .contentProcessed { [weak self] error in
                    Task { @MainActor in
                        if let error { self?.finish(.failure(error)) }
                        else { self?.finish(.success("")) }
                    }
                })
            }
        }
    }

    // EOF terminates one ciphertext. Read at most one extra byte to detect oversized input.
    private func readDocument(key: String) {
        let limit = Self.maximumCiphertextBytes
        connection?.receive(minimumIncompleteLength: 1, maximumLength: limit - buffer.count + 1) {
            [weak self] bytes, _, complete, error in
            Task { @MainActor in
                guard let self, self.pending != nil else { return }
                if let error { self.finish(.failure(error)); return }
                if let bytes { self.buffer.append(bytes) }
                if self.buffer.count > limit { self.finish(.failure(Failure.tooLarge)); return }
                if complete { self.finish(Result { try Self.open(self.buffer, key: key) }) }
                else { self.readDocument(key: key) }
            }
        }
    }

    private func finish(_ result: Result<String, any Error>) {
        guard let pending else { return }
        self.pending = nil
        deadline?.cancel()
        deadline = nil
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        pending.resume(with: result)
    }
}
#endif
