import AppKit
import CryptoKit
import Foundation
import Metal
import os
import QuartzCore
import Swiftal
import SwiftalDSL
import SwiftalPreview

private struct BenchStats {
    let median: Double
    let p95: Double
    let p99: Double
    let max: Double

    init(_ samples: [Double]) {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else {
            median = 0; p95 = 0; p99 = 0; max = 0
            return
        }
        func pct(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))
            return sorted[idx]
        }
        median = pct(0.50)
        p95 = pct(0.95)
        p99 = pct(0.99)
        max = sorted.last!
    }
}

private func fmt(_ value: Double, digits: Int = 2) -> String {
    String(format: "%.\(digits)f", value)
}

private func mb(_ bytes: Int) -> String {
    String(format: "%.2f MiB", Double(bytes) / (1024 * 1024))
}

private func kb(_ bytes: Int) -> String {
    String(format: "%.1f KiB", Double(bytes) / 1024)
}

private func mbps(bytes: Int, fps: Double) -> String {
    String(format: "%.1f", Double(bytes) * fps * 8.0 / 1_000_000.0)
}

private struct PreviewWorkload {
    let name: String
    let viewport: Size2D
    let scale: Float
    let needsGlassTexture: Bool
    let buildScene: () -> RenderScene
}

private func makeGlassBackdrop(width: Int, height: Int) throws -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { throw MetalRenderError.allocation }
    let w = CGFloat(width), h = CGFloat(height)
    ctx.translateBy(x: 0, y: h)
    ctx.scaleBy(x: 1, y: -1)
    func gradient(_ colors: [UInt32], _ start: CGPoint, _ end: CGPoint) {
        let stops = colors.map { hex -> CGColor in
            let c = ColorRGBA(hex: hex)
            return CGColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: 1)
        }
        let g = CGGradient(colorsSpace: space, colors: stops as CFArray, locations: nil)!
        ctx.drawLinearGradient(g, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    gradient([0x0e1132, 0x4235a5, 0xbf68df, 0xff987a], .zero, CGPoint(x: w * 0.1, y: h * 0.78))
    let bands: [[UInt32]] = [
        [0xffc196, 0xfb619c, 0x7625de],
        [0x66efff, 0x196cea, 0x221569],
        [0x8d75ff, 0x4222a2, 0x14123c],
        [0x3951ce, 0x18154b, 0x090c27]
    ]
    for (offset, colors) in bands.enumerated() {
        let f = CGFloat(offset)
        ctx.saveGState()
        ctx.move(to: CGPoint(x: -5, y: h))
        for x in stride(from: CGFloat(-5), through: w + 5, by: 4) {
            let y = h * 0.44 + f * h * 0.095 + h * 0.09 * sin(x / (w * 0.15) + f * 1.15)
                + h * 0.04 * cos(x / (w * 0.075) - f)
            ctx.addLine(to: CGPoint(x: x, y: y))
        }
        ctx.addLine(to: CGPoint(x: w + 5, y: h))
        ctx.clip()
        gradient(colors, CGPoint(x: w * 0.35, y: h * 0.3 + f * h * 0.08),
                 CGPoint(x: w * 0.42, y: h * 0.65 + f * h * 0.09))
        ctx.restoreGState()
    }
    ctx.setLineWidth(1.2)
    for n in 0..<40 {
        let f = CGFloat(n)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
        ctx.move(to: CGPoint(x: -5, y: h * 0.28 + f * h * 0.013))
        ctx.addCurve(to: CGPoint(x: w + 5, y: h * 0.24 + f * h * 0.017),
                     control1: CGPoint(x: w * 0.36, y: h * 0.27 + f * h * 0.022),
                     control2: CGPoint(x: w * 0.58, y: h * 0.90 - f * h * 0.008))
        ctx.strokePath()
    }
    guard let image = ctx.makeImage() else { throw MetalRenderError.allocation }
    return image
}

