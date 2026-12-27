#if canImport(Network)
import Foundation
import Network

/// Runs `body` and `others` side by side. The first one that ends or throws ends them all.
/// Returns nil if it was not `body`.
func racing<Value: Sendable>(_ others: [@Sendable () async throws -> Void],
                             _ body: @escaping @Sendable () async throws -> Value) async throws -> Value? {
    do {
        let first = try await withThrowingTaskGroup(of: Value?.self) { group in
            defer { group.cancelAll() }
            for other in others {
                group.addTask {
                    try await other()
                    return nil
                }
            }
            group.addTask { try await body() }
            return try await group.next() ?? nil
        }
        try Task.checkCancellation()
        return first
    } catch {
        // A cancelled part can end with an error of its own.
        try Task.checkCancellation()
        throw error
    }
}

/// Throws `failure` if `body` takes longer than `limit`.
func within<Value: Sendable>(_ limit: Duration, else failure: any Error,
                             _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
    let value = try await racing([{
        try await Task.sleep(for: limit)
        throw failure
    }], body)
    guard let value else { throw failure }
    return value
}

/// Keeps a part of `racing` from ending the others.
func untilCancelled() async throws -> Never {
    while true { try await Task.sleep(for: .seconds(3600)) }
}

extension NetworkListener where ApplicationProtocol == TCP {
    /// Gives the port to `ready`, then waits for one peer and refuses all others.
    func firstPeer(ready: @escaping @Sendable (UInt16) async -> Void) async throws -> NetworkConnection<TCP> {
        let ports = ports()
        let (peers, arrival) = AsyncStream<NetworkConnection<TCP>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let peer = try await racing([{ try await self.run { arrival.yield($0) } }]) {
            for await port in ports {
                await ready(port)
                break
            }
            for await peer in peers { return peer }
            throw CancellationError()
        }
        guard let peer else { throw CancellationError() }
        return peer
    }
}

extension NetworkListener where ApplicationProtocol: SendableMetatype {
    /// Gives the port when the listener is ready.
    func ports() -> AsyncStream<UInt16> {
        let (ports, bound) = AsyncStream<UInt16>.makeStream(bufferingPolicy: .bufferingOldest(1))
        onStateUpdate { listener, state in
            if state == .ready, let port = listener.port { bound.yield(port.rawValue) }
        }
        return ports
    }
}

extension NWParameters {
    /// For a listener. A nil port lets the system choose one.
    static func listening(loopbackOnly: Bool, port: NWEndpoint.Port? = nil) -> NWParameters {
        let parameters = NWParameters()
        if loopbackOnly {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port ?? .any)
            parameters.requiredInterfaceType = .loopback
            // Simulator treats its own TCP client as external to this filter.
            // Both the listener endpoint and interface remain loopback-only.
            #if !targetEnvironment(simulator)
            parameters.acceptLocalOnly = true
            #endif
        } else if let port {
            parameters.requiredLocalEndpoint = .hostPort(host: "::", port: port)
        }
        return parameters
    }
}

extension NWEndpoint {
    /// Accepts a host name or an address, also an IPv6 address in brackets.
    static func peer(host: String, port: UInt16) throws -> NWEndpoint {
        var address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("["), address.hasSuffix("]") { address = String(address.dropFirst().dropLast()) }
        guard !address.isEmpty, !address.utf8.contains(0), port != 0, let port = NWEndpoint.Port(rawValue: port)
        else { throw PreviewTransfer.Failure.invalidEndpoint }
        return .hostPort(host: NWEndpoint.Host(address), port: port)
    }
}
#endif

#if os(macOS) || os(iOS)
/// What a client asks of a running session. Any thread can yield one without a wait.
enum LiveCommand: Sendable {
    /// The host sends its newest frame, the viewer an ordered event.
    case message(Data)
    /// `onDrop` runs when the host drops the queued video because the peer is too slow.
    case video(Data, isKeyframe: Bool, onDrop: (@Sendable () -> Void)? = nil)
    case auxiliary(Data)
    case fail(PreviewLiveLink.Failure)
    case stop
}

extension AsyncStream<LiveCommand> {
    /// The session takes each command at once, so many waiting ones mean that it cannot run.
    static func outbox() -> (stream: Self, continuation: Continuation) { makeStream(bufferingPolicy: .bufferingOldest(256)) }
}

extension AsyncStream<LiveCommand>.Continuation {
    /// A command that finds no place ends the outbox. The session gets the ones before it, never one after a gap.
    func submit(_ command: LiveCommand) {
        if case .dropped = yield(command) { finish() }
    }
}

/// Hands one item at a time to the sender. The others wait here, so a newer item can still replace them.
struct LiveQueue<Item: Sendable> {
    private(set) var waiting: [Item] = []
    private var isSending = false
    let items: AsyncStream<Item>
    private let next: AsyncStream<Item>.Continuation

    init() { (items, next) = AsyncStream.makeStream() }

    mutating func add(_ item: Item) {
        if isSending { waiting.append(item) } else {
            isSending = true
            next.yield(item)
        }
    }

    /// Call after each item from `items`.
    mutating func sent() {
        if waiting.isEmpty { isSending = false } else { next.yield(waiting.removeFirst()) }
    }

    mutating func removeWaiting() { waiting.removeAll(keepingCapacity: true) }
}

extension NetworkChannel where ApplicationProtocol: StreamProtocol {
    /// Reads exactly `count` bytes. Returns nil if the peer closed the stream before the first one.
    func read(_ count: Int) async throws -> Data? {
        var bytes = Data()
        while bytes.count < count {
            let rest = count - bytes.count
            var chunk = Data()
            do {
                chunk = try await receive(atLeast: min(rest, 65536), atMost: rest).content
            } catch NWError.posix(.ENODATA), NWError.posix(.ENOTCONN) {}
            if chunk.count == count { return chunk }
            if chunk.isEmpty {
                guard bytes.isEmpty else { throw PreviewLiveLink.Failure.authentication }
                return nil
            }
            if bytes.isEmpty { bytes.reserveCapacity(count) }
            bytes.append(chunk)
        }
        return bytes
    }
}
#endif
