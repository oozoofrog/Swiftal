#if os(macOS) || os(iOS)
import Foundation
import Network

/// A short-lived live view invitation, deliberately distinct from a persistent
/// pairing URL. Parsing never starts a connection or writes a credential.
public struct PreviewInvitation: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let host: String
    public let port: UInt16
    public let key: String

    public var description: String { "PreviewInvitation(redacted)" }
    public var debugDescription: String { description }

    public init?(host: String, port: UInt16, key: String) {
        guard port > 0, (try? PreviewTransfer.decode(key)) != nil, key.utf8.count == 44,
              !host.isEmpty, host.utf8.count <= 253, host.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        if host.contains(":") {
            guard IPv6Address(host) != nil, !host.contains("%") else { return nil }
        } else {
            let name = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !name.isEmpty, name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-"
                    && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }) else { return nil }
        }
        self.host = host
        self.port = port
        self.key = key
    }

    public var text: String { "SWIFTAL-LIVE-1|\(host)|\(port)|\(key)" }

    public init?(text: String) {
        guard text.utf8.count <= 320 else { return nil }
        let parts = text.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "SWIFTAL-LIVE-1",
              let port = UInt16(parts[2]), String(port) == parts[2] else { return nil }
        self.init(host: String(parts[1]), port: port, key: String(parts[3]))
    }
}
#endif