private func makeWorkloads() -> [PreviewWorkload] {
    let flat = PreviewWorkload(
        name: "Flat UI",
        viewport: Size2D(width: 640, height: 480),
        scale: 2,
        needsGlassTexture: false
    ) {
        let vp = Size2D(width: 640, height: 480)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        out.roundedRect(Rect2D(x: 16, y: 16, width: 608, height: 52), fill: ColorRGBA(hex: 0x161b22), cornerRadius: 12)
        out.text("Swiftal Remote Preview — Flat UI", frame: Rect2D(x: 32, y: 30, width: 420, height: 24),
                 font: .init(size: 16, weight: .semibold), color: .white)
        for row in 0..<2 {
            for col in 0..<3 {
                let x = Float(16 + col * 206), y = Float(84 + row * 190)
                out.roundedRect(Rect2D(x: x, y: y, width: 194, height: 174),
                                fill: ColorRGBA(hex: 0x1c2330), cornerRadius: 14)
                out.text("Panel \(row * 3 + col + 1)", frame: Rect2D(x: x + 16, y: y + 16, width: 160, height: 20),
                         font: .init(size: 14, weight: .medium), color: .white)
                out.roundedRect(Rect2D(x: x + 16, y: y + 122, width: 162, height: 34),
                                fill: ColorRGBA(hex: 0x2563eb), cornerRadius: 8)
                out.text("Action", frame: Rect2D(x: x + 16, y: y + 130, width: 162, height: 18),
                         font: .init(size: 13, weight: .semibold), color: .white, alignment: .center)
            }
        }
        return RenderScene(viewport: vp, scale: 2, clearColor: .ground, primitives: out.primitives, textRuns: out.textRuns)
    }

    let dashboard = PreviewWorkload(
        name: "Dashboard",
        viewport: Size2D(width: 1000, height: 640),
        scale: 2,
        needsGlassTexture: false
    ) {
        let vp = Size2D(width: 1000, height: 640)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        for row in 0..<24 {
            for col in 0..<48 {
                let v = Float((row * 48 + col * 7) % 100) / 100
                let base: ColorRGBA = v > 0.85 ? .danger : (v > 0.55 ? .amber : .cyan)
                let rect = Rect2D(x: Float(20 + col * 20), y: Float(64 + row * 23), width: 16, height: 18)
                out.roundedRect(rect, fill: base.opacity(0.35 + 0.65 * v), cornerRadius: 3)
            }
        }
        for i in 0..<8 {
            out.text("CH-\(i + 1)  62.4%  14.2 ms", frame: Rect2D(x: Float(20 + i * 120), y: 20, width: 116, height: 22),
                     font: .init(size: 11, weight: .medium, monospaced: true), color: .white.opacity(0.9))
        }
        return RenderScene(viewport: vp, scale: 2, clearColor: .ground, primitives: out.primitives, textRuns: out.textRuns)
    }

    let glass = PreviewWorkload(
        name: "Liquid Glass",
        viewport: Size2D(width: 1000, height: 640),
        scale: 2,
        needsGlassTexture: true
    ) {
        let vp = Size2D(width: 1000, height: 640)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        out.image(rect: out.bounds, textureKey: "preview.bench.glass")
        for (idx, cx) in [Float(200), 400, 600, 800].enumerated() {
            let frame = Rect2D(x: cx - 82, y: 210 + Float(idx % 2) * 32, width: 164, height: 164)
            var panel = RenderPrimitive(frame: frame, kind: .glassPanel, fill: ColorRGBA(hex: 0x162058),
                                        borderColor: .white.opacity(0.66), borderWidth: 1.4, cornerRadius: 44,
                                        opacity: 1, param0: 1, param1: 0.23, param2: 10, param3: 18)
            panel.glassGroup = 1
            out.emit(panel)
        }
        out.text("SWIFTAL LIQUID GLASS BENCHMARK", frame: Rect2D(x: 0, y: 42, width: 1000, height: 24),
                 font: .init(size: 14, weight: .semibold, monospaced: true, tracking: 2),
                 color: .white.opacity(0.85), alignment: .center)
        out.text("High-Entropy Refraction Surface", frame: Rect2D(x: 0, y: 78, width: 1000, height: 60),
                 font: .init(size: 44, weight: .semibold, tracking: -1), color: .white, alignment: .center)
        return RenderScene(viewport: vp, scale: 2, clearColor: .clear, primitives: out.primitives, textRuns: out.textRuns)
    }

    let retinaLarge = PreviewWorkload(
        name: "Retina Large (Glass)",
        viewport: Size2D(width: 1440, height: 900),
        scale: 2,
        needsGlassTexture: true
    ) {
        let vp = Size2D(width: 1440, height: 900)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        out.image(rect: out.bounds, textureKey: "preview.bench.glass")
        for row in 0..<3 {
            for col in 0..<4 {
                let x = Float(64 + col * 336), y = Float(110 + row * 250)
                var panel = RenderPrimitive(frame: Rect2D(x: x, y: y, width: 304, height: 214),
                                            kind: .glassPanel, fill: ColorRGBA(hex: 0x162058),
                                            borderColor: .white.opacity(0.55), borderWidth: 1.2, cornerRadius: 28,
                                            opacity: 1, param0: 1, param1: 0.22, param2: 10, param3: 16)
                panel.glassGroup = 1
                out.emit(panel)
                out.text("Module \(row * 4 + col + 1)", frame: Rect2D(x: x + 20, y: y + 20, width: 240, height: 24),
                         font: .init(size: 16, weight: .semibold), color: .white)
            }
        }
        return RenderScene(viewport: vp, scale: 2, clearColor: .clear, primitives: out.primitives, textRuns: out.textRuns)
    }

    return [flat, dashboard, glass, retinaLarge]
}

@MainActor
private final class BenchWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

private struct StageMeasurement {
    let workload: PreviewWorkload
    let pixelWidth: Int
    let pixelHeight: Int
    let rawBytes: Int
    let encodedBytes: Int?
    let renderOnlyMS: BenchStats
    let tapDeliveryMS: BenchStats
    let encodeMS: BenchStats?
    let sealMS: BenchStats?
    let openMS: BenchStats?
    let tcpOneWayMS: BenchStats?
    let tcpThroughputMBps: Double?
    let decodeMS: BenchStats?
}

