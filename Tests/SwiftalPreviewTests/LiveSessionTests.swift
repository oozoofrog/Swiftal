#if os(macOS)
import AppKit
import CryptoKit
import Network
import Swiftal
import Testing
import os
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
        let scene = await host.engine.buildScene()
        let hit = try #require(scene.hitRegions.first).frame
        let publisher = PreviewLiveSession(loopbackOnly: true, transport: .tcpLossless)
        let viewer = PreviewLiveSession(transport: .tcpLossless)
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
            if remote != nil && i % 10 == 0 { _ = await renderer.render(to: layer) }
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
            if i % 10 == 0 { _ = await renderer.render(to: layer) }
            if flag.peek(), let img = screen.layer?.contents as! CGImage?,
               let after = img.dataProvider?.data, !CFEqual(data, after) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(flag.peek())
        #expect(await host.engine.buildScene().textRuns.contains { $0.text == "After" })
        let result = try #require(screen.layer?.contents as! CGImage?)
        #expect(!CFEqual(data, result.dataProvider?.data))
        #expect(screen.received > 1)
        publisher.stop()
        try await server.value
        try await client.value
        #expect(screen.layer?.contents == nil)
    }

    @Test func automaticSessionUsesQUICVideoHandlesTapAndDeliversLosslessSettle() async throws {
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
        let scene = await host.engine.buildScene()
        let hit = try #require(scene.hitRegions.first).frame
        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveSession(loopbackOnly: true)
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0, $1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }
        var invitations = stream.makeAsyncIterator()
        let (port, key) = try #require(await invitations.next())
        var remote: LiveSurface?
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: port, key: key) { vc in
                remote = vc.view as? LiveSurface
                remote?.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            }
        }
        defer { client.cancel() }

        for i in 0..<100 where (remote?.received ?? 0) == 0 {
            if remote != nil && i % 5 == 0 { _ = await renderer.render(to: layer) }
            try await Task.sleep(for: .milliseconds(25))
        }
        let screen = try #require(remote)
        #expect(publisher.activeTransport == .quicVideo)
        #expect(viewer.activeTransport == .quicVideo)
        #expect(screen.received >= 1)

        let point = CGPoint(x: CGFloat(hit.x + hit.width / 2) * 2, y: CGFloat(hit.y + hit.height / 2) * 2 + 60)
        screen.send(.down, location: point)
        screen.send(.up, location: point)
        let countAfterTap = screen.received
        for i in 0..<100 {
            if i % 5 == 0 { _ = await renderer.render(to: layer) }
            if flag.peek(), screen.received > countAfterTap { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(flag.peek())
        #expect(await host.engine.buildScene().textRuns.contains { $0.text == "After" })

        // Wait for the 150 ms debounced lossless LZFSE settle frame.
        for _ in 0..<80 where screen.settled == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(screen.settled >= 1)
        publisher.stop()
        try await server.value
        try await client.value
        #expect(screen.layer?.contents == nil)
    }

    @Test func automaticViewerFallsBackToLegacyTCPHost() async throws {
        let host = PreviewLiveLink(loopbackOnly: true)
        let viewer = PreviewLiveSession(loopbackOnly: true)
        let bytes = Data(repeating: 255, count: 4 * 8 * 8)
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let color = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(width: 8, height: 8, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32,
            space: color, bitmapInfo: [.byteOrder32Little, .init(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let packet = try #require(LiveFrame.encode(image))
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await host.listen(loopbackOnly: true, waiting: .seconds(5), lifetime: .seconds(10),
                                  onReady: { writer.yield(($0, $1)) },
                                  onConnect: { host.send(packet) },
                                  onMessage: { _ in })
        }
        defer { server.cancel(); host.stop(); viewer.stop() }
        var invitations = stream.makeAsyncIterator()
        let (port, key) = try #require(await invitations.next())
        var remote: LiveSurface?
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: port, key: key) { vc in
                remote = vc.view as? LiveSurface
                remote?.frame = NSRect(x: 0, y: 0, width: 160, height: 160)
            }
        }
        defer { client.cancel() }
        for _ in 0..<100 where (remote?.received ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let screen = try #require(remote)
        #expect(viewer.activeTransport == .tcpLossless)
        #expect(screen.received >= 1)
        host.stop()
        try await server.value
        try await client.value
    }

    @Test func legacyTCPViewerConnectsToAutomaticDualStackHost() async throws {
        _ = NSApplication.shared
        let host = try SwiftalHostView(clearColor: .ground, context: SwiftalMetalContext.shared()) {
            Button("Dual") {}
        }
        let window = VisibleWindow(contentRect: .init(x: 0, y: 0, width: 240, height: 140),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 140)
        host.layoutSubtreeIfNeeded()
        let renderer = host.metalView.renderer
        let layer = try #require(host.metalView.layer as? CAMetalLayer)
        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveLink()
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0, $1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }
        var invitations = stream.makeAsyncIterator()
        let (port, key) = try #require(await invitations.next())
        var receivedCount = 0
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: port, key: key, onConnect: {}, onMessage: { bytes in
                if LiveFrame.decode(bytes) != nil {
                    receivedCount += 1
                    publisher.stop()
                }
            })
        }
        defer { client.cancel() }
        for i in 0..<80 where receivedCount == 0 {
            if i % 5 == 0 { _ = await renderer.render(to: layer) }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await server.value
        try await client.value
        #expect(receivedCount >= 1)
    }

    @Test func automaticHostChoosesAPortThatIsFreeForTCP() async throws {
        _ = NSApplication.shared
        let host = try SwiftalHostView(clearColor: .ground, context: SwiftalMetalContext.shared()) {
            Button("Port") {}
        }
        let window = VisibleWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 120),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 120)
        host.layoutSubtreeIfNeeded()
        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveLink()
        var ports = [UInt16](), blocked: UInt16?, blocker: Int32 = -1
        publisher.willBindTCP = { port in
            // Another program can hold the port already. Then the session has to choose again anyway.
            if blocked == nil {
                blocker = Self.listeningSocket(port: port)
                if blocker >= 0 { blocked = port }
            }
            ports.append(port)
        }
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0, $1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close(); close(blocker) }
        var invitations = stream.makeAsyncIterator()
        let (port, key) = try #require(await invitations.next())
        try #require(blocked != nil && ports.count > 1)
        #expect(port == ports.last && port != blocked)
        var connected = false
        try await viewer.connect(host: "127.0.0.1", port: port, key: key, onConnect: {
            connected = true
            viewer.stop()
        }, onMessage: { _ in })
        #expect(connected)
        publisher.stop()
        try await server.value
    }

    /// Holds a loopback TCP port. Returns -1 if the port is not free.
    private static func listeningSocket(port: UInt16) -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else { close(descriptor); return -1 }
        return descriptor
    }

    @Test func automaticViewerDoesNotFallbackToTCPOnWrongKey() async throws {
        _ = NSApplication.shared
        let host = try SwiftalHostView(clearColor: .ground, context: SwiftalMetalContext.shared()) {
            Button("Auth") {}
        }
        let window = VisibleWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 120),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 120)
        host.layoutSubtreeIfNeeded()
        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveSession(loopbackOnly: true)
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0, $1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }
        var invitations = stream.makeAsyncIterator()
        let (port, realKey) = try #require(await invitations.next())
        let wrongKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        #expect(wrongKey != realKey)
        var viewerConnected = false
        do {
            try await viewer.connect(host: "127.0.0.1", port: port, key: wrongKey) { _ in
                viewerConnected = true
            }
            Issue.record("Expected authentication failure for wrong invitation key")
        } catch {
            #expect(!viewerConnected)
            #expect(viewer.activeTransport == nil)
        }
        publisher.stop()
        _ = try? await server.value
        #expect(publisher.activeTransport == nil || publisher.activeTransport == .quicVideo)
    }

    nonisolated private static func forwardProxy(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr != nil { from.cancel(); to.cancel(); return }
                    if !isComplete && error == nil { forwardProxy(from, to) }
                    else { from.cancel(); to.cancel() }
                })
            } else {
                from.cancel()
                to.cancel()
            }
        }
    }

    @Test func automaticTCPFallbackUpgradesToTCPVideoOverTCPRelay() async throws {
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
        let hit = try #require(await host.engine.buildScene().hitRegions.first).frame

        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveSession(loopbackOnly: true)
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0, $1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }
        var invitations = stream.makeAsyncIterator()
        let (hostPort, key) = try #require(await invitations.next())

        // TCP-only loopback proxy simulating MacCydeckRelay + LiveRelayClient (no UDP listener).
        let proxyQueue = DispatchQueue(label: "swiftal.test.tcp-relay-proxy")
        let proxyParams = NWParameters.tcp
        proxyParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        proxyParams.requiredInterfaceType = .loopback
        let proxyListener = try NWListener(using: proxyParams)
        let proxyPortBox = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let proxyConns = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
        let (proxyReadyStream, proxyReadyWriter) = AsyncStream<UInt16>.makeStream()
        proxyListener.stateUpdateHandler = { state in
            if case .ready = state, let p = proxyListener.port?.rawValue {
                proxyPortBox.withLock { $0 = p }
                proxyReadyWriter.yield(p)
                proxyReadyWriter.finish()
            }
        }
        proxyListener.newConnectionHandler = { clientConn in
            let upstream = NWConnection(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: hostPort)!,
                using: .tcp
            )
            proxyConns.withLock { $0.append(clientConn); $0.append(upstream) }
            clientConn.start(queue: proxyQueue)
            upstream.start(queue: proxyQueue)
            Self.forwardProxy(clientConn, upstream)
            Self.forwardProxy(upstream, clientConn)
        }
        proxyListener.start(queue: proxyQueue)
        defer {
            proxyListener.cancel()
            for conn in proxyConns.withLock({ let list = $0; $0.removeAll(); return list }) {
                conn.cancel()
            }
        }
        var proxyIter = proxyReadyStream.makeAsyncIterator()
        let proxyPort = try #require(await proxyIter.next())

        var remote: LiveSurface?
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: proxyPort, key: key) { vc in
                remote = vc.view as? LiveSurface
                remote?.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            }
        }
        defer { client.cancel() }

        for i in 0..<120 where (remote?.received ?? 0) == 0 || viewer.activeTransport != .tcpVideo {
            if remote != nil && i % 5 == 0 { _ = await renderer.render(to: layer) }
            try await Task.sleep(for: .milliseconds(25))
        }
        let screen = try #require(remote)
        #expect(publisher.activeTransport == .tcpVideo)
        #expect(viewer.activeTransport == .tcpVideo)
        #expect(screen.received >= 1)

        let point = CGPoint(x: CGFloat(hit.x + hit.width / 2) * 2, y: CGFloat(hit.y + hit.height / 2) * 2 + 60)
        screen.send(.down, location: point)
        screen.send(.up, location: point)
        let countAfterTap = screen.received
        for i in 0..<100 {
            if i % 5 == 0 { _ = await renderer.render(to: layer) }
            if flag.peek(), screen.received > countAfterTap { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(flag.peek())
        #expect(await host.engine.buildScene().textRuns.contains { $0.text == "After" })

        for _ in 0..<80 where screen.settled == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(screen.settled >= 1)
        publisher.stop()
        try await server.value
        try await client.value
        #expect(screen.layer?.contents == nil)
    }

    @Test func quicVideoSessionHandlesResolutionChangeAndSettleConsistency() async throws {
        _ = NSApplication.shared
        let host = try SwiftalHostView(clearColor: .ground, context: SwiftalMetalContext.shared()) {
            Button("Resize") {}
        }
        let window = VisibleWindow(contentRect: .init(x: 0, y: 0, width: 160, height: 120),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 160, height: 120)
        host.layoutSubtreeIfNeeded()
        let renderer = host.metalView.renderer
        let layer = try #require(host.metalView.layer as? CAMetalLayer)

        let publisher = PreviewLiveSession(loopbackOnly: true)
        let viewer = PreviewLiveSession(loopbackOnly: true)
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let server = Task {
            defer { writer.finish() }
            try await publisher.share(root: host, onReady: { writer.yield(($0, $1)) }, onConnect: {})
        }
        defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }
        var invitations = stream.makeAsyncIterator()
        let (port, key) = try #require(await invitations.next())
        var remote: LiveSurface?
        let client = Task {
            try await viewer.connect(host: "127.0.0.1", port: port, key: key) { vc in
                remote = vc.view as? LiveSurface
                remote?.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
            }
        }
        defer { client.cancel() }

        for i in 0..<100 where (remote?.received ?? 0) == 0 {
            if remote != nil && i % 5 == 0 { _ = await renderer.render(to: layer) }
            try await Task.sleep(for: .milliseconds(25))
        }
        let screen = try #require(remote)
        #expect(publisher.activeTransport == .quicVideo)
        #expect(viewer.activeTransport == .quicVideo)
        for _ in 0..<80 where screen.settled == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(screen.settled >= 1)
        let initialObj = try #require(screen.layer?.contents)
        let initialImage = initialObj as! CGImage
        let initialWidth = initialImage.width
        let initialHeight = initialImage.height

        let settleBefore = screen.settled
        window.setContentSize(NSSize(width: 240, height: 180))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 180)
        host.layoutSubtreeIfNeeded()
        _ = await host.engine.buildScene()
        for i in 0..<12 {
            _ = await renderer.render(to: layer)
            if i < 3 { try await Task.sleep(for: .milliseconds(20)) }
        }
        for _ in 0..<80 where screen.settled == settleBefore {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(screen.settled > settleBefore)
        let resizedObj = try #require(screen.layer?.contents)
        let resizedImage = resizedObj as! CGImage
        #expect(resizedImage.width > initialWidth)
        #expect(resizedImage.height > initialHeight)
        #expect(resizedImage.width == Int(layer.drawableSize.width))
        #expect(resizedImage.height == Int(layer.drawableSize.height))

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
