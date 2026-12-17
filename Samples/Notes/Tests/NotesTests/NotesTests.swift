import AppKit
import Swiftal
import Testing
@testable import Notes

@Test @MainActor func foldersSearchPersistenceAndRecovery() throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Notes.plist")
    let library = try Library(url: url)
    try library.createFolder("작업")
    let doc = RichTextDocument(text: "한글 👩🏽‍💻\nTokyo")
    try library.add(doc)
    doc.textView.setSelectedRange(NSRange(location: 0, length: 2))
    doc.apply(.underline)
    try library.flush()
    let reopened = try Library(url: url)
    try reopened.browse(folder: "작업")
    let loaded = try #require(reopened.state.peek().document)
    #expect(loaded.textView.string == doc.textView.string)
    #expect(loaded.textView.attributedString().attribute(.underlineStyle, at: 0, effectiveRange: nil) != nil)
    reopened.state.update { $0.query = "tokyo" }
    #expect(reopened.state.peek().results.count == 1)
    try reopened.editSelection { $0.trashed = true }
    #expect(reopened.state.peek().results.isEmpty)
    try reopened.browse(folder: nil, trash: true)
    #expect(reopened.state.peek().document?.textView.isEditable == false)
    try reopened.editSelection { $0.trashed = false }
    try reopened.browse(folder: nil)
    #expect(reopened.state.peek().results.count == 2)
    try reopened.select(try #require(reopened.state.peek().book.notes.first { $0.folder == "작업" }?.id))
    try reopened.editSelection { $0.folder = "메모"; $0.pinned = true }
    try reopened.add()
    let final = try Library(url: url)
    #expect(final.state.peek().results.first?.pinned == true)
    #expect(final.state.peek().results.first?.folder == "메모")
    try final.select(try #require(final.state.peek().results.first { $0.plain.isEmpty }?.id))
    #expect(final.state.peek().document?.textView.string == "")
}

@Test @MainActor func layoutAndDocumentSwitch() async throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try Library(url: directory.appending(path: "Notes.plist"))
    let root = NotesView(library: library, state: library.state)
    let host = try SwiftalHostView(root: root)
    let size = NSSize(width: 1210, height: 760)
    host.setFrameSize(size)
    host.metalView.setFrameSize(size)
    await host.engine.waitUntilIdle()
    host.layoutSubtreeIfNeeded()
    let doc = try #require(library.state.peek().document)
    let scroll = try #require(doc.textView.enclosingScrollView)
    #expect(scroll.superview === host)
    #expect(scroll.frame.minX > 450 && scroll.frame.width > 600 && scroll.frame.height > 500)
    let search = try #require(host.engine.textInputRegion(id: "search"))
    #expect(search.frame.x > 185 && search.frame.width > 160)
    let preview = try #require(host.engine.latestScene?.accessibilityNodes.first { $0.label == "Markdown 보기" })
    #expect(host.engine.handleTap(at: Point2D(x: preview.frame.midX, y: preview.frame.midY)))
    await Task.yield()
    #expect(library.state.peek().markdown)
    await host.engine.waitUntilIdle()
    host.layoutSubtreeIfNeeded()
    #expect(scroll.superview == nil)
    #expect(host.engine.latestScene?.textRuns.contains { $0.text.contains("여행 준비하기") } == true)
    library.state.update { $0.markdown = false }
    await host.engine.waitUntilIdle()
    host.layoutSubtreeIfNeeded()
    #expect(scroll.superview === host)
    let next = RichTextDocument(text: "다음 메모")
    try library.add(next)
    await host.engine.waitUntilIdle()
    host.layoutSubtreeIfNeeded()
    #expect(scroll.superview == nil)
    #expect(next.textView.enclosingScrollView?.superview === host)
}

@Test @MainActor func autosaveDoesNotInterruptComposition() async throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Notes.plist")
    let library = try Library(url: url)
    try library.add()
    let doc = try #require(library.state.peek().document)
    doc.textView.insertText("A", replacementRange: NSRange(location: 0, length: 0))
    doc.textView.setMarkedText("ㅎ", selectedRange: NSRange(location: 1, length: 0),
                               replacementRange: NSRange(location: 1, length: 0))
    try await Task.sleep(for: .milliseconds(550))
    #expect(doc.textView.hasMarkedText())
    doc.textView.insertText("한", replacementRange: doc.textView.markedRange())
    try await Task.sleep(for: .milliseconds(600))
    let saved = try Library(url: url)
    #expect(saved.state.peek().document?.textView.string == "A한")
}

@Test @MainActor func failedWritesKeepDraftAndCorruptFilesStayIntact() throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Notes.plist")
    let library = try Library(url: url)
    let doc = try #require(library.state.peek().document)
    doc.textView.insertText("수정", replacementRange: NSRange(location: 0, length: 0))
    try FileManager.default.moveItem(at: url, to: directory.appending(path: "original"))
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    #expect(throws: (any Error).self) { try library.add() }
    #expect(library.state.peek().document === doc)
    try FileManager.default.removeItem(at: url)
    try library.flush()
    let saved = try Library(url: url)
    #expect(saved.state.peek().document?.textView.string.hasPrefix("수정") == true)
    let corrupt = Data("unrecognized file".utf8)
    try corrupt.write(to: url)
    #expect(throws: (any Error).self) { try Library(url: url) }
    #expect(try Data(contentsOf: url) == corrupt)
}
