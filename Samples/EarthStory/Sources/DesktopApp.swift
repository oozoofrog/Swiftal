#if os(Windows) || os(macOS)
import Foundation
import Swiftal
#if os(macOS)
import AppKit
#endif

@main
@MainActor
enum DesktopApp {
    static func main() throws {
        if CommandLine.arguments.contains("--smoke-test") {
            try smokeCheck()
            return
        }
        let model = Expedition()
        if CommandLine.arguments.contains("--terrain") { model.state.update { $0.explore(yearsAgo: 250_000_000) } }
        if CommandLine.arguments.contains("--follow") { model.state.update { $0.toggleFollowing() } }
        if CommandLine.arguments.contains("--play") { model.state.update { $0.toggleTravel() } }
        #if os(Windows)
        let host = model.makeHost()
        if CommandLine.arguments.contains("--record") {
            try recordPlayback(host, model: model)
            return
        }
        if CommandLine.arguments.contains("--benchmark") {
            try measurePlayback(host, model: model)
            return
        }
        try host.run(title: "지구 연대기 · 움직이는 대륙    /    EarthStory")
        #else
        let app = NSApplication.shared
        let delegate = try MacWindow(model: model)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
        #endif
    }
}

#if os(macOS)
@MainActor
private final class MacWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let window: NSWindow
    let model: Expedition
    private let clock: PlaybackLink

    init(model: Expedition) throws {
        self.model = model
        clock = PlaybackLink(model: model)
        model.setReduceMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let host = try SwiftalHostView(root: EarthStory(model: model), clearColor: ink)
        model.attach(to: host.engine)
        host.allowsKeyboardFocus = true
        let size = Expedition.initialSize
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(size.width), height: CGFloat(size.height)),
                          styleMask: [.titled, .resizable, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "지구 연대기 · 움직이는 대륙    /    EarthStory"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 340, height: 360)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let app = NSMenu(title: "EarthStory")
        menu.addItem(withTitle: "EarthStory", action: nil, keyEquivalent: "").submenu = app
        app.addItem(withTitle: "창 닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        app.addItem(withTitle: "EarthStory 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        clock.start(in: window)
        clock.setVisible(window.occlusionState.contains(.visible))
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @objc private func motionChanged(_ notification: Notification) {
        model.setReduceMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        clock.setVisible(window.occlusionState.contains(.visible))
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        clock.stop()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#endif
#endif
