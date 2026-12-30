import Foundation

/// Parsed display text. Ranges use the UTF-16 coordinates consumed by Core Text.
package struct Markdown {
    package struct Span: Hashable, Sendable {
        let range: NSRange
        let heading: Int?
        let bold, italic, code: Bool

        func font(relativeTo base: FontSpec) -> FontSpec {
            var font = base
            if let heading {
                font.size *= max(1, 1.9 - Float(heading) * 0.15)
            }
            if heading != nil || bold { font.weight = .bold }
            if italic { font.italic = true }
            if code {
                font.family = nil
                font.design = .default
                font.monospaced = true
            }
            return font
        }
    }

    package private(set) var text = ""
    package private(set) var spans: [Span] = []

    package init(_ source: String) {
        #if os(Windows)
        // Windows Foundation lacks AttributedString's Markdown parser.
        text = source
        #else
        guard let parsed = try? AttributedString(markdown: source) else {
            text = source
            return
        }
        var previousBlock: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first?.identity
            var heading: Int?
            var codeBlock = false
            var marker = ""
            for component in components {
                switch component.kind {
                case .header(let level): heading = level
                case .codeBlock: codeBlock = true
                case .listItem(let ordinal): marker = "\(ordinal). "
                case .unorderedList: if !marker.isEmpty { marker = "• " }
                case .blockQuote: marker = "│ " + marker
                default: break
                }
            }
            if text.isEmpty || block != previousBlock {
                if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
                text += marker
            }
            previousBlock = block
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.lineBreak) || intent.contains(.softBreak) {
                text += "\n"
                continue
            }
            let start = text.utf16.count
            text.unicodeScalars.append(contentsOf: parsed[run.range].unicodeScalars)
            let bold = intent.contains(.stronglyEmphasized)
            let italic = intent.contains(.emphasized)
            let code = codeBlock || intent.contains(.code)
            if heading != nil || bold || italic || code {
                spans.append(Span(range: NSRange(location: start, length: text.utf16.count - start),
                                  heading: heading, bold: bold, italic: italic, code: code))
            }
        }
        #endif
    }
}
