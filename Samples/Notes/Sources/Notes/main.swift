import AppKit
import Swiftal

@MainActor
private final class NotesApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow?
    var library: Library?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let library = try Library(url: root.appending(path: "SwiftalNotes/Notes.plist"))
            self.library = library
            let host = try SwiftalHostView(root: NotesView(library: library, state: library.state), clearColor: .white)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1210, height: 760),
                                  styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Swiftal 메모"
            window.appearance = NSAppearance(named: .aqua)
            window.contentMinSize = NSSize(width: 1100, height: 480)
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.contentView = host
            self.window = window
            installMenu()
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
        }
    }

    private func installMenu() {
        let bar = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let item = bar.addItem(withTitle: name, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: name)
            item.submenu = submenu
            return submenu
        }
        let app = menu("Swiftal Notes")
        app.addItem(withTitle: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("파일")
        file.addItem(withTitle: "새 메모", action: #selector(newNote), keyEquivalent: "n").target = self
        file.addItem(withTitle: "저장", action: #selector(save), keyEquivalent: "s").target = self
        file.addItem(withTitle: "닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = menu("편집")
        for (name, selector, key) in [("실행 취소", "undo:", "z"), ("다시 실행", "redo:", "Z"),
                                     ("잘라내기", "cut:", "x"), ("복사", "copy:", "c"),
                                     ("붙여넣기", "paste:", "v"), ("모두 선택", "selectAll:", "a")] {
            edit.addItem(withTitle: name, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        let find = edit.addItem(withTitle: "본문 찾기", action: #selector(NSTextView.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        let format = menu("서식")
        for (index, entry) in [("굵게", "b"), ("기울임", "i"), ("밑줄", "u")].enumerated() {
            let item = format.addItem(withTitle: entry.0, action: #selector(applyStyle(_:)), keyEquivalent: entry.1)
            item.target = self
            item.tag = index
        }
        NSApp.mainMenu = bar
    }

    @objc private func applyStyle(_ item: NSMenuItem) {
        guard let doc = library?.state.peek().document, window?.firstResponder === doc.textView else { return }
        let styles: [RichTextDocument.Style] = [.bold, .italic, .underline]
        doc.apply(styles[item.tag])
    }

    @objc private func newNote() { library?.perform { try library?.add() } }
    @objc private func save() { library?.perform { try library?.flush() } }

    private func canClose() -> Bool {
        do { try library?.flush(); return true }
        catch { NSAlert(error: error).runModal(); return false }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { canClose() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        canClose() ? .terminateNow : .terminateCancel
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = NotesApp()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
