import SwiftalCore

/// Text measured through the engine's `TextMeasurer` and emitted as a `TextRun`.
///
/// Colour, font and alignment come from `.foregroundColor(_:)`, `.font(_:)` and
/// `.multilineTextAlignment(_:)` (defaults: `.text`, `.body`, `.leading`).
public struct Text: SwiftalView {
    public typealias Body = Never
    public let content: String

    public init(_ content: String) {
        self.content = content
    }
}

extension Text: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        var font = context.font
        if let tracking = context.tracking { font.tracking = tracking }
        nodes.append(TextNode(
            id: context.nodeID(.text),
            text: content,
            font: font,
            color: context.foreground,
            alignment: context.textAlignment,
            measurer: context.measurer
        ))
    }
}
