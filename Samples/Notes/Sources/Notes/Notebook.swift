import AppKit
import Swiftal

struct Note: Codable, Identifiable, Sendable {
    var id = UUID()
    var folder: String
    var modified = Date()
    var pinned = false
    var trashed = false
    var plain: String
    var rtfd: Data

    var title: String { plain.split(whereSeparator: \.isNewline).first.map(String.init) ?? "새 메모" }
    var preview: String {
        String(plain.split(whereSeparator: \.isNewline).dropFirst().joined(separator: " ").prefix(60))
    }
}

struct Notebook: Codable, Sendable {
    var folders = ["메모"]
    var notes: [Note] = []

    func filtered(folder: String?, trash: Bool, query: String) -> [Note] {
        notes.filter {
            $0.trashed == trash && (folder == nil || $0.folder == folder)
                && (query.isEmpty || $0.plain.localizedStandardContains(query))
        }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.modified > $1.modified
        }
    }

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

struct BrowserState: Sendable {
    var book: Notebook
    var selection: UUID?
    var document: RichTextDocument?
    var folder: String?
    var trash = false
    var markdown = false
    var query = ""
    var status = "이 Mac에 저장됨"
    var results: [Note] { book.filtered(folder: folder, trash: trash, query: query) }
    var selected: Note? { book.notes.first { $0.id == selection } }
}

@MainActor
final class Library {
    let state: Signal<BrowserState>
    let url: URL
    private var pending: Task<Void, Never>?
    private var dirty = false

    init(url: URL) throws {
        self.url = url
        let exists = FileManager.default.fileExists(atPath: url.path)
        let book = exists ? try PropertyListDecoder().decode(Notebook.self, from: Data(contentsOf: url)) : Notebook()
        state = Signal(BrowserState(book: book))
        if !exists {
            let welcome = RichTextDocument(text: "첫 번째 메모\n\n텍스트를 선택한 뒤 상단에서 서식을 바꿔 보세요.\n\n☐ 여행 준비하기 🌏\n☑ 메모 작성하기")
            welcome.textView.setSelectedRange(NSRange(location: 0, length: 7))
            welcome.apply(.title)
            welcome.textView.setSelectedRange(NSRange(location: 0, length: 0))
            try add(welcome)
        } else {
            try select(state.peek().results.first?.id)
        }
    }

    private func install(_ document: RichTextDocument?, id: UUID?) {
        state.peek().document?.onChange = nil
        document?.textView.setAccessibilityLabel("메모 본문")
        document?.onChange = { [weak self] document in
            guard let self, self.state.peek().selection == id else { return }
            self.dirty = true
            self.state.update { $0.status = "저장 중…" }
            self.pending?.cancel()
            self.pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled, self.state.peek().document?.textView.hasMarkedText() == false else { return }
                self.perform { try self.flush() }
            }
        }
        state.update {
            $0.markdown = false
            $0.selection = id
            $0.document = document
        }
    }

    func perform(_ operation: () throws -> Void) {
        do { try operation() }
        catch { state.update { $0.status = "오류 · " + error.localizedDescription } }
    }

    func flush() throws {
        pending?.cancel()
        let current = state.peek()
        guard let doc = current.document else { return }
        if doc.textView.hasMarkedText() {
            doc.textView.unmarkText()
            dirty = true
        }
        guard dirty, let index = current.book.notes.firstIndex(where: { $0.id == current.selection }) else { return }
        var book = current.book
        book.notes[index].plain = doc.textView.string
        book.notes[index].rtfd = try doc.rtfd()
        book.notes[index].modified = Date()
        try save(book)
        dirty = false
    }

    private func save(_ book: Notebook) throws {
        try book.write(to: url)
        state.update { $0.book = book; $0.status = "이 Mac에 저장됨" }
    }

    func select(_ id: UUID?) throws {
        try flush()
        if let id, id == state.peek().selection { return }
        guard let note = state.peek().book.notes.first(where: { $0.id == id }) else {
            install(nil, id: nil)
            return
        }
        let doc = try RichTextDocument(rtfd: note.rtfd)
        doc.textView.isEditable = !note.trashed
        install(doc, id: note.id)
    }

    func browse(folder: String?, trash: Bool = false) throws {
        try flush()
        state.update { $0.folder = folder; $0.trash = trash; $0.query = "" }
        try select(state.peek().results.first?.id)
    }

    func createFolder(_ name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try flush()
        var book = state.peek().book
        if !book.folders.contains(name) {
            book.folders.append(name)
            try save(book)
        }
        try browse(folder: name)
    }

    func add(_ document: RichTextDocument = RichTextDocument()) throws {
        try flush()
        let current = state.peek()
        var book = current.book
        let note = Note(folder: current.folder ?? "메모", plain: document.textView.string, rtfd: try document.rtfd())
        book.notes.append(note)
        try save(book)
        state.update { $0.trash = false; $0.query = "" }
        install(document, id: note.id)
        if note.plain.isEmpty { document.focus() }
    }

    func editSelection(_ edit: (inout Note) -> Void) throws {
        try flush()
        let current = state.peek()
        var book = current.book
        guard let index = book.notes.firstIndex(where: { $0.id == current.selection }) else { return }
        edit(&book.notes[index])
        try save(book)
        if !state.peek().results.contains(where: { $0.id == current.selection }) {
            try select(state.peek().results.first?.id)
        }
    }
}