@MainActor
private func makeMetalLayer(device: MTLDevice, viewport: Size2D, scale: Float) -> CAMetalLayer {
    let layer = CAMetalLayer()
    layer.device = device
    layer.pixelFormat = .bgra8Unorm
    layer.framebufferOnly = true
    layer.isOpaque = false
    layer.presentsWithTransaction = false
    layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    layer.contentsScale = CGFloat(scale)
    layer.frame = CGRect(x: 0, y: 0, width: CGFloat(viewport.width), height: CGFloat(viewport.height))
    layer.drawableSize = CGSize(width: CGFloat(viewport.width * scale), height: CGFloat(viewport.height * scale))
    return layer
}

@MainActor
private func captureTappedFrames(
    renderer: MetalBackgroundRenderer,
    layer: CAMetalLayer,
    samples: Int
) async throws -> (renderOnly: BenchStats, tapDelivery: BenchStats, lastImage: CGImage) {
    // 1. Baseline render submission without preview tap
    var renderOnly: [Double] = []
    for _ in 0..<3 { _ = await renderer.render(to: layer) }
    for _ in 0..<12 {
        let t0 = CACurrentMediaTime()
        _ = await renderer.render(to: layer)
        renderOnly.append((CACurrentMediaTime() - t0) * 1000)
        try await Task.sleep(for: .milliseconds(8))
    }

    // 2. Render with PreviewFrameTap enabled (respecting 15 fps pacing gate = 66.7 ms)
    let (stream, writer) = AsyncStream<(CGImage, Double)>.makeStream()
    renderer.setPreviewFrameHandler { image in
        writer.yield((image, CACurrentMediaTime()))
    }
    defer {
        renderer.setPreviewFrameHandler(nil)
        writer.finish()
    }
    var iterator = stream.makeAsyncIterator()
    var deliveries: [Double] = []
    var captured: CGImage?

    // Warmup 2 tapped frames + measure N samples
    for i in 0..<(samples + 2) {
        try await Task.sleep(for: .milliseconds(72))
        let t0 = CACurrentMediaTime()
        _ = await renderer.render(to: layer)
        guard let (img, deliveredAt) = await iterator.next() else {
            throw NSError(domain: "PreviewBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "Preview tap timed out"])
        }
        captured = img
        if i >= 2 {
            deliveries.append((deliveredAt - t0) * 1000)
        }
    }
    guard let captured else {
        throw NSError(domain: "PreviewBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "No captured image"])
    }
    return (BenchStats(renderOnly), BenchStats(deliveries), captured)
}

@MainActor
private func measureTCPLoopback(payload: Data, rounds: Int) async throws -> (oneWay: BenchStats, throughputMBps: Double) {
    let server = PreviewLiveLink(loopbackOnly: true)
    let client = PreviewLiveLink()
    let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
    let (readyStream, readyWriter) = AsyncStream<Void>.makeStream()
    let (recvStream, recvWriter) = AsyncStream<(Int, Double)>.makeStream()

    let serverTask = Task {
        defer { inviteWriter.finish(); readyWriter.finish() }
        try await server.listen(
            loopbackOnly: true, waiting: .seconds(10), lifetime: .seconds(60),
            onReady: { inviteWriter.yield(($0, $1)) },
            onConnect: { readyWriter.yield(()) },
            onMessage: { _ in }
        )
    }
    defer { serverTask.cancel(); server.stop(); client.stop() }

    var inviteIter = inviteStream.makeAsyncIterator()
    guard let (port, key) = await inviteIter.next() else {
        throw NSError(domain: "PreviewBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "Listener did not start"])
    }

    let clientTask = Task {
        defer { recvWriter.finish() }
        try await client.connect(
            host: "127.0.0.1", port: port, key: key,
            onConnect: {},
            onMessage: { data in recvWriter.yield((data.count, CACurrentMediaTime())) }
        )
    }
    defer { clientTask.cancel() }

    var readyIter = readyStream.makeAsyncIterator()
    _ = await readyIter.next()
    var recvIter = recvStream.makeAsyncIterator()

    // Warmup 3 frames
    for _ in 0..<3 {
        server.send(payload)
        _ = await recvIter.next()
    }

    // Measure one-way per-frame wire time (MainActor send -> seal -> TCP -> chunked MainActor read -> open -> onMessage)
    var samples: [Double] = []
    let burstStart = CACurrentMediaTime()
    for _ in 0..<rounds {
        let t0 = CACurrentMediaTime()
        server.send(payload)
        guard let (bytes, t1) = await recvIter.next(), bytes == payload.count else {
            throw NSError(domain: "PreviewBench", code: 4, userInfo: [NSLocalizedDescriptionKey: "TCP frame mismatch"])
        }
        samples.append((t1 - t0) * 1000)
    }
    let burstElapsed = CACurrentMediaTime() - burstStart
    let throughputMBps = (Double(payload.count * rounds) / (1024 * 1024)) / max(burstElapsed, 1e-6)

    server.stop()
    try? await serverTask.value
    try? await clientTask.value
    return (BenchStats(samples), throughputMBps)
}

@MainActor
private func measureReverseEventContention(framePayload: Data, eventCount: Int) async throws -> (idle: BenchStats, under15fps: BenchStats, underSaturation: BenchStats) {
    func runMode(frameIntervalMS: Int?) async throws -> BenchStats {
        let server = PreviewLiveLink(loopbackOnly: true)
        let client = PreviewLiveLink()
        let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
        let (serverReadyStream, serverReadyWriter) = AsyncStream<Void>.makeStream()
        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let (eventStream, eventWriter) = AsyncStream<Double>.makeStream()

        let serverTask = Task {
            defer { inviteWriter.finish(); serverReadyWriter.finish(); eventWriter.finish() }
            try await server.listen(
                loopbackOnly: true, waiting: .seconds(10), lifetime: .seconds(60),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { serverReadyWriter.yield(()); serverReadyWriter.finish() },
                onMessage: { _ in eventWriter.yield(CACurrentMediaTime()) }
            )
        }
        defer { serverTask.cancel(); server.stop(); client.stop() }

        var inviteIter = inviteStream.makeAsyncIterator()
        let (port, key) = await inviteIter.next()!
        let clientTask = Task {
            defer { clientReadyWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: port, key: key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onMessage: { _ in }
            )
        }
        defer { clientTask.cancel() }

        var serverReadyIter = serverReadyStream.makeAsyncIterator()
        _ = await serverReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()
        var eventIter = eventStream.makeAsyncIterator()

        let eventBytes = try JSONEncoder().encode(LiveEvent(kind: .drag, x: 0.42, y: 0.63))

        let floodTask: Task<Void, Never>? = frameIntervalMS.map { interval in
            Task { @MainActor in
                while !Task.isCancelled {
                    server.send(framePayload)
                    if interval > 0 {
                        try? await Task.sleep(for: .milliseconds(interval))
                    } else {
                        await Task.yield()
                    }
                }
            }
        }
        defer { floodTask?.cancel() }

        // Warmup
        for _ in 0..<3 {
            client.send(eventBytes)
            _ = await eventIter.next()
        }

        var samples: [Double] = []
        for _ in 0..<eventCount {
            let t0 = CACurrentMediaTime()
            client.send(eventBytes)
            guard let t1 = await eventIter.next() else { break }
            samples.append((t1 - t0) * 1000)
            try await Task.sleep(for: .milliseconds(16))
        }
        floodTask?.cancel()
        server.stop()
        try? await serverTask.value
        try? await clientTask.value
        return BenchStats(samples)
    }

    let idle = try await runMode(frameIntervalMS: nil)
    let under15fps = try await runMode(frameIntervalMS: 67)
    let underSaturation = try await runMode(frameIntervalMS: 0)
    return (idle, under15fps, underSaturation)
}

@MainActor
private func measureSessionMotionToPhoton(rounds: Int) async throws -> (inputMS: BenchStats, returnMS: BenchStats, totalMS: BenchStats) {
    let step = Signal(0)
    let hostInputAt = OSAllocatedUnfairLock(initialState: 0.0)
    let host = try SwiftalHostView(clearColor: .ground, context: SwiftalMetalContext.shared()) {
        let count = step.value
        SwiftalDSL.VStack(alignment: .leading, spacing: 12) {
            Text("Motion-to-Photon Step: \(count)")
            Button("Toggle \(count)") {
                hostInputAt.withLock { $0 = CACurrentMediaTime() }
                step.update { $0 += 1 }
            }
        }.padding(24)
    }
    let rect = NSRect(x: 0, y: 0, width: 640, height: 480)
    let window = BenchWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.frame = rect
    host.layoutSubtreeIfNeeded()
    let renderer = host.metalView.renderer
    let layer = try {
        guard let l = host.metalView.layer as? CAMetalLayer else {
            throw NSError(domain: "PreviewBench", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing CAMetalLayer"])
        }
        return l
    }()
    let scene = await host.engine.buildScene()
    guard let hit = scene.hitRegions.first?.frame else {
        throw NSError(domain: "PreviewBench", code: 6, userInfo: [NSLocalizedDescriptionKey: "Missing button hit region"])
    }

    let publisher = PreviewLiveSession(loopbackOnly: true)
    let viewer = PreviewLiveSession()
    let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
    let server = Task {
        defer { inviteWriter.finish() }
        try await publisher.share(root: host, onReady: { inviteWriter.yield(($0, $1)) }, onConnect: {})
    }
    defer { server.cancel(); publisher.stop(); viewer.stop(); window.contentView = nil; window.close() }

    var inviteIter = inviteStream.makeAsyncIterator()
    let (port, key) = await inviteIter.next()!

    var remote: LiveSurface?
    let client = Task {
        try await viewer.connect(host: "127.0.0.1", port: port, key: key) { vc in
            remote = vc.view as? LiveSurface
            remote?.frame = rect
        }
    }
    defer { client.cancel() }

    // Wait for first frame
    for _ in 0..<60 where (remote?.received ?? 0) == 0 {
        if remote != nil { _ = await renderer.render(to: layer) }
        try await Task.sleep(for: .milliseconds(25))
    }
    guard let surface = remote else {
        throw NSError(domain: "PreviewBench", code: 7, userInfo: [NSLocalizedDescriptionKey: "Viewer surface not attached"])
    }

    let clickPoint = CGPoint(x: CGFloat(hit.x + hit.width / 2), y: CGFloat(hit.y + hit.height / 2))
    var inputSamples: [Double] = []
    var returnSamples: [Double] = []
    var totalSamples: [Double] = []

    for round in 0..<(rounds + 2) {
        // Ensure 15 fps tap gate is ready so we measure pipeline latency rather than artificial 66.7ms pacing sleep.
        try await Task.sleep(for: .milliseconds(75))
        let prevReceived = surface.received
        let prevStep = step.peek()
        let t0 = CACurrentMediaTime()
        surface.send(.down, location: clickPoint)
        surface.send(.up, location: clickPoint)

        // Wait for host to process click, rebuild scene, then render immediately (simulating next display-link tick)
        while step.peek() == prevStep {
            try await Task.sleep(for: .microseconds(250))
        }
        let tHost = hostInputAt.withLock { $0 }
        await host.engine.buildScene()
        _ = await renderer.render(to: layer)

        // Wait until viewer decodes and commits the updated frame to CALayer.contents
        while surface.received == prevReceived {
            try await Task.sleep(for: .microseconds(250))
        }
        let tVisual = CACurrentMediaTime()

        if round >= 2 {
            inputSamples.append((tHost - t0) * 1000)
            returnSamples.append((tVisual - tHost) * 1000)
            totalSamples.append((tVisual - t0) * 1000)
        }
    }

    publisher.stop()
    try? await server.value
    try? await client.value
    return (BenchStats(inputSamples), BenchStats(returnSamples), BenchStats(totalSamples))
}

@MainActor
func runPreviewBench() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("# SwiftalPreview Baseline Benchmark · \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Measures current pipeline: PreviewFrameTap (≤15 fps BGRA8 readback) → LiveFrame (LZFSE) → LiveRecords (ChaCha20-Poly1305) → PreviewLiveLink (TCP loopback @MainActor) → LiveFrame.decode.")
    print("All times in ms (median / P95). Local loopback only; Wi-Fi RTT and packet loss are NOT included.\n")

    let workloads = makeWorkloads()
    var results: [StageMeasurement] = []

    for workload in workloads {
        let r = try MetalBackgroundRenderer()
        let pw = Int(workload.viewport.width * workload.scale)
        let ph = Int(workload.viewport.height * workload.scale)
        if workload.needsGlassTexture {
            try r.textures.register(makeGlassBackdrop(width: pw, height: ph), for: "preview.bench.glass")
        }
        let scene = workload.buildScene()
        r.submit(scene: scene)
        let layer = makeMetalLayer(device: r.device, viewport: workload.viewport, scale: workload.scale)

        let (renderOnly, tapDelivery, image) = try await captureTappedFrames(renderer: r, layer: layer, samples: 10)
        let rawBytes = image.width * image.height * 4

        // Stage 2: LZFSE Encode
        let firstEncoded = LiveFrame.encode(image)
        var encodeStats: BenchStats?
        var sealStats: BenchStats?
        var openStats: BenchStats?
        var tcpStats: BenchStats?
        var tcpMBps: Double?
        var decodeStats: BenchStats?

        if let encoded = firstEncoded {
            // Warmup + measure encode
            for _ in 0..<3 { _ = LiveFrame.encode(image) }
            var encTimes: [Double] = []
            for _ in 0..<15 {
                let t0 = CACurrentMediaTime()
                _ = LiveFrame.encode(image)
                encTimes.append((CACurrentMediaTime() - t0) * 1000)
            }
            encodeStats = BenchStats(encTimes)

            // Stage 3: ChaCha20-Poly1305 seal + open
            let secret = SymmetricKey(size: .bits256)
            let transcript = Data(repeating: 0xAB, count: 64)
            var tx = LiveRecords(secret: secret, transcript: transcript, frames: true)
            var rx = LiveRecords(secret: secret, transcript: transcript, frames: true)
            for _ in 0..<3 {
                let pkt = try tx.seal(encoded)
                _ = try rx.open(header: pkt.prefix(4), sealed: pkt.dropFirst(4))
            }
            var sealTimes: [Double] = []
            var openTimes: [Double] = []
            for _ in 0..<20 {
                let t0 = CACurrentMediaTime()
                let pkt = try tx.seal(encoded)
                let t1 = CACurrentMediaTime()
                _ = try rx.open(header: pkt.prefix(4), sealed: pkt.dropFirst(4))
                let t2 = CACurrentMediaTime()
                sealTimes.append((t1 - t0) * 1000)
                openTimes.append((t2 - t1) * 1000)
            }
            sealStats = BenchStats(sealTimes)
            openStats = BenchStats(openTimes)

            // Stage 4: TCP Loopback via PreviewLiveLink
            let (wire, mbpsRate) = try await measureTCPLoopback(payload: encoded, rounds: 25)
            tcpStats = wire
            tcpMBps = mbpsRate

            // Stage 5: LZFSE Decode
            for _ in 0..<3 { _ = LiveFrame.decode(encoded) }
            var decTimes: [Double] = []
            for _ in 0..<15 {
                let t0 = CACurrentMediaTime()
                _ = LiveFrame.decode(encoded)
                decTimes.append((CACurrentMediaTime() - t0) * 1000)
            }
            decodeStats = BenchStats(decTimes)
        }

        results.append(StageMeasurement(
            workload: workload,
            pixelWidth: image.width,
            pixelHeight: image.height,
            rawBytes: rawBytes,
            encodedBytes: firstEncoded?.count,
            renderOnlyMS: renderOnly,
            tapDeliveryMS: tapDelivery,
            encodeMS: encodeStats,
            sealMS: sealStats,
            openMS: openStats,
            tcpOneWayMS: tcpStats,
            tcpThroughputMBps: tcpMBps,
            decodeMS: decodeStats
        ))
    }

    print("## 1. Payload Size & Implied Wire Bandwidth (LZFSE, 4 MiB Frame Cap)\n")
    print("| Workload | Resolution (px) | Raw BGRA | LZFSE Size | Ratio | Est. 15 fps (Mbps) | Est. 60 fps (Mbps) | Status |")
    print("|---|---|---:|---:|---:|---:|---:|---|")
    for m in results {
        let res = "\(m.pixelWidth)×\(m.pixelHeight)"
        if let enc = m.encodedBytes {
            let ratio = String(format: "%.1f×", Double(m.rawBytes) / Double(enc))
            print("| \(m.workload.name) | \(res) | \(mb(m.rawBytes)) | \(kb(enc)) | \(ratio) | \(mbps(bytes: enc, fps: 15)) | \(mbps(bytes: enc, fps: 60)) | OK |")
        } else {
            print("| \(m.workload.name) | \(res) | \(mb(m.rawBytes)) | > 4 MiB | — | — | — | **EXCEEDS 4 MiB CAP (fails)** |")
        }
    }

    print("\n## 2. Per-Stage Latency Breakdown (Median / P95 ms)\n")
    print("| Workload | Render only | GPU Tap+Readback | LZFSE Encode | Seal+Open (Crypto) | TCP Loopback (1-way) | LZFSE Decode | Sum (med) | Loopback Max FPS |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for m in results {
        let renderCol = "\(fmt(m.renderOnlyMS.median)) / \(fmt(m.renderOnlyMS.p95))"
        let tapCol = "\(fmt(m.tapDeliveryMS.median)) / \(fmt(m.tapDeliveryMS.p95))"
        if let enc = m.encodeMS, let seal = m.sealMS, let open = m.openMS,
           let tcp = m.tcpOneWayMS, let dec = m.decodeMS, let encBytes = m.encodedBytes, let mbpsRate = m.tcpThroughputMBps {
            let cryptoMed = seal.median + open.median
            let cryptoP95 = seal.p95 + open.p95
            // Note: TCP Loopback already includes seal+open on wire, so serial sum avoids double-counting crypto
            let totalMed = m.tapDeliveryMS.median + enc.median + tcp.median + dec.median
            let maxWireFPS = (mbpsRate * 1024 * 1024) / Double(encBytes)
            print("| \(m.workload.name) | \(renderCol) | \(tapCol) | \(fmt(enc.median)) / \(fmt(enc.p95)) | \(fmt(cryptoMed)) / \(fmt(cryptoP95)) | \(fmt(tcp.median)) / \(fmt(tcp.p95)) | \(fmt(dec.median)) / \(fmt(dec.p95)) | **\(fmt(totalMed))** | \(fmt(maxWireFPS, digits: 0)) fps (\(fmt(mbpsRate, digits: 0)) MiB/s) |")
        } else {
            print("| \(m.workload.name) | \(renderCol) | \(tapCol) | FAIL | — | — | — | — | — |")
        }
    }
    print("\n*Note: TCP Loopback (1-way) includes `LiveRecords.seal` + `NWConnection` + 64 KiB `@MainActor` receive loop + `LiveRecords.open`. `Sum (med)` = Tap + Encode + TCP Loopback + Decode (no crypto double-count).*")

    // Section 3: Reverse-channel LiveEvent contention under load
    if let heavy = results.last(where: { $0.encodedBytes != nil }), let bytes = heavy.encodedBytes {
        let payload = Data(repeating: 0x5A, count: bytes)
        let contention = try await measureReverseEventContention(framePayload: payload, eventCount: 25)
        print("\n## 3. Reverse Input (`LiveEvent`) Latency Under Frame Traffic · Payload \(kb(bytes))\n")
        print("| Condition | Median (ms) | P95 (ms) | P99 (ms) | Max (ms) |")
        print("|---|---:|---:|---:|---:|")
        print("| Idle (no frames) | \(fmt(contention.idle.median)) | \(fmt(contention.idle.p95)) | \(fmt(contention.idle.p99)) | \(fmt(contention.idle.max)) |")
        print("| Streaming @ 15 fps | \(fmt(contention.under15fps.median)) | \(fmt(contention.under15fps.p95)) | \(fmt(contention.under15fps.p99)) | \(fmt(contention.under15fps.max)) |")
        print("| Saturated (back-to-back) | \(fmt(contention.underSaturation.median)) | \(fmt(contention.underSaturation.p95)) | \(fmt(contention.underSaturation.p99)) | \(fmt(contention.underSaturation.max)) |")
    }

    // Section 4: Full PreviewLiveSession E2E Motion-to-Photon (640×480 @2x)
    let e2e = try await measureSessionMotionToPhoton(rounds: 10)
    print("\n## 4. Full `PreviewLiveSession` End-to-End Motion-to-Photon (640×480 @2x, Loopback)\n")
    print("Click on viewer `LiveSurface` → TCP `LiveEvent` → Host `Signal` mutation + render → `PreviewFrameTap` → LZFSE → TCP → `LiveSurface` `CALayer.contents` update (excludes 15 fps pacing wait).\n")
    print("| Metric | Median (ms) | P95 (ms) | Max (ms) |")
    print("|---|---:|---:|---:|")
    print("| Viewer click → Host `Signal` handler | \(fmt(e2e.inputMS.median)) | \(fmt(e2e.inputMS.p95)) | \(fmt(e2e.inputMS.max)) |")
    print("| Host render → Viewer `CALayer.contents` | \(fmt(e2e.returnMS.median)) | \(fmt(e2e.returnMS.p95)) | \(fmt(e2e.returnMS.max)) |")
    print("| **Total Motion-to-Photon** | **\(fmt(e2e.totalMS.median))** | **\(fmt(e2e.totalMS.p95))** | **\(fmt(e2e.totalMS.max))** |")
}

@MainActor
private func measureQUICLoopback(payload: Data, rounds: Int) async throws -> (handshakeMS: Double, oneWay: BenchStats, throughputMBps: Double) {
    let server = PreviewQUICLink(loopbackOnly: true)
    let client = PreviewQUICLink(loopbackOnly: true)
    let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
    let (readyStream, readyWriter) = AsyncStream<Double>.makeStream()
    let (recvStream, recvWriter) = AsyncStream<(Int, Double)>.makeStream()

    let serverTask = Task {
        defer { inviteWriter.finish(); readyWriter.finish() }
        try await server.listen(
            waiting: .seconds(10), lifetime: .seconds(60),
            onReady: { inviteWriter.yield(($0, $1)) },
            onConnect: { readyWriter.yield(CACurrentMediaTime()) },
            onEvent: { _ in }
        )
    }
    defer { serverTask.cancel(); server.stop(); client.stop() }

    var inviteIter = inviteStream.makeAsyncIterator()
    guard let (port, key) = await inviteIter.next() else {
        throw NSError(domain: "PreviewBench", code: 10, userInfo: [NSLocalizedDescriptionKey: "QUIC listener did not start"])
    }

    let connectStart = CACurrentMediaTime()
    let clientTask = Task {
        defer { recvWriter.finish() }
        try await client.connect(
            host: "127.0.0.1", port: port, key: key,
            onConnect: {},
            onFrame: { data in recvWriter.yield((data.count, CACurrentMediaTime())) }
        )
    }
    defer { clientTask.cancel() }

    var readyIter = readyStream.makeAsyncIterator()
    guard let connectedAt = await readyIter.next() else {
        throw NSError(domain: "PreviewBench", code: 11, userInfo: [NSLocalizedDescriptionKey: "QUIC handshake failed"])
    }
    let handshakeMS = (connectedAt - connectStart) * 1000
    var recvIter = recvStream.makeAsyncIterator()

    // Warmup 3 frames
    for _ in 0..<3 {
        server.send(payload)
        _ = await recvIter.next()
    }

    var samples: [Double] = []
    let burstStart = CACurrentMediaTime()
    for _ in 0..<rounds {
        let t0 = CACurrentMediaTime()
        server.send(payload)
        guard let (bytes, t1) = await recvIter.next(), bytes == payload.count else {
            throw NSError(domain: "PreviewBench", code: 12, userInfo: [NSLocalizedDescriptionKey: "QUIC frame mismatch"])
        }
        samples.append((t1 - t0) * 1000)
    }
    let burstElapsed = CACurrentMediaTime() - burstStart
    let throughputMBps = (Double(payload.count * rounds) / (1024 * 1024)) / max(burstElapsed, 1e-6)

    server.stop()
    try? await serverTask.value
    try? await clientTask.value
    return (handshakeMS, BenchStats(samples), throughputMBps)
}

@MainActor
private func measureQUICReverseEventContention(framePayload: Data, eventCount: Int) async throws -> (idle: BenchStats, under15fps: BenchStats, underSaturation: BenchStats) {
    func runMode(frameIntervalMS: Int?) async throws -> BenchStats {
        let server = PreviewQUICLink(loopbackOnly: true)
        let client = PreviewQUICLink(loopbackOnly: true)
        let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
        let (serverReadyStream, serverReadyWriter) = AsyncStream<Void>.makeStream()
        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let (eventStream, eventWriter) = AsyncStream<Double>.makeStream()

        let serverTask = Task {
            defer { inviteWriter.finish(); serverReadyWriter.finish(); eventWriter.finish() }
            try await server.listen(
                waiting: .seconds(10), lifetime: .seconds(60),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { serverReadyWriter.yield(()); serverReadyWriter.finish() },
                onEvent: { _ in eventWriter.yield(CACurrentMediaTime()) }
            )
        }
        defer { serverTask.cancel(); server.stop(); client.stop() }

        var inviteIter = inviteStream.makeAsyncIterator()
        let (port, key) = await inviteIter.next()!
        let clientTask = Task {
            defer { clientReadyWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: port, key: key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onFrame: { _ in }
            )
        }
        defer { clientTask.cancel() }

        var serverReadyIter = serverReadyStream.makeAsyncIterator()
        _ = await serverReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()
        var eventIter = eventStream.makeAsyncIterator()

        let eventBytes = try JSONEncoder().encode(LiveEvent(kind: .drag, x: 0.42, y: 0.63))

        let floodTask: Task<Void, Never>? = frameIntervalMS.map { interval in
            Task {
                while !Task.isCancelled {
                    server.send(framePayload)
                    if interval > 0 {
                        try? await Task.sleep(for: .milliseconds(interval))
                    } else {
                        try? await Task.sleep(for: .milliseconds(2))
                    }
                }
            }
        }
        defer { floodTask?.cancel() }

        for _ in 0..<3 {
            client.send(eventBytes)
            _ = await eventIter.next()
        }

        var samples: [Double] = []
        for _ in 0..<eventCount {
            let t0 = CACurrentMediaTime()
            client.send(eventBytes)
            guard let t1 = await eventIter.next() else { break }
            samples.append((t1 - t0) * 1000)
            try await Task.sleep(for: .milliseconds(16))
        }
        floodTask?.cancel()
        server.stop()
        try? await serverTask.value
        try? await clientTask.value
        return BenchStats(samples)
    }

    let idle = try await runMode(frameIntervalMS: nil)
    let under15fps = try await runMode(frameIntervalMS: 67)
    let underSaturation = try await runMode(frameIntervalMS: 0)
    return (idle, under15fps, underSaturation)
}

@MainActor
func runQUICComparisonBench() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("# SwiftalPreview Transport A/B: TCP (`PreviewLiveLink`) vs QUIC (`PreviewQUICLink`)")
    print("Host: \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · Loopback (`127.0.0.1`)\n")

    let cases: [(String, Int)] = [
        ("HEVC 60fps target (32 KiB)", 32 * 1024),
        ("Dashboard LZFSE (277 KiB)", 277 * 1024),
        ("Liquid Glass LZFSE (1.84 MiB)", 1844 * 1024),
        ("Retina Large LZFSE (3.21 MiB)", 3210 * 1024)
    ]

    print("## 1. One-Way Frame Wire Latency & Throughput (25 rounds, Median / P95 ms)\n")
    print("| Payload | TCP 1-way (ms) | QUIC 1-way (ms) | Speedup | TCP Throughput | QUIC Throughput | QUIC Handshake |")
    print("|---|---:|---:|---:|---:|---:|---:|")

    for (label, size) in cases {
        let payload = Data(repeating: 0x5A, count: size)
        let (tcpOneWay, tcpMBps) = try await measureTCPLoopback(payload: payload, rounds: 25)
        let (quicHS, quicOneWay, quicMBps) = try await measureQUICLoopback(payload: payload, rounds: 25)
        let speedup = tcpOneWay.median / max(quicOneWay.median, 1e-6)
        print("| \(label) | \(fmt(tcpOneWay.median)) / \(fmt(tcpOneWay.p95)) | \(fmt(quicOneWay.median)) / \(fmt(quicOneWay.p95)) | **\(fmt(speedup))×** | \(fmt(tcpMBps, digits: 0)) MiB/s | \(fmt(quicMBps, digits: 0)) MiB/s | \(fmt(quicHS)) ms |")
    }

    let heavy = Data(repeating: 0x5A, count: 3210 * 1024)
    let tcpContention = try await measureReverseEventContention(framePayload: heavy, eventCount: 25)
    let quicContention = try await measureQUICReverseEventContention(framePayload: heavy, eventCount: 25)

    print("\n## 2. Reverse Input (`LiveEvent`) Latency Under 3.21 MiB Frame Load (ms)\n")
    print("| Condition | TCP med / P95 / P99 / max | QUIC med / P95 / P99 / max |")
    print("|---|---:|---:|")
    print("| Idle | \(fmt(tcpContention.idle.median)) / \(fmt(tcpContention.idle.p95)) / \(fmt(tcpContention.idle.p99)) / \(fmt(tcpContention.idle.max)) | \(fmt(quicContention.idle.median)) / \(fmt(quicContention.idle.p95)) / \(fmt(quicContention.idle.p99)) / \(fmt(quicContention.idle.max)) |")
    print("| Streaming @ 15 fps | \(fmt(tcpContention.under15fps.median)) / \(fmt(tcpContention.under15fps.p95)) / \(fmt(tcpContention.under15fps.p99)) / \(fmt(tcpContention.under15fps.max)) | \(fmt(quicContention.under15fps.median)) / \(fmt(quicContention.under15fps.p95)) / \(fmt(quicContention.under15fps.p99)) / \(fmt(quicContention.under15fps.max)) |")
    print("| Saturated | \(fmt(tcpContention.underSaturation.median)) / \(fmt(tcpContention.underSaturation.p95)) / \(fmt(tcpContention.underSaturation.p99)) / \(fmt(tcpContention.underSaturation.max)) | \(fmt(quicContention.underSaturation.median)) / \(fmt(quicContention.underSaturation.p95)) / \(fmt(quicContention.underSaturation.p99)) / \(fmt(quicContention.underSaturation.max)) |")
}
