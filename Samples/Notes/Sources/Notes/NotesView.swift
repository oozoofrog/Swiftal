import AppKit
import Swiftal

private let ink = ColorRGBA(hex: 0x292929)
private let secondary = ColorRGBA(hex: 0x646464)
private let gold = ColorRGBA(hex: 0xffdf85)
private let separator = ColorRGBA(hex: 0xe4e3e1)
private let sidebar = ColorRGBA(hex: 0xf4f3f1)

struct NotesView: SwiftalView {
    let library: Library
    let state: Signal<BrowserState>

    private func action(_ label: String, _ run: @escaping @MainActor @Sendable () throws -> Void) -> some SwiftalView {
        let press: @Sendable () -> Void = {
            Task { @MainActor in library.perform { try run() } }
        }
        return AnySwiftalView(Button(action: press) {
            Text(label, lineLimit: 1).font(FontSpec(size: 13, weight: .medium))
                .padding(horizontal: 8, vertical: 6).background(sidebar, cornerRadius: 6)
        }.accessibility(label: label, pressAction: press))
    }

    private func folderRow(_ name: String, count: Int, selected: Bool, open: @escaping @MainActor @Sendable () throws -> Void) -> some SwiftalView {
        let press: @Sendable () -> Void = { Task { @MainActor in library.perform { try open() } } }
        return HStack(spacing: 6) {
            Text(name, lineLimit: 1)
            Spacer()
            Text(String(count)).foregroundColor(secondary)
        }.padding(horizontal: 10, vertical: 8)
            .background(selected ? gold : .clear, cornerRadius: 7)
            .onTap(press).accessibility(label: name, isSelected: selected, pressAction: press)
    }

    private func folders(_ current: BrowserState) -> some SwiftalView {
        let active = current.book.notes.filter { !$0.trashed }
        return VStack(alignment: .leading, spacing: 10) {
            Text("나의 Mac").font(FontSpec(size: 13, weight: .bold)).foregroundColor(secondary).padding(8)
            ScrollView(.vertical, id: "folders") {
                folderRow("모든 메모", count: active.count, selected: current.folder == nil && !current.trash) {
                    try library.browse(folder: nil)
                }
                ForEach(current.book.folders, id: \.self) { name in
                    folderRow(name, count: active.filter { $0.folder == name }.count, selected: current.folder == name) {
                        try library.browse(folder: name)
                    }
                }
                folderRow("최근 삭제된 항목", count: current.book.notes.count - active.count, selected: current.trash) {
                    try library.browse(folder: nil, trash: true)
                }
            }
            action("＋ 새 폴더") {
                if let name = prompt("새 폴더", placeholder: "폴더 이름") { try library.createFolder(name) }
            }
        }.padding(12).frame(width: 188, maxHeight: .infinity).background(sidebar)
    }

    private func noteRow(_ note: Note, selected: Bool) -> some SwiftalView {
        let press: @Sendable () -> Void = { Task { @MainActor in library.perform { try library.select(note.id) } } }
        return VStack(alignment: .leading, spacing: 5) {
            Text((note.pinned ? "◆ " : "") + note.title, lineLimit: 1).font(FontSpec(size: 15, weight: .semibold))
            Text(note.modified.formatted(date: .numeric, time: .omitted) + "  " + note.preview, lineLimit: 1)
                .foregroundColor(secondary)
            Text(note.folder, lineLimit: 1).font(FontSpec(size: 12)).foregroundColor(secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(selected ? gold : .clear, cornerRadius: 9).onTap(press)
            .accessibility(label: note.title, isSelected: selected, pressAction: press)
    }

    private func notes(_ current: BrowserState) -> some SwiftalView {
        let results = current.results
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(current.trash ? "최근 삭제" : current.folder ?? "모든 메모", lineLimit: 1).font(FontSpec(size: 18, weight: .bold))
                Spacer()
                action("＋ 새 메모") { try library.add() }
            }
            TextField(id: "search", text: current.query, placeholder: "제목 및 본문 검색",
                      textColor: ink, placeholderColor: secondary, backgroundColor: sidebar, borderColor: separator,
                      onChange: { query in state.update { $0.query = query } },
                      onCommit: { _ in Task { @MainActor in library.perform { try library.select(state.peek().results.first?.id) } } })
            ScrollView(.vertical, id: "results") {
                if results.isEmpty { Text("메모 없음").foregroundColor(secondary).padding(12) }
                ForEach(results) { note in noteRow(note, selected: note.id == current.selection) }
            }
        }.padding(12).frame(width: 265, maxHeight: .infinity).background(.white)
    }

