#if os(macOS)
import AppKit
import Swiftal

/// Installs an opt-in menu for the calling app. Installation opens no listener.
@MainActor public enum LiveApplicationSharing {
    private static var controller: ApplicationSharingMenu?

    private static var installed = false

    public static func install() {
        installed = true
        if controller == nil { controller = ApplicationSharingMenu() }
    }

    /// A read-only preflight. This never creates a menu or opens a listener.
    public static var canShareSingleView: Bool {
        controller?.busy != true && ApplicationSharingMenu.singleChoice != nil
    }

    /// Call only after the host receives explicit approval for this view.
    /// The invitation is bound to IPv4 loopback and never enters the clipboard.
    /// Cancel the calling task immediately if the host revokes that approval.
    public static func shareApprovedView(
        onReady: @escaping @MainActor @Sendable (UInt16, String) throws -> Void,
        onConnect: @escaping @MainActor @Sendable () -> Void
    ) async throws {
        try Task.checkCancellation()
        guard controller?.busy != true else { throw PreviewLiveLink.Failure.busy }
        guard let choice = ApplicationSharingMenu.singleChoice else {
            throw PreviewLiveSession.Failure.selectOneView
        }
        let menu = controller ?? ApplicationSharingMenu()
        controller = menu
        defer {
            if !installed, controller === menu, !menu.busy {
                menu.removeStatusItem()
                controller = nil
            }
        }
        try await menu.shareApproved(choice, onReady: onReady, onConnect: onConnect)
    }
}

@MainActor private final class ApplicationSharingMenu: NSObject, NSMenuDelegate {
    @MainActor final class Choice {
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
                  !host.isHiddenOrHasHiddenAncestor, !host.bounds.isEmpty, !host.visibleRect.isEmpty else { return false }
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
    private var approved = false
    var busy: Bool { session != nil }

    func removeStatusItem() { NSStatusBar.system.removeStatusItem(item) }

    static var singleChoice: Choice? {
        let choices = visibleChoices()
        guard choices.count == 1, let choice = choices.first, let host = choice.host,
              PreviewLiveSession.isAvailable(host) else { return nil }
        return choice
    }

    private static func visibleChoices() -> [Choice] {
        var choices: [Choice] = []
        func visit(_ view: NSView, in window: NSWindow) {
            if let host = view as? SwiftalHostView {
                let choice = Choice(host, in: window, index: choices.count + 1)
                if choice.visible { choices.append(choice) }
            }
            for child in view.subviews { visit(child, in: window) }
        }
        for window in NSApp?.windows ?? [] where window.isVisible {
            if let root = window.contentView { visit(root, in: window) }
        }
        return choices
    }

    private func eligible(_ choice: Choice) -> Bool {
        guard choice.visible else { return false }
        if !approved { return true }
        let choices = Self.visibleChoices()
        return choices.count == 1 && choices.first?.host === choice.host
    }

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
            } else if approved {
                add("승인한 연결을 기다리는 중 · 최대 2분", to: menu)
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
        let choices = Self.visibleChoices()
        for choice in choices {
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
        }
        if choices.isEmpty { add("화면에 표시된 Swiftal 뷰가 없습니다.", to: menu) }
    }

    @discardableResult
    private func add(_ title: String, to menu: NSMenu, action: Selector? = nil) -> NSMenuItem {
        let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        row.target = self
        row.isEnabled = action != nil
        return row
    }

    @objc private func approve(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? Choice,
              let link = try? reserve(choice, loopbackOnly: false) else { return }
        work = Task { @MainActor [weak self] in
            guard let self, session === link else { return }
            do { try await run(choice, link: link) }
            catch { if session === link { note = error.localizedDescription } }
            if session === link { stop() }
        }
    }

    func shareApproved(
        _ choice: Choice,
        onReady: @escaping @MainActor @Sendable (UInt16, String) throws -> Void,
        onConnect: @escaping @MainActor @Sendable () -> Void
    ) async throws {
        let link = try reserve(choice, loopbackOnly: true)
        defer { if session === link { stop() } }
        try await run(choice, link: link, onReady: onReady, onConnect: onConnect)
    }

    private func reserve(_ choice: Choice, loopbackOnly: Bool) throws -> PreviewLiveSession {
        guard !busy else { throw PreviewLiveLink.Failure.busy }
        guard choice.visible, let host = choice.host, PreviewLiveSession.isAvailable(host),
              let window = choice.window else { throw PreviewLiveSession.Failure.selectOneView }
        let link = PreviewLiveSession(loopbackOnly: loopbackOnly) { choice.visible }
        session = link
        selection = choice
        approved = loopbackOnly
        note = nil
        menu.cancelTracking()
        menu.removeAllItems()
        item.button?.title = " 공유 대기"
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(visibilityChanged(_:)),
                           name: NSApplication.willTerminateNotification, object: nil)
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: window)
        }
        monitor = Task { @MainActor [weak self, weak link] in
            while !Task.isCancelled, let self, let link, session === link {
                guard eligible(choice) else { stop(); return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        return link
    }

    private func run(
        _ choice: Choice, link: PreviewLiveSession,
        onReady: (@MainActor @Sendable (UInt16, String) throws -> Void)? = nil,
        onConnect: (@MainActor @Sendable () -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        guard session === link, eligible(choice), let host = choice.host else {
            throw PreviewLiveSession.Failure.selectOneView
        }
        var deliveryFailure: (any Error)?
        try await link.share(root: host, onReady: { [weak self, weak link] port, key in
            guard let self, let link, session === link else { return }
            guard eligible(choice) else { stop(); return }
            if let onReady {
                do { try onReady(port, key) }
                catch { deliveryFailure = error; link.stop() }
            } else {
                invitation = (port, key)
            }
        }, onConnect: { [weak self, weak link] in
            guard let self, let link, session === link else { return }
            guard eligible(choice) else { stop(); return }
            invitation = nil
            connected = true
            menu.cancelTracking()
            menu.removeAllItems()
            item.button?.title = " ● 공유 중"
            onConnect?()
        })
        if let deliveryFailure { throw deliveryFailure }
        try Task.checkCancellation()
    }

    @objc private func visibilityChanged(_ notification: Notification) {
        if notification.name == NSApplication.willTerminateNotification ||
            notification.name == NSWindow.willCloseNotification || selection?.visible != true { stop() }
    }

    @objc private func stop() {
        let link = session
        session = nil
        invitation = nil
        selection = nil
        connected = false
        approved = false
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
