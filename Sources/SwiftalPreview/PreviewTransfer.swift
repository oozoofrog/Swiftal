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
        let listener = try NetworkListener(using: .parameters(initialParameters: .listening(loopbackOnly: loopbackOnly)) {
            TCP()
        }).newConnectionLimit(1)
        let peer = try await within(waiting, else: Failure.timedOut) {
            try await listener.firstPeer { await onReady($0, sealed.key) }
        }
        try await within(.seconds(30), else: Failure.timedOut) {
            guard let data = try? await peer.receive(exactly: 28).content, let box = try? ChaChaPoly.SealedBox(combined: data),
                  let proof = try? ChaChaPoly.open(box, using: secret, authenticating: admission),
                  proof.isEmpty else { throw Failure.authentication }
            try await peer.send(sealed.ciphertext, endOfStream: true)
            // The receiver closes the connection when it has the document. An error means the same here.
            _ = try? await peer.receive(atLeast: 1, atMost: 1)
        }
    }

    public static func receive(host: String, port: UInt16, key: String) async throws -> String {
        try Task.checkCancellation()
        let secret = try decode(key)
        let host = try NWEndpoint.peer(host: host, port: port)
        // A fresh encrypted empty record proves possession without transmitting the key.
        let proof = try ChaChaPoly.seal(Data(), using: secret, authenticating: admission).combined
        return try await within(.seconds(30), else: Failure.timedOut) {
            let peer = NetworkConnection(to: host) { TCP() }
            try await peer.send(proof)
            // EOF terminates one ciphertext. Read at most one extra byte to detect oversized input.
            var document = Data()
            while true {
                let message = try await peer.receive(atMost: maximumCiphertextBytes - document.count + 1)
                document.append(message.content)
                guard document.count <= maximumCiphertextBytes else { throw Failure.tooLarge }
                if message.metadata.endOfStream { return try open(document, key: key) }
            }
        }
    }

    private init() {}
}
#endif
