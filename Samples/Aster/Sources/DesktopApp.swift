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
        let model = Observatory()
        #if os(Windows)
        let host = SwiftalWindowsHost(engine: model.makeEngine())
        // The Win32 host owns the main thread's message pump.
        let clock = Thread {
            while !Thread.current.isCancelled {
                model.tick()
                Thread.sleep(forTimeInterval: 0.06)
            }
        }
        clock.start()
        defer { clock.cancel() }
        try host.run(title: "Aster   •   Swiftal")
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
private final class MacWindow: NSObject, NSApplicationDelegate {
    let window: NSWindow
    let model: Observatory
    private var clock: Timer?

    init(model: Observatory) throws {
        self.model = model
        model.playing.value = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let host = try SwiftalHostView(root: Aster(model: model), clearColor: ink)
        model.attach(to: host.engine)
        host.allowsKeyboardFocus = true
        let size = Observatory.initialSize
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(size.width), height: CGFloat(size.height)),
                          styleMask: [.titled, .resizable, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Aster   •   Swiftal"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 340, height: 360)
        window.isReleasedWhenClosed = false
        window.contentView = host
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let app = NSMenu(title: "Aster")
        menu.addItem(withTitle: "Aster", action: nil, keyEquivalent: "").submenu = app
        app.addItem(withTitle: "창 닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        app.addItem(withTitle: "Aster 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        clock = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [model] _ in model.tick() }
    }

    func applicationWillTerminate(_ notification: Notification) { clock?.invalidate() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#endif
#endif
