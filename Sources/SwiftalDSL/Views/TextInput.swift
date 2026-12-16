import SwiftalCore

/// Single-line text field. Renders through the GPU glyph atlas while idle (zero AppKit views); on click
/// `SwiftalHostView` overlays a native `NSTextField` / `NSSecureTextField` at the exact frame so IME
/// composition (e.g. Korean), selection, copy / paste, undo and AX editing are fully native.
/// `onChange` fires on every edit, `onCommit` on Return. Both run on the main thread.
public struct TextField: SwiftalView {
    public typealias Body = Never
    public let id: String
    public let text: String
    public let placeholder: String
    public let isSecure: Bool
    public let font: FontSpec
    public let textColor: ColorRGBA
    public let placeholderColor: ColorRGBA
    public let backgroundColor: ColorRGBA
    public let borderColor: ColorRGBA
    public let cornerRadius: Float
    public let onChange: @Sendable (String) -> Void
    public let onCommit: @Sendable (String) -> Void

    public init(id: String, text: String, placeholder: String = "", isSecure: Bool = false, font: FontSpec = .body,
                textColor: ColorRGBA = .text, placeholderColor: ColorRGBA = .muted,
                backgroundColor: ColorRGBA = .surface, borderColor: ColorRGBA = .track, cornerRadius: Float = 6,
                onChange: @escaping @Sendable (String) -> Void = { _ in },
                onCommit: @escaping @Sendable (String) -> Void = { _ in }) {
        self.id = id
        self.text = text
        self.placeholder = placeholder
        self.isSecure = isSecure
        self.font = font
        self.textColor = textColor
        self.placeholderColor = placeholderColor
        self.backgroundColor = backgroundColor
        self.borderColor = borderColor
        self.cornerRadius = cornerRadius
        self.onChange = onChange
        self.onCommit = onCommit
    }
}

/// Multi-line text area (host overlays `NSScrollView` + `NSTextView` while editing).
public struct TextArea: SwiftalView {
    public typealias Body = Never
    public let id: String
    public let text: String
    public let placeholder: String
    public let font: FontSpec
    public let textColor: ColorRGBA
    public let placeholderColor: ColorRGBA
    public let backgroundColor: ColorRGBA
    public let borderColor: ColorRGBA
    public let cornerRadius: Float
    public let onChange: @Sendable (String) -> Void

    public init(id: String, text: String, placeholder: String = "", font: FontSpec = .body,
                textColor: ColorRGBA = .text, placeholderColor: ColorRGBA = .muted,
                backgroundColor: ColorRGBA = .surface, borderColor: ColorRGBA = .track, cornerRadius: Float = 6,
                onChange: @escaping @Sendable (String) -> Void = { _ in }) {
        self.id = id
        self.text = text
        self.placeholder = placeholder
        self.font = font
        self.textColor = textColor
        self.placeholderColor = placeholderColor
        self.backgroundColor = backgroundColor
        self.borderColor = borderColor
        self.cornerRadius = cornerRadius
        self.onChange = onChange
    }
}

extension TextField: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let template = TextInputRegion(id: id, frame: .zero, text: text, placeholder: placeholder, isMultiline: false,
                                       isSecure: isSecure, font: font, textColor: textColor,
                                       placeholderColor: placeholderColor, backgroundColor: backgroundColor,
                                       borderColor: borderColor, cornerRadius: cornerRadius)
        nodes.append(TextInputNode(id: context.nodeID(.textInput), template: template,
                                   spec: TextInputSpec(id: id, onChange: onChange, onCommit: onCommit),
                                   measurer: context.measurer))
    }
}

extension TextArea: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let template = TextInputRegion(id: id, frame: .zero, text: text, placeholder: placeholder, isMultiline: true,
                                       font: font, textColor: textColor, placeholderColor: placeholderColor,
                                       backgroundColor: backgroundColor, borderColor: borderColor,
                                       cornerRadius: cornerRadius)
        nodes.append(TextInputNode(id: context.nodeID(.textInput), template: template,
                                   spec: TextInputSpec(id: id, onChange: onChange, onCommit: nil),
                                   measurer: context.measurer))
    }
}

final class TextInputNode: LayoutNode {
    let template: TextInputRegion
    let spec: TextInputSpec
    let measurer: any TextMeasurer

    init(id: UInt64, template: TextInputRegion, spec: TextInputSpec, measurer: any TextMeasurer) {
        self.template = template
        self.spec = spec
        self.measurer = measurer
        super.init(id: id)
    }

    private var lineHeight: Float { measurer.measure("Ag", font: template.font, maxWidth: nil).height }

    override func computeFlexible(_ axis: Axis) -> Bool { axis == .horizontal || template.isMultiline }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let pad = template.padding
        if template.isMultiline {
            return Size2D(width: proposal.width ?? 240, height: proposal.height ?? max(80, lineHeight * 3 + pad.height * 2))
        }
        return Size2D(width: proposal.width ?? 160, height: lineHeight + pad.height * 2)
    }

    override func emit(_ emitter: Emitter) {
        var region = template
        region.nodeID = id
        region.frame = frame
        region.clipRect = emitter.clip
        region.scrollGroup = emitter.space
        if !emitter.inert { emitter.textInputRegions.append(region) }
        emitter.primitives.append(RenderPrimitive(
            frame: frame, kind: .roundedRect, fill: region.backgroundColor, borderColor: region.borderColor,
            borderWidth: region.borderColor.a > 0 ? 1 : 0, cornerRadius: region.cornerRadius,
            opacity: emitter.opacity, clipRect: emitter.clip, zIndex: emitter.zIndex, nodeID: id,
            scrollGroup: emitter.space))
        let inner = frame.inset(by: EdgeInsets(horizontal: region.padding.width, vertical: region.padding.height))
        if emitter.inert || emitter.editingTextInputID != region.id {
            let empty = region.text.isEmpty
            let display = empty ? region.placeholder
                : region.isSecure ? String(repeating: "•", count: region.text.count) : region.text
            if !display.isEmpty {
                var runFrame = inner
                if region.isMultiline {
                    // Top-align: the atlas centres rows inside the run frame, so size it to the text.
                    runFrame.height = measurer.measure(display, font: region.font, maxWidth: inner.width).height
                }
                emitter.textRuns.append(TextRun(
                    text: display, frame: runFrame, font: region.font,
                    color: empty ? region.placeholderColor : region.textColor, opacity: emitter.opacity,
                    clipRect: emitter.clip.intersected(with: inner), zIndex: emitter.zIndex, nodeID: id,
                    scrollGroup: emitter.space, lineLimit: region.isMultiline ? nil : 1, truncationMode: .tail))
            }
        }
        var handlers = InteractionHandlers()
        handlers.textInput = spec
        handlers.accessibility = AccessibilityNode(
            id: 0, frame: .zero, identifier: region.id,
            label: region.placeholder.isEmpty ? region.id : region.placeholder,
            value: region.isSecure ? nil : region.text, role: .textField)
        emitter.addHitRegion(nodeID: id, frame: frame, handlers: handlers)
    }
}
