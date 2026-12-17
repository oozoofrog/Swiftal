#if os(iOS)
import Testing
import UIKit
@testable import SwiftalPreview

@MainActor struct UIKitLiveSurfaceTests {
    @Test func loopbackDecodesFramesAndReturnsNormalizedTaps() async throws {
        let host = PreviewLiveLink(loopbackOnly: true)
        let viewer = PreviewLiveSession(loopbackOnly: true)
        let bytes = Data(repeating: 255, count: 4 * 8 * 8)
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let color = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(width: 8, height: 8, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32,
            space: color, bitmapInfo: [.byteOrder32Little, .init(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let packet = try #require(LiveFrame.encode(image))
        var events: [LiveEvent] = []
        let (stream, sender) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { sender.finish() }
            try await host.listen(loopbackOnly: true, waiting: .seconds(4), lifetime: .seconds(5),
                                  onReady: { sender.yield(($0, $1)) },
                                  onConnect: { host.send(packet) },
                                  onMessage: { data in
                if let event = try? JSONDecoder().decode(LiveEvent.self, from: data) {
                    events.append(event)
                    if event.kind == .up { host.stop() }
                }
            })
        }
        defer { server.cancel(); host.stop(); viewer.stop() }
        var invitations = stream.makeAsyncIterator()
        let invitation = await invitations.next()
        let (port, key) = try #require(invitation)
        var view: LiveSurface?
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: port, key: key) { controller in
                controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
                view = controller.view as? LiveSurface
            }
        }
        defer { client.cancel() }
        for _ in 0..<100 where (view?.received ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let screen = try #require(view)
        #expect(screen.layer.contents != nil)
        let location = CGPoint(x: 195, y: 400)
        var touch = try #require(LiveTouch(at: location, time: 0, pixels: CGSize(width: 8, height: 8), bounds: screen.bounds))
        for event in touch.move(to: location, time: 0.1, end: true) { screen.emit?(event) }
        try await server.value
        try await client.value
        #expect(events.map(\.kind) == [.down, .up])
        #expect(events.first?.x == 0.5 && events.first?.y == 0.5)
        #expect(screen.layer.contents == nil)
    }
}
#endif
