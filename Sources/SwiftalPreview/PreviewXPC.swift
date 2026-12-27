#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import XPC

/// The service never receives a source string, a file path or the encryption key.
@objc(SwiftalPreviewMailboxV1)
public protocol PreviewMailboxProtocol {
    func deposit(_ ciphertext: Data, verifier: Data, reply: @escaping @Sendable (Bool) -> Void)
    func redeem(_ proof: Data, reply: @escaping @Sendable (Data?) -> Void)
    func processID(_ reply: @escaping @Sendable (Int32) -> Void)
}

public enum PreviewXPC {
    public enum Failure: LocalizedError, Equatable {
        case unavailable, busy, noMatch, timedOut

        public var errorDescription: String? {
            switch self {
            case .unavailable: "The local XPC preview service is unavailable."
            case .busy: "A preview is waiting for collection. Receive it or wait for it to expire."
            case .noMatch: "The key does not match, or the preview has expired or been collected."
            case .timedOut: "The local XPC request timed out."
            }
        }
    }

    /// Call from the embedded XPC service's main entry point only.
    public static func runService() -> Never {
        let listener = NSXPCListener.service()
        let mailbox = PreviewMailbox(keepAlive: true)
        listener.delegate = mailbox
        withExtendedLifetime(mailbox) { listener.resume() }
        fatalError("The XPC service listener unexpectedly returned.")
    }

    @MainActor
    public static func share(source: String, serviceName: String) async throws -> String {
        try await share(source: source) { try connect(serviceName) }
    }

    @MainActor
    public static func receive(key: String, serviceName: String) async throws -> String {
        try await receive(key: key) { try connect(serviceName) }
    }

    /// Share the endpoint with an existing trusted peer over its XPC connection.
    /// Keep this object alive until both peers finish. No global name is registered.
    public final class LocalMailbox {
        private let listener = NSXPCListener.anonymous()
        private let mailbox: PreviewMailbox
        public var endpoint: NSXPCListenerEndpoint { listener.endpoint }

        public convenience init() { self.init(lifetime: .seconds(120)) }

        init(lifetime: Duration) {
            mailbox = PreviewMailbox(lifetime: lifetime)
            listener.delegate = mailbox
            listener.activate()
        }

        deinit { listener.invalidate() }
    }

    @MainActor
    public static func share(source: String, endpoint: NSXPCListenerEndpoint) async throws -> String {
        try await share(source: source) { NSXPCConnection(listenerEndpoint: endpoint) }
    }

    @MainActor
    public static func receive(key: String, endpoint: NSXPCListenerEndpoint) async throws -> String {
        try await receive(key: key) { NSXPCConnection(listenerEndpoint: endpoint) }
    }

    /// A diagnostic handshake with the actual remote process.
    @MainActor
    public static func servicePID(serviceName: String) async throws -> Int32 {
        try await Request<Int32>(connect(serviceName)).run { proxy, reply in
            proxy.processID(reply)
        }
    }

    private static func connect(_ name: String) throws -> NSXPCConnection {
        guard !name.isEmpty, !name.utf8.contains(0) else { throw Failure.unavailable }
        return NSXPCConnection(serviceName: name)
    }

