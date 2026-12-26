import Foundation
import XcodeKit

struct PreviewEdit {
    enum Failure: LocalizedError {
        case notSwift, invalidSelection

        var errorDescription: String? {
            switch self {
            case .notSwift: "Open a Swift source file to preview a Swiftal view."
            case .invalidSelection: "Select one Swiftal view name or initializer, such as Dashboard or Dashboard(model: .sample)."
            }
        }
    }

    let source: String
    let selection: XCSourceTextRange

    init(source: String, selections: [XCSourceTextRange]) throws {
        let newline = source.contains("\r\n") ? "\r\n" : "\n"
        let lines = source.components(separatedBy: newline)
        func offset(_ position: XCSourceTextPosition) throws -> Int {
            guard lines.indices.contains(position.line),
                  (0...lines[position.line].utf16.count).contains(position.column) else {
                throw Failure.invalidSelection
            }
            return lines.prefix(position.line).reduce(position.column) { $0 + $1.utf16.count + newline.utf16.count }
        }
        guard selections.count == 1, let range = selections.first else { throw Failure.invalidSelection }
        let start = try offset(range.start)
        let end = try offset(range.end)
        guard start < end, let indices = Range(NSRange(location: start, length: end - start), in: source)
        else { throw Failure.invalidSelection }
        let text = source[indices].trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        let root: String
        if let declaration = text.prefixMatch(of: /^(?:(?:private|fileprivate|internal|public|final)\s+)*(?:struct|class)\s+([\p{L}_][\p{L}\p{N}_]*)\s*:\s*(?:Swiftal\.)?SwiftalView\b/) {
            name = String(declaration.1)
            root = name + "()"
        } else if let call = text.wholeMatch(of: /([\p{L}_][\p{L}\p{N}_]*(?:\.[\p{L}_][\p{L}\p{N}_]*)*)(\(.*\))?/) {
            if let arguments = call.2 { try Self.validateArguments(arguments) }
            name = String(call.1)
            root = call.2 == nil ? name + "()" : text
        } else {
            throw Failure.invalidSelection
        }

        let prefix = "#Preview(\"Swiftal · "
        let title = prefix + name + "\""
        func selectName(line: Int, indent: Int) -> XCSourceTextRange {
            let column = indent + prefix.utf16.count
            return XCSourceTextRange(start: .init(line: line, column: column),
                                     end: .init(line: line, column: column + name.utf16.count))
        }
        if let existing = lines.firstIndex(where: { $0.drop(while: \.isWhitespace).hasPrefix(title) }) {
            self.source = source
            selection = selectName(line: existing, indent: lines[existing].prefix(while: \.isWhitespace).utf16.count)
            return
        }

        // Xcode's preview thunk imports SwiftUI. Scoped imports keep Swiftal's DSL names unambiguous.
        let imports = """
        #if DEBUG
        import struct SwiftUI.Image
        import protocol SwiftUI.PreviewModifier
        import protocol SwiftUI.View
        #if os(macOS)
        import AppKit
        #else
        import UIKit
        #endif
        """
        let still = name.replacingOccurrences(of: ".", with: "") + "Still"
        let block = """
        \(title), traits: .fixedLayout(width: 420, height: 280), .modifier(\(still)())) {
            do {
                return try \(still).host()
            } catch {
                #if os(macOS)
                return NSTextField(wrappingLabelWithString: error.localizedDescription)
                #else
                let label = UILabel()
                label.numberOfLines = 0
                label.text = error.localizedDescription
                return label
                #endif
            }
        }

        private struct \(still): PreviewModifier {
            static func host() throws -> SwiftalHostView {
                try SwiftalHostView(root: \(root)
                    .frame(maxWidth: .infinity, maxHeight: .infinity))
            }

            // Canvas can capture the view before its Metal layer presents a frame.
            static func makeSharedContext() async throws -> CGImage {
                let host = try host()
                let scene = await host.engine.buildScene(viewport: .init(width: 420, height: 280), scale: 2)
                return try await host.metalView.renderer.renderOffscreen(scene: scene)
            }

            func body(content: Content, context: CGImage) -> some View {
                content.background(Image(decorative: context, scale: 2))
            }
        }
        #endif
        """
        let separator = source.hasSuffix(newline) ? "\n" : "\n\n"
        let header = separator + imports + "\n\n"
        self.source = source + (header + block + "\n").replacingOccurrences(of: "\n", with: newline)
        selection = selectName(line: lines.count - 1 + header.count(where: \.isNewline), indent: 0)
    }

    // Reject two calls selected as one range, while allowing nested initializers and string literals.
    private static func validateArguments(_ arguments: Substring) throws {
        var depth = 0
        var quoted = false
        var escaped = false
        for character in arguments.dropFirst().dropLast() {
            if escaped { escaped = false; continue }
            if quoted && character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle(); continue }
            if quoted { continue }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth < 0 { throw Failure.invalidSelection }
        }
        guard depth == 0 && !quoted else { throw Failure.invalidSelection }
    }
}
