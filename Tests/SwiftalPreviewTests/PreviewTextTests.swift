#if os(macOS)
import Testing
import SwiftalPreview

@Test func previewSurvivesReorderingAndDuplicateDelivery() throws {
    let source = String(repeating: "let 상태 = 🌿\n", count: 290)
    let (body, key) = try PreviewText.encode(source: source)
    let lines = body.split(separator: "\n")
    #expect(lines.count > 2)
    #expect(!body.contains(key))
    let relayed = (Array(lines.reversed()) + lines.prefix(1)).joined(separator: "\r\n")
    #expect(try PreviewText.decode(relayed, key: key) == source)
    #expect(throws: PreviewText.Failure.self) { try PreviewText.decode(String(lines[0]), key: key) }
    let other = try PreviewText.encode(source: source)
    #expect(throws: PreviewText.Failure.self) { try PreviewText.decode(body + "\n" + other.text, key: key) }
    #expect(throws: (any Error).self) { try PreviewText.decode(body, key: other.key) }
}
#endif