    // This proof is specific to XPC and to one fresh envelope key. The service
    // receives only its hash on deposit, then the proof itself on collection.
    private static func proof(_ key: String) throws -> Data {
        let domain = Data("SwiftalPreview/xpc/redeem/v1".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: domain, using: try PreviewTransfer.decode(key)))
    }

    @MainActor
    private static func share(source: String, connection: () throws -> NSXPCConnection) async throws -> String {
        try Task.checkCancellation()
        let sealed = try PreviewTransfer.seal(source: source)
        let verifier = Data(SHA256.hash(data: try proof(sealed.key)))
        let accepted = try await Request<Bool>(connection()).run { proxy, reply in
            proxy.deposit(sealed.ciphertext, verifier: verifier, reply: reply)
        }
        guard accepted else { throw Failure.busy }
        return sealed.key
    }

    @MainActor
    private static func receive(key: String, connection: () throws -> NSXPCConnection) async throws -> String {
        try Task.checkCancellation()
        let token = try proof(key)
        let result = try await Request<Data?>(connection()).run { proxy, reply in
            proxy.redeem(token, reply: reply)
        }
        guard let result else { throw Failure.noMatch }
        return try PreviewTransfer.open(result, key: key)
    }

    /// One connection and one continuation for each request. All terminal events
    /// are serialized on the main actor, including interruption and cancellation.
    @MainActor
    private final class Request<Value: Sendable> {
        let connection: NSXPCConnection
        var pending: CheckedContinuation<Value, any Error>?
        var timeout: Task<Void, Never>?

        init(_ connection: NSXPCConnection) { self.connection = connection }

        func run(_ send: (any PreviewMailboxProtocol, @escaping @Sendable (Value) -> Void) -> Void) async throws -> Value {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    pending = continuation
                    timeout = Task {
                        try? await Task.sleep(for: .seconds(8))
                        if !Task.isCancelled { finish(.failure(Failure.timedOut)) }
                    }
                    let unavailable: @Sendable () -> Void = { [weak self] in
                        Task { @MainActor in self?.finish(.failure(Failure.unavailable)) }
                    }
                    connection.remoteObjectInterface = NSXPCInterface(with: PreviewMailboxProtocol.self)
                    connection.invalidationHandler = unavailable
                    connection.interruptionHandler = unavailable
                    connection.activate()
                    let remote = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in unavailable() }
                    guard let proxy = remote as? any PreviewMailboxProtocol else {
                        finish(.failure(Failure.unavailable))
                        return
                    }
                    send(proxy) { [weak self] value in
                        Task { @MainActor in self?.finish(.success(value)) }
                    }
                }
            } onCancel: {
                Task { @MainActor in self.finish(.failure(CancellationError())) }
            }
        }

        private func finish(_ result: Result<Value, any Error>) {
            guard let pending else { return }
            self.pending = nil
            timeout?.cancel()
            timeout = nil
            connection.invalidate()
            pending.resume(with: result)
        }
    }
}

/// All connections to this listener share a single slot. XPC calls it on any thread.
final class PreviewMailbox: NSObject, NSXPCListenerDelegate, PreviewMailboxProtocol, Sendable {
    /// The actor protects the complete check-and-remove operation, including expiry and service retention.
    private actor Slot {
        private struct Entry {
            let ciphertext: Data
            let verifier: Data
            let deadline: ContinuousClock.Instant
        }
        private let keepAlive: Bool
        private let lifetime: Duration
        private var entry: Entry?
        private var timer: Task<Void, Never>?

        init(keepAlive: Bool, lifetime: Duration) {
            self.keepAlive = keepAlive
            self.lifetime = lifetime
        }

        func deposit(_ ciphertext: Data, verifier: Data) -> Bool {
            discardExpired()
            guard entry == nil, verifier.count == 32, ciphertext.count > 28,
                  ciphertext.count <= PreviewTransfer.maximumCiphertextBytes else { return false }
            if keepAlive { xpc_transaction_begin() }
            let deadline = ContinuousClock.now.advanced(by: lifetime)
            entry = Entry(ciphertext: ciphertext, verifier: verifier, deadline: deadline)
            timer = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                await self?.discardExpired()
            }
            return true
        }

        func redeem(_ proof: Data) -> Data? {
            discardExpired()
            guard let entry, proof.count == 32,
                  SHA256.hash(data: proof) == entry.verifier else { return nil }
            clear()
            return entry.ciphertext
        }

        private func discardExpired() {
            if let entry, entry.deadline <= .now { clear() }
        }

        private func clear() {
            entry = nil
            timer?.cancel()
            timer = nil
            if keepAlive { xpc_transaction_end() }
        }
    }

    private let slot: Slot

    init(keepAlive: Bool = false, lifetime: Duration = .seconds(120)) {
        slot = Slot(keepAlive: keepAlive, lifetime: lifetime)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: PreviewMailboxProtocol.self)
        connection.exportedObject = self
        connection.activate()
        return true
    }

    func processID(_ reply: @escaping @Sendable (Int32) -> Void) {
        reply(getpid())
    }

    func deposit(_ ciphertext: Data, verifier: Data, reply: @escaping @Sendable (Bool) -> Void) {
        Task { reply(await slot.deposit(ciphertext, verifier: verifier)) }
    }

    func redeem(_ proof: Data, reply: @escaping @Sendable (Data?) -> Void) {
        Task { reply(await slot.redeem(proof)) }
    }
}
#endif
