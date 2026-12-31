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

extension Text {
    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? {
        var font = context.font
        if let tracking = context.tracking { font.tracking = tracking }
        return TextNode(
            id: context.nodeID(.text),
            text: content, spans: spans,
            font: font,
            color: context.foreground,
            alignment: context.textAlignment,
            lineLimit: context.lineLimit ?? lineLimit,
            truncationMode: context.truncationMode ?? truncationMode,
            minimumScaleFactor: context.minimumScaleFactor,
            sizer: context.sizer
        )
    }
}

/// Fixed-width numeric text bound to a `GPUNumericStream`.
///
/// Layout measures a fixed box once (`maxSlots * cellAdvance` by font line height) so live value updates
/// through `stream.set(...)` swap pre-warmed glyph quads in place with zero layout passes and zero CoreText shaping.
public struct NumericText: SwiftalView {
    public typealias Body = Never
    public let stream: GPUNumericStream
    public let maxSlots: Int
    public let slotAdvance: Float
    public let charset: String

    public init(
        _ stream: GPUNumericStream,
        maxSlots: Int? = nil,
        slotAdvance: Float = 0,
        charset: String = GPUNumericStream.telemetryCharset
    ) {
        self.stream = stream
        self.maxSlots = max(1, maxSlots ?? stream.maxSlots)
        self.slotAdvance = max(0, slotAdvance)
        self.charset = charset
    }
}

extension NumericText {
    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? {
        var font = context.font
        if let tracking = context.tracking { font.tracking = tracking }
        return NumericTextNode(
            id: context.nodeID(.numericText),
            stream: stream,
            maxSlots: maxSlots,
            slotAdvance: slotAdvance,
            charset: charset,
            font: font,
            color: context.foreground,
            alignment: context.textAlignment,
            sizer: context.sizer
        )
    }
}
