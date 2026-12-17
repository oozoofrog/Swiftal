import SwiftalCore

/// Text measured through the engine's `TextMeasurer` and emitted as a `TextRun`.
///
/// Colour, font and alignment come from `.foregroundColor(_:)`, `.font(_:)` and
/// `.multilineTextAlignment(_:)` (defaults: `.text`, `.body`, `.leading`).
public struct Text: SwiftalView {
    public typealias Body = Never
    public let content: String
    private var spans: [Markdown.Span] = []

    /// Renders Markdown with the surrounding text style as its base. Links are labels only.
    public init(markdown source: String, lineLimit: Int? = nil, truncationMode: TextTruncationMode = .tail) {
        let parsed = Markdown(source)
        self.init(parsed.text, lineLimit: lineLimit, truncationMode: truncationMode)
        spans = parsed.spans
    }

    public let lineLimit: Int?
    public let truncationMode: TextTruncationMode

    public init(_ content: String, lineLimit: Int? = nil, truncationMode: TextTruncationMode = .tail) {
        self.lineLimit = lineLimit
        self.truncationMode = truncationMode
        self.content = content
    }
}

extension Text: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        var font = context.font
        if let tracking = context.tracking { font.tracking = tracking }
        nodes.append(TextNode(
            id: context.nodeID(.text),
            text: content, spans: spans,
            font: font,
            color: context.foreground,
            alignment: context.textAlignment,
            lineLimit: context.lineLimit ?? lineLimit,
            truncationMode: context.truncationMode ?? truncationMode,
            measurer: context.measurer
        ))
    }
}
