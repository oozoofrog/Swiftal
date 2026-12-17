#if os(macOS)
import AppKit

/// Owns one TextKit editing session, including selection, composition, attachments and undo.
@MainActor
public final class RichTextDocument: NSObject, NSTextViewDelegate {
    public enum Style: Sendable { case title, heading, body, code, bold, italic, underline, strike, highlight }
    public enum List: Sendable { case bullet, numbered, checklist }

    public let textView: NSTextView = ChecklistTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
    package let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
    public var onChange: (@MainActor (RichTextDocument) -> Void)?
    private let history = UndoManager()
    private let bodyFont = NSFont.systemFont(ofSize: 16)

    public init(text: String = "") {
        super.init()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        textView.isRichText = true
        textView.importsGraphics = true
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.usesInspectorBar = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 20, height: 18)
        textView.string = text
        textView.font = bodyFont
        textView.textColor = .textColor
        textView.delegate = self
        scrollView.documentView = textView
    }

    public convenience init(rtfd: Data) throws {
        let content = try NSAttributedString(data: rtfd, options: [.documentType: NSAttributedString.DocumentType.rtfd],
                                             documentAttributes: nil)
        self.init()
        textView.textStorage?.setAttributedString(content)
    }

    public func rtfd() throws -> Data {
        let content = textView.attributedString()
        return try content.data(from: NSRange(location: 0, length: content.length),
                                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd])
    }

    public func undoManager(for view: NSTextView) -> UndoManager? { history }
    public func textDidChange(_ notification: Notification) {
        if !textView.hasMarkedText() { onChange?(self) }
    }

    /// Requests focus now or when the editor is attached to its window.
    public func focus() {
        if let window = textView.window { window.makeFirstResponder(textView) }
        else { (textView as? ChecklistTextView)?.pendingFocus = true }
    }

    private func transform(_ update: ([NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any]) {
        guard textView.isEditable, !textView.hasMarkedText() else { return }
        textView.window?.makeFirstResponder(textView)
        let range = textView.selectedRange()
        if range.length == 0 {
            textView.typingAttributes = update(textView.typingAttributes)
            return
        }
        let original = textView.attributedString().attributedSubstring(from: range)
        let result = NSMutableAttributedString(attributedString: original)
        original.enumerateAttributes(in: NSRange(location: 0, length: original.length)) { attributes, part, _ in
            result.setAttributes(update(attributes), range: part)
        }
        textView.insertText(result, replacementRange: range)
        textView.setSelectedRange(range)
    }

    /// Applies to the selection, or to subsequent typing when the selection is empty.
    public func apply(_ style: Style) {
        transform { attributes in
            var result = attributes
            let font = attributes[.font] as? NSFont ?? bodyFont
            switch style {
            case .title: result[.font] = NSFont.boldSystemFont(ofSize: 28)
            case .heading: result[.font] = NSFont.boldSystemFont(ofSize: 21)
            case .body: result[.font] = bodyFont
            case .code: result[.font] = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
            case .bold, .italic:
                let trait: NSFontTraitMask = style == .bold ? .boldFontMask : .italicFontMask
                let manager = NSFontManager.shared
                result[.font] = manager.traits(of: font).contains(trait)
                    ? manager.convert(font, toNotHaveTrait: trait) : manager.convert(font, toHaveTrait: trait)
            case .underline, .strike:
                let key: NSAttributedString.Key = style == .underline ? .underlineStyle : .strikethroughStyle
                result[key] = (attributes[key] as? Int ?? 0) == 0 ? NSUnderlineStyle.single.rawValue : nil
            case .highlight:
                result[.backgroundColor] = attributes[.backgroundColor] == nil ? NSColor.systemYellow.withAlphaComponent(0.45) : nil
            }
            return result
        }
    }

    public func setLink(_ url: URL?) {
        transform { attributes in
            var result = attributes
            result[.link] = url
            return result
        }
    }

    /// Prefixes selected paragraphs. Reapplying a checklist toggles the checkmarks.
    public func list(_ kind: List) {
        guard textView.isEditable, !textView.hasMarkedText() else { return }
        textView.window?.makeFirstResponder(textView)
        let string = textView.string as NSString
        let range = string.paragraphRange(for: textView.selectedRange())
        let updated = NSMutableAttributedString(attributedString: textView.attributedString().attributedSubstring(from: range))
        let plain = updated.string as NSString
        var paragraphs = [Int]()
        var offset = 0
        repeat {
            paragraphs.append(offset)
            offset = NSMaxRange(plain.paragraphRange(for: NSRange(location: offset, length: 0)))
        } while offset < plain.length
        for (index, start) in paragraphs.enumerated().reversed() {
            let line = plain.substring(with: plain.paragraphRange(for: NSRange(location: start, length: 0)))
            let old = line.range(of: #"^(?:[☐☑•]|[0-9]+\.) "#, options: .regularExpression).map { String(line[$0]) } ?? ""
            let prefix: String = switch kind {
            case .bullet: old == "• " ? "" : "• "
            case .numbered: "\(index + 1). "
            case .checklist: old == "☐ " ? "☑ " : "☐ "
            }
            updated.replaceCharacters(in: NSRange(location: start, length: old.utf16.count),
                                      with: NSAttributedString(string: prefix, attributes: [.font: bodyFont]))
        }
        textView.insertText(updated, replacementRange: range)
        if paragraphs.count > 1 {
            textView.setSelectedRange(NSRange(location: range.location, length: updated.length))
        } else if updated.string.hasSuffix("\n") {
            textView.setSelectedRange(NSRange(location: range.location + updated.length - 1, length: 0))
        }
    }

    /// Inserts a TextKit table at the selection. Cells remain editable after an RTFD round trip.
    public func insertTable(rows: Int = 2, columns: Int = 2) {
        guard textView.isEditable, !textView.hasMarkedText(), rows > 0, columns > 0 else { return }
        textView.window?.makeFirstResponder(textView)
        let table = NSTextTable()
        table.numberOfColumns = columns
        table.collapsesBorders = true
        let range = textView.selectedRange()
        let needsBreak = range.location > 0 && (textView.string as NSString).character(at: range.location - 1) != 10
        let result = NSMutableAttributedString(string: needsBreak ? "\n" : "", attributes: [.font: bodyFont])
        for row in 0..<rows {
            for column in 0..<columns {
                let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1,
                                            startingColumn: column, columnSpan: 1)
                cell.setWidth(1, type: .absoluteValueType, for: .border)
                cell.setWidth(6, type: .absoluteValueType, for: .padding)
                cell.setBorderColor(.separatorColor)
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [cell]
                result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph, .font: bodyFont]))
            }
        }
        result.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
        textView.insertText(result, replacementRange: range)
        textView.setSelectedRange(NSRange(location: range.location + (needsBreak ? 1 : 0), length: 0))
    }

    public func insertImage(_ image: NSImage) {
        guard textView.isEditable, !textView.hasMarkedText(), let data = image.tiffRepresentation else { return }
        textView.window?.makeFirstResponder(textView)
        let attachment = NSTextAttachment(data: data, ofType: "public.tiff")
        attachment.fileWrapper?.preferredFilename = "Image.tiff"
        textView.insertText(NSAttributedString(attachment: attachment), replacementRange: textView.selectedRange())
    }
}

private final class ChecklistTextView: NSTextView {
    var pendingFocus = false
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingFocus, let window {
            pendingFocus = false
            window.makeFirstResponder(self)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        let text = string as NSString
        if isEditable, !hasMarkedText(), index < text.length {
            let start = text.paragraphRange(for: NSRange(location: index, length: 0)).location
            if index <= start + 1, start + 2 <= text.length {
                let prefix = text.substring(with: NSRange(location: start, length: 2))
                if prefix == "☐ " || prefix == "☑ " {
                    window?.makeFirstResponder(self)
                    insertText(prefix == "☐ " ? "☑" : "☐", replacementRange: NSRange(location: start, length: 1))
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }
}
#endif
