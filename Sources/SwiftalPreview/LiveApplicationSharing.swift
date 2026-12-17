#if os(macOS)
import AppKit
import Swiftal

/// Installs an opt-in menu for the calling app. Installation opens no listener.
@MainActor public enum LiveApplicationSharing {
    private static var controller: ApplicationSharingMenu?

    public static func install() {
        if controller == nil { controller = ApplicationSharingMenu() }
    }
}

@MainActor private final class ApplicationSharingMenu: NSObject, NSMenuDelegate {
    @MainActor private final class Choice {
        weak var host: SwiftalHostView?
        weak var window: NSWindow?
        let title: String

        init(_ host: SwiftalHostView, in window: NSWindow, index: Int) {
            self.host = host
            self.window = window
            let name = window.title.isEmpty ? "창 \(window.windowNumber)" : window.title
            title = "\(name) · \(index) · \(Int(host.bounds.width)) × \(Int(host.bounds.height)) pt"
        }

        var visible: Bool {
            guard let window, let host, host.window === window,
                  window.isVisible, !window.isMiniaturized, window.alphaValue > 0,
                  window.occlusionState.contains(.visible),
                  !host.isHiddenOrHasHiddenAncestor, !host.visibleRect.isEmpty else { return false }
            var view: NSView? = host
            while let current = view {
                if current.alphaValue <= 0 { return false }
                view = current.superview
            }
            return true
        }
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var selection: Choice?
    private var session: PreviewLiveSession?
    private var invitation: (port: UInt16, key: String)?
    private var work: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var note: String?
    private var connected = false

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Swiftal 뷰 공유")
        item.button?.imagePosition = .imageLeading
        item.button?.toolTip = "Swiftal 뷰 공유"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let selection {
            add("공유 중지", to: menu, action: #selector(stop))
            menu.addItem(.separator())
            add(selection.title, to: menu)
            if connected {
                add("상대방이 이 뷰를 조작할 수 있습니다 · 최대 15분", to: menu)
            } else if let invitation {
                add("연결 대기 중 · 최대 2분", to: menu)
                if let qr = PreviewInvitationView(port: invitation.port, key: invitation.key) {
                    add("iPhone의 실시간 뷰에서 QR 코드를 스캔하세요.", to: menu)
                    let code = NSMenuItem()
                    code.view = qr
                    menu.addItem(code)
                }
                add("포트 \(invitation.port) 복사", to: menu, action: #selector(copyPort))
                add("일회용 초대 키 복사", to: menu, action: #selector(copyKey))
                add("이 Mac의 접속 주소와 포트, 키를 신뢰하는 상대에게만 알려 주세요.", to: menu)
            } else {
                add("공유 준비 중…", to: menu)
            }
            return
        }
        if let note { add(note, to: menu); menu.addItem(.separator()) }
        add("공유할 Swiftal 뷰 선택", to: menu)
        var count = 0
        func visit(_ view: NSView, in window: NSWindow) {
            if let host = view as? SwiftalHostView {
                let choice = Choice(host, in: window, index: count + 1)
                guard choice.visible else { return }
                count += 1
                let row = menu.addItem(withTitle: choice.title, action: nil, keyEquivalent: "")
                let consent = NSMenu(title: choice.title)
                consent.autoenablesItems = false
                row.submenu = consent
                add("이 뷰의 내용과 이후 변경 사항이 상대에게 보입니다.", to: consent)
                add("상대방의 커서 이동, 클릭, 스크롤이 이 앱에 실제로 적용됩니다.", to: consent)
                add("민감한 정보를 숨기고 신뢰하는 상대에게만 키를 전달하세요.", to: consent)
                add("초대 대기 2분 · 연결 후 최대 15분", to: consent)
                consent.addItem(.separator())
                add("이 뷰 공유 및 조작 허용", to: consent, action: #selector(approve(_:))).representedObject = choice
            } else {
                for child in view.subviews { visit(child, in: window) }
            }
        }
        for window in NSApp.windows where window.isVisible {
            if let root = window.contentView { visit(root, in: window) }
        }
        if count == 0 { add("화면에 표시된 Swiftal 뷰가 없습니다.", to: menu) }
    }

    @discardableResult
    private func add(_ title: String, to menu: NSMenu, action: Selector? = nil) -> NSMenuItem {
        let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        row.target = self
        row.isEnabled = action != nil
        return row
    }

    @objc private func approve(_ sender: NSMenuItem) {
        guard session == nil, let choice = sender.representedObject as? Choice,
              choice.visible, let host = choice.host, let window = choice.window else { return }
        let link = PreviewLiveSession()
        session = link
        selection = choice
        note = nil
        item.button?.title = " 공유 대기"
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: window)
        }
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard choice.visible else { self?.stop(); return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        work = Task { @MainActor [weak self, link] in
            do {
                guard !Task.isCancelled, self?.session === link, choice.visible else { throw CancellationError() }
                try await link.share(root: host, onReady: { [weak self, weak link] port, key in
                    guard let self, let link, session === link else { return }
                    guard choice.visible else { stop(); return }
                    invitation = (port, key)
                }, onConnect: { [weak self, weak link] in
                    guard let self, let link, session === link else { return }
                    guard choice.visible else { stop(); return }
                    invitation = nil
                    connected = true
                    menu.cancelTracking()
                    menu.removeAllItems()
                    item.button?.title = " ● 공유 중"
                })
            } catch {
                if self?.session === link { self?.note = error.localizedDescription }
            }
            if self?.session === link { self?.stop() }
        }
    }

    @objc private func visibilityChanged(_ notification: Notification) {
        if notification.name == NSWindow.willCloseNotification || selection?.visible != true { stop() }
    }

    @objc private func stop() {
        let link = session
        session = nil
        invitation = nil
        selection = nil
        connected = false
        menu.cancelTracking()
        menu.removeAllItems()
        NotificationCenter.default.removeObserver(self)
        monitor?.cancel()
        monitor = nil
        work?.cancel()
        work = nil
        link?.stop()
        item.button?.title = ""
    }

    @objc private func copyPort() {
        if let invitation { copy(String(invitation.port)) }
    }

    @objc private func copyKey() {
        if let invitation { copy(invitation.key) }
    }

    private func copy(_ value: String) {
        guard selection?.visible == true else { stop(); return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(value, forType: .string)
    }
}
#endif