    private func formatting(_ doc: RichTextDocument) -> some SwiftalView {
        HStack(spacing: 4) {
            action("제목") { doc.apply(.title) }
            action("본문") { doc.apply(.body) }
            action("B") { doc.apply(.bold) }
            action("I") { doc.apply(.italic) }
            action("U") { doc.apply(.underline) }
            action("취소선") { doc.apply(.strike) }
            action("강조") { doc.apply(.highlight) }
            action("•") { doc.list(.bullet) }
            action("1.") { doc.list(.numbered) }
            action("☑") { doc.list(.checklist) }
            action("링크") {
                if let address = prompt("선택 영역에 링크 추가", placeholder: "https://") {
                    doc.setLink(address.isEmpty ? nil : URL(string: address))
                }
            }
            action("표") { doc.insertTable() }
            action("사진") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.image]
                if panel.runModal() == .OK, let url = panel.url, let image = NSImage(contentsOf: url) { doc.insertImage(image) }
            }
        }
    }

    private func detail(_ current: BrowserState) -> some SwiftalView {
        VStack(alignment: .leading, spacing: 8) {
            if let note = current.selected, let doc = current.document {
                HStack(spacing: 8) {
                    if note.trashed {
                        action("복원") { try library.editSelection { $0.trashed = false } }
                    } else {
                        action(current.markdown ? "편집" : "Markdown 보기") {
                            try library.flush()
                            state.update { $0.markdown.toggle() }
                        }
                        action(note.pinned ? "고정 해제" : "고정") { try library.editSelection { $0.pinned.toggle() } }
                        action("삭제") { try library.editSelection { $0.trashed = true } }
                        PickerButton(title: "폴더 이동", options: current.book.folders,
                                     selectedIndex: current.book.folders.firstIndex(of: note.folder) ?? 0,
                                     textColor: ink, surfaceColor: sidebar, borderColor: separator) { index in
                            Task { @MainActor in
                                library.perform { try library.editSelection { $0.folder = current.book.folders[index] } }
                            }
                        }.frame(maxWidth: 170)
                    }
                    Spacer()
                }
                if current.markdown {
                    ScrollView(.vertical, id: "markdown") {
                        Text(markdown: note.plain).font(FontSpec(size: 16, lineSpacing: 5)).padding(20)
                    }
                } else {
                    if !note.trashed { formatting(doc) }
                    RichTextEditor(doc)
                }
            } else {
                Text("메모를 선택하거나 새로 만드세요.").foregroundColor(secondary).padding(16)
                Spacer()
            }
            Text(current.status, lineLimit: 2).font(FontSpec(size: 12)).foregroundColor(secondary)
        }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(.white)
    }

    var body: some SwiftalView {
        let current = state.value
        HStack(alignment: .top, spacing: 1) {
            AnySwiftalView(folders(current))
            AnySwiftalView(notes(current))
            AnySwiftalView(detail(current))
        }.background(separator).foregroundColor(ink)
    }
}

@MainActor
private func prompt(_ title: String, placeholder: String) -> String? {
    let alert = NSAlert()
    alert.messageText = title
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
    field.placeholderString = placeholder
    alert.accessoryView = field
    alert.addButton(withTitle: "확인")
    alert.addButton(withTitle: "취소")
    alert.window.initialFirstResponder = field
    return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
}
