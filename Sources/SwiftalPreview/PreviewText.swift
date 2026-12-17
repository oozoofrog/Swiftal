#if os(macOS)
import Foundation

/// Printable frames for one-way, store-and-forward or non-IP carriers.
/// The key belongs on a separate trusted channel. No URL, host or clock is required.
public enum PreviewText {
    public enum Failure: LocalizedError {
        case malformed, mixed, missing(Int)
        public var errorDescription: String? {
            switch self {
            case .malformed: "Invalid preview frame."
            case .mixed: "The frames belong to different previews or conflict."
            case .missing(let count): "\(count) preview frames missing."
            }
        }
    }

    private static let size = 720
    private static var limit: Int { (PreviewTransfer.maximumCiphertextBytes + size - 1) / size }
    public static let maximumTextBytes = 3 * 1024 * 1024

    public static func encode(source: String) throws -> (text: String, key: String) {
        let (bytes, key) = try PreviewTransfer.seal(source: source)
        let id = PreviewModule.sha256(bytes).prefix(16)
        let count = (bytes.count + size - 1) / size
        let frames = (0..<count).map { index in
            let part = bytes[(index * size)..<min(bytes.count, (index + 1) * size)]
            return "SV1.\(id).\(index + 1).\(count).\(part.base64EncodedString())"
        }
        return (frames.joined(separator: "\n"), key)
    }

    public static func decode(_ text: String, key: String) throws -> String {
        guard text.utf8.count <= maximumTextBytes else { throw Failure.malformed }
        var pieces: [Int: Data] = [:]
        var group: Substring?
        var total = 0
        for line in text.split(whereSeparator: { $0.isWhitespace }) {
            let fields = line.split(separator: ".", maxSplits: 4)
            guard fields.count == 5, fields[0] == "SV1", fields[1].utf8.count == 16,
                  let n = Int(fields[3]), n > 0, n <= limit,
                  let position = Int(fields[2]), position > 0, position <= n,
                  fields[4].utf8.count <= size * 4 / 3,
                  let part = Data(base64Encoded: String(fields[4])), !part.isEmpty,
                  position == n || part.count == size else { throw Failure.malformed }
            if let group, group != fields[1] || total != n { throw Failure.mixed }
            if let previous = pieces[position], previous != part { throw Failure.mixed }
            group = fields[1]
            total = n
            pieces[position] = part
        }
        guard let group else { throw Failure.malformed }
        guard pieces.count == total else { throw Failure.missing(total - pieces.count) }
        var bytes = Data()
        for position in 1...total {
            guard let part = pieces[position] else { throw Failure.malformed }
            bytes.append(part)
        }
        guard PreviewModule.sha256(bytes).prefix(16) == group else { throw Failure.mixed }
        return try PreviewTransfer.open(bytes, key: key)
    }
}
#endif
