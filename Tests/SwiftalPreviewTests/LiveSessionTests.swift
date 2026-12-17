#if os(macOS)
import AppKit
import Swiftal
import Testing
@testable import SwiftalPreview

@MainActor @Suite(.serialized) struct LiveSessionTests {
    private final class VisibleWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    @Test func remoteTapChangesTheActualSourceAndReturnsNewPixels() async throws {
        _ = NSApplication.shared
        let flag = Signal(false)
        let host = try SwiftalHostView(clearColor: .ground, context: SwiftalMetalContext.shared()) {
            Button(flag.value ? "After" : "Before") { flag.update { $0.toggle() } }
        }
        let window = VisibleWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        host.layoutSubtreeIfNeeded()
        let renderer = host.metalView.renderer
        let layer = try #require(host.metalView.layer as? CAMetalLayer)
        let scene = host.engine.buildSceneSync()
        let hit = try #require(scene.hitRegions.first).frame
        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveSession()
        let (stream, writer) = AsyncStream<(UInt16,String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0,$1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }
        var invitations = stream.makeAsyncIterator()
        let invitation = await invitations.next()
        let (port, key) = try #require(invitation)
        var remote: LiveSurface?
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: port, key: key) { vc in
                remote = vc.view as? LiveSurface
                remote?.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            }
        }
        defer { client.cancel() }
        // An un-ordered XCTest window has no display link. Drive the actual
        // drawable as the display link does, without capturing a desktop.
        for i in 0..<100 where (remote?.received ?? 0) == 0 {
            if remote != nil && i % 10 == 0 { _ = renderer.render(to: layer) }
            try await Task.sleep(for: .milliseconds(30))
        }
        let screen = try #require(remote)
        let before = try #require(screen.layer?.contents as! CGImage?)
        let data = try #require(before.dataProvider?.data)
        #expect(!flag.peek())
        screen.send(.down, location: .init(x: 5, y: 1))
        try await Task.sleep(for: .milliseconds(50))
        #expect(!flag.peek())
        let point = CGPoint(x: CGFloat(hit.x + hit.width / 2) * 2, y: CGFloat(hit.y + hit.height / 2) * 2 + 60)
        screen.send(.down, location: point)
        screen.send(.up, location: point)
        for i in 0..<100 {
            if i % 10 == 0 { _ = renderer.render(to: layer) }
            if flag.peek(), let img = screen.layer?.contents as! CGImage?,
               let after = img.dataProvider?.data, !CFEqual(data, after) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(flag.peek())
        #expect(host.engine.buildSceneSync().textRuns.contains { $0.text == "After" })
        let result = try #require(screen.layer?.contents as! CGImage?)
        #expect(!CFEqual(data, result.dataProvider?.data))
        #expect(screen.received > 1)
        publisher.stop()
        try await server.value
        try await client.value
        #expect(screen.layer?.contents == nil)
    }

    @Test func malformedFramesAreNotDecoded() {
        #expect(LiveFrame.decode(Data(repeating: 255, count: 64)) == nil)
        #expect(LiveFrame.decode(Data(repeating: 1, count: 7)) == nil)
    }
}
#endif
