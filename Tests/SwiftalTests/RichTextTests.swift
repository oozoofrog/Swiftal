#if os(macOS)
import AppKit
import Swiftal
import Testing

@MainActor
struct RichTextTests {
    @Test func formattedParagraphsAndAttachmentsRoundTrip() throws {
        _ = NSApplication.shared
        let document = RichTextDocument(text: "한글 👩🏽‍💻\n東京")
        let view = document.textView
        view.selectAll(nil)
        document.apply(.bold)
        document.apply(.underline)
        document.list(.checklist)
        #expect(view.string == "☐ 한글 👩🏽‍💻\n☐ 東京")
        document.list(.checklist)
        #expect(view.string == "☑ 한글 👩🏽‍💻\n☑ 東京")
        let url = try #require(URL(string: "https://example.org"))
        view.setSelectedRange(NSRange(location: 2, length: 2))
        document.setLink(url)
        let end = (view.string as NSString).length
        view.setSelectedRange(NSRange(location: end, length: 0))
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        document.insertImage(image)
        let restored = try RichTextDocument(rtfd: document.rtfd())
        let content = restored.textView.attributedString()
        #expect(content.string == view.string)
        #expect(content.attribute(.underlineStyle, at: 2, effectiveRange: nil) != nil)
        #expect(content.attribute(.link, at: 2, effectiveRange: nil) != nil)
        #expect(content.attribute(.attachment, at: content.length - 1, effectiveRange: nil) is NSTextAttachment)
    }

    @Test func tableCellsSurviveSaving() throws {
        _ = NSApplication.shared
        let document = RichTextDocument()
        document.insertTable()
        let restored = try RichTextDocument(rtfd: document.rtfd())
        let content = restored.textView.attributedString()
        var cells = 0
        content.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: content.length)) { value, _, _ in
            let style = value as? NSParagraphStyle
            if style?.textBlocks.first is NSTextTableBlock { cells += 1 }
        }
        #expect(cells == 4)
    }

    @Test func markedTextRejectsDestructiveCommands() {
        _ = NSApplication.shared
        let doc = RichTextDocument()
        let view = doc.textView
        view.setMarkedText("하", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: 0, length: 0))
        doc.apply(.title)
        doc.list(.bullet)
        #expect(view.hasMarkedText())
        #expect(view.string == "하")
    }
}
#endif
