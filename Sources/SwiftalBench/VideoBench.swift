import AppKit
import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore
import Swiftal
import SwiftalDSL
import SwiftalPreview
import os

private struct VideoStats {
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

private func vfmt(_ value: Double, digits: Int = 2) -> String {
    String(format: "%.\(digits)f", value)
}

private func vkb(_ bytes: Int) -> String {
    String(format: "%.1f KiB", Double(bytes) / 1024.0)
}

private func vmbps(bytes: Double, fps: Double) -> String {
    String(format: "%.1f", bytes * fps * 8.0 / 1_000_000.0)
}

private struct AnimatedWorkload {
    let name: String
    let viewport: Size2D
    let scale: Float
    let needsGlassTexture: Bool
    let buildScene: (Int) -> RenderScene
}

private func makeVideoGlassBackdrop(width: Int, height: Int) throws -> CGImage {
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

private func makeAnimatedWorkloads() -> [AnimatedWorkload] {
    let flat = AnimatedWorkload(
        name: "Flat UI",
        viewport: Size2D(width: 640, height: 480),
        scale: 2,
        needsGlassTexture: false
    ) { frame in
        let vp = Size2D(width: 640, height: 480)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        out.roundedRect(Rect2D(x: 16, y: 16, width: 608, height: 52), fill: ColorRGBA(hex: 0x161b22), cornerRadius: 12)
        out.text("Swiftal Remote Preview — Frame \(frame)", frame: Rect2D(x: 32, y: 30, width: 460, height: 24),
                 font: .init(size: 16, weight: .semibold), color: .white)
        let activeIdx = frame % 6
        let slide = Float(sin(Double(frame) * 0.12) * 10)
        for row in 0..<2 {
            for col in 0..<3 {
                let idx = row * 3 + col
                let x = Float(16 + col * 206), y = Float(84 + row * 190) + (idx == activeIdx ? slide : 0)
                let bg = idx == activeIdx ? ColorRGBA(hex: 0x243452) : ColorRGBA(hex: 0x1c2330)
                out.roundedRect(Rect2D(x: x, y: y, width: 194, height: 174), fill: bg, cornerRadius: 14)
                out.text("Panel \(idx + 1)", frame: Rect2D(x: x + 16, y: y + 16, width: 160, height: 20),
                         font: .init(size: 14, weight: .medium), color: .white)
                out.roundedRect(Rect2D(x: x + 16, y: y + 122, width: 162, height: 34),
                                fill: idx == activeIdx ? ColorRGBA(hex: 0x3b82f6) : ColorRGBA(hex: 0x2563eb),
                                cornerRadius: 8)
                out.text("Action", frame: Rect2D(x: x + 16, y: y + 130, width: 162, height: 18),
                         font: .init(size: 13, weight: .semibold), color: .white, alignment: .center)
            }
        }
        return RenderScene(viewport: vp, scale: 2, clearColor: .ground, primitives: out.primitives, textRuns: out.textRuns)
    }

    let dashboard = AnimatedWorkload(
        name: "Dashboard",
        viewport: Size2D(width: 1000, height: 640),
        scale: 2,
        needsGlassTexture: false
    ) { frame in
        let vp = Size2D(width: 1000, height: 640)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        for row in 0..<24 {
            for col in 0..<48 {
                let v = Float((row * 48 + col * 7 + frame * 3) % 100) / 100
                let base: ColorRGBA = v > 0.85 ? .danger : (v > 0.55 ? .amber : .cyan)
                let rect = Rect2D(x: Float(20 + col * 20), y: Float(64 + row * 23), width: 16, height: 18)
                out.roundedRect(rect, fill: base.opacity(0.35 + 0.65 * v), cornerRadius: 3)
            }
        }
        for i in 0..<8 {
            let pct = 50 + (frame * 3 + i * 7) % 45
            out.text("CH-\(i + 1)  \(pct).4%  14.2 ms", frame: Rect2D(x: Float(20 + i * 120), y: 20, width: 116, height: 22),
                     font: .init(size: 11, weight: .medium, monospaced: true), color: .white.opacity(0.9))
        }
        return RenderScene(viewport: vp, scale: 2, clearColor: .ground, primitives: out.primitives, textRuns: out.textRuns)
    }

    let glass = AnimatedWorkload(
        name: "Liquid Glass",
        viewport: Size2D(width: 1000, height: 640),
        scale: 2,
        needsGlassTexture: true
    ) { frame in
        let vp = Size2D(width: 1000, height: 640)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        out.image(rect: out.bounds, textureKey: "preview.video.glass")
        let t = Double(frame) * 0.11
        for (idx, cx) in [Float(200), 400, 600, 800].enumerated() {
            let dx = Float(sin(t + Double(idx) * 0.9) * 32)
            let dy = Float(cos(t * 0.8 + Double(idx) * 1.1) * 26)
            let rect = Rect2D(x: cx - 82 + dx, y: 210 + Float(idx % 2) * 32 + dy, width: 164, height: 164)
            var panel = RenderPrimitive(frame: rect, kind: .glassPanel, fill: ColorRGBA(hex: 0x162058),
                                        borderColor: .white.opacity(0.66), borderWidth: 1.4, cornerRadius: 44,
                                        opacity: 1, param0: 1, param1: 0.23, param2: 10, param3: 18)
            panel.glassGroup = 1
            out.emit(panel)
        }
        out.text("SWIFTAL LIQUID GLASS · F\(frame)", frame: Rect2D(x: 0, y: 42, width: 1000, height: 24),
                 font: .init(size: 14, weight: .semibold, monospaced: true, tracking: 2),
                 color: .white.opacity(0.85), alignment: .center)
        out.text("High-Entropy Refraction Surface", frame: Rect2D(x: 0, y: 78, width: 1000, height: 60),
                 font: .init(size: 44, weight: .semibold, tracking: -1), color: .white, alignment: .center)
        return RenderScene(viewport: vp, scale: 2, clearColor: .clear, primitives: out.primitives, textRuns: out.textRuns)
    }

    let retinaLarge = AnimatedWorkload(
        name: "Retina Large (Glass)",
        viewport: Size2D(width: 1440, height: 900),
        scale: 2,
        needsGlassTexture: true
    ) { frame in
        let vp = Size2D(width: 1440, height: 900)
        var out = PrimitiveEmitter(bounds: Rect2D(origin: .zero, size: vp))
        out.image(rect: out.bounds, textureKey: "preview.video.glass")
        let t = Double(frame) * 0.09
        for row in 0..<3 {
            for col in 0..<4 {
                let idx = row * 4 + col
                let ox = Float(sin(t + Double(idx) * 0.6) * 20)
                let oy = Float(cos(t * 0.7 + Double(idx) * 0.5) * 14)
                let x = Float(64 + col * 336) + ox, y = Float(110 + row * 250) + oy
                var panel = RenderPrimitive(frame: Rect2D(x: x, y: y, width: 304, height: 214),
                                            kind: .glassPanel, fill: ColorRGBA(hex: 0x162058),
                                            borderColor: .white.opacity(0.55), borderWidth: 1.2, cornerRadius: 28,
                                            opacity: 1, param0: 1, param1: 0.22, param2: 10, param3: 16)
                panel.glassGroup = 1
                out.emit(panel)
                out.text("Module \(idx + 1) · \(frame)", frame: Rect2D(x: x + 20, y: y + 20, width: 240, height: 24),
                         font: .init(size: 16, weight: .semibold), color: .white)
            }
        }
        return RenderScene(viewport: vp, scale: 2, clearColor: .clear, primitives: out.primitives, textRuns: out.textRuns)
    }

    return [flat, dashboard, glass, retinaLarge]
}

@MainActor
private func makeVideoMetalLayer(device: MTLDevice, viewport: Size2D, scale: Float) -> CAMetalLayer {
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

private struct StandaloneResult {
    let name: String
    let width: Int
    let height: Int
    let tapMS: VideoStats
    let frameTapMS: VideoStats
    let lzfseBytes: Int?
    let lzfseEncMS: Double?
    let lzfseDecMS: Double?
    let idrBytes: Int
    let idrEncMS: Double
    let pBytesMedian: Double
    let pEncMS: VideoStats
    let decPresentMS: VideoStats
    let avgBitrateMbps60: Double
}

@MainActor
func runVideoStandaloneBench() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("# SwiftalPreview Part A — Standalone Zero-Copy `IOSurface` + VideoToolbox HEVC vs LZFSE")
    print("Host: \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Animated workloads (30 measured frames after 5 warmup frames, IDR at frame 0, P-frames at 1..29). All times in ms.\n")

    let workloads = makeAnimatedWorkloads()
    var results: [StandaloneResult] = []

    for wl in workloads {
        let r = try MetalBackgroundRenderer()
        let pw = Int(wl.viewport.width * wl.scale)
        let ph = Int(wl.viewport.height * wl.scale)
        if wl.needsGlassTexture {
            try r.textures.register(makeVideoGlassBackdrop(width: pw, height: ph), for: "preview.video.glass")
        }
        let layer = makeVideoMetalLayer(device: r.device, viewport: wl.viewport, scale: wl.scale)

        // 1. Measure baseline PreviewFrameTap + LZFSE on frame 10 (single representative sample to avoid 10s wait)
        r.submit(scene: wl.buildScene(10))
        let (cgStream, cgWriter) = AsyncStream<(CGImage, Double)>.makeStream()
        r.setPreviewFrameHandler { img in cgWriter.yield((img, CACurrentMediaTime())) }
        var cgIter = cgStream.makeAsyncIterator()
        var frameTapSamples: [Double] = []
        var sampleCGImage: CGImage?
        for i in 0..<6 {
            try await Task.sleep(for: .milliseconds(72))
            let t0 = CACurrentMediaTime()
            _ = await r.render(to: layer)
            if let (img, delivered) = await cgIter.next() {
                sampleCGImage = img
                if i >= 2 { frameTapSamples.append((delivered - t0) * 1000) }
            }
        }
        r.setPreviewFrameHandler(nil)
        cgWriter.finish()

        var lzfseBytes: Int?
        var lzfseEncMS: Double?
        var lzfseDecMS: Double?
        if let sampleCGImage {
            let t0 = CACurrentMediaTime()
            let packed = LiveFrame.encode(sampleCGImage)
            let t1 = CACurrentMediaTime()
            if let packed {
                lzfseBytes = packed.count
                lzfseEncMS = (t1 - t0) * 1000
                let d0 = CACurrentMediaTime()
                _ = LiveFrame.decode(packed)
                lzfseDecMS = (CACurrentMediaTime() - d0) * 1000
            }
        }

        // 2. Measure PreviewSurfaceTap + VideoToolbox HEVC HW encode + decode + IOSurface CALayer commit
        let encoder = LiveVideoEncoder(codec: .hevc, maxFPS: 60, keyFrameInterval: 120)
        let decoder = LiveVideoDecoder()
        let presentLayer = CALayer()
        presentLayer.contentsGravity = .resizeAspect
        defer { encoder.invalidate(); decoder.invalidate() }

        let (pbStream, pbWriter) = AsyncStream<SendablePixelBuffer>.makeStream()
        r.setPreviewPixelBufferHandler(maxFPS: 0) { pb in
            pbWriter.yield(pb)
        }
        var pbIter = pbStream.makeAsyncIterator()

        // Warmup 5 frames
        for i in 0..<5 {
            r.submit(scene: wl.buildScene(i))
            _ = await r.render(to: layer)
            guard let pb = await pbIter.next() else { break }
            _ = try await encoder.encodeAsync(pb.buffer, timestamp: Double(i) / 60.0, forceKeyframe: i == 0)
        }

        var tapSamples: [Double] = []
        var idrBytes = 0
        var idrEncMS = 0.0
        var pSizes: [Double] = []
        var pEncSamples: [Double] = []
        var decPresentSamples: [Double] = []
        var totalEncodedBytes = 0

        for i in 0..<30 {
            let scene = wl.buildScene(100 + i)
            r.submit(scene: scene)
            let tRender = CACurrentMediaTime()
            _ = await r.render(to: layer)
            guard let wrapped = await pbIter.next() else {
                throw NSError(domain: "VideoBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "Surface tap timeout"])
            }
            let tTap = CACurrentMediaTime()
            tapSamples.append((tTap - tRender) * 1000)

            let tEnc0 = CACurrentMediaTime()
            let encoded = try await encoder.encodeAsync(
                wrapped.buffer,
                timestamp: Double(i) / 60.0,
                forceKeyframe: i == 0
            )
            let tEnc1 = CACurrentMediaTime()
            totalEncodedBytes += encoded.data.count

            if i == 0 {
                idrBytes = encoded.data.count
                idrEncMS = (tEnc1 - tEnc0) * 1000
            } else {
                pSizes.append(Double(encoded.data.count))
                pEncSamples.append((tEnc1 - tEnc0) * 1000)
            }

            let tDec0 = CACurrentMediaTime()
            let decoded = try decoder.decode(encoded.data)
            if let surface = CVPixelBufferGetIOSurface(decoded.pixelBuffer)?.takeUnretainedValue() {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                presentLayer.contents = surface
                CATransaction.commit()
            }
            let tDec1 = CACurrentMediaTime()
            decPresentSamples.append((tDec1 - tDec0) * 1000)
        }

        r.setPreviewPixelBufferHandler(nil)
        pbWriter.finish()

        let avgBytes = Double(totalEncodedBytes) / 30.0
        let avgMbps = avgBytes * 60.0 * 8.0 / 1_000_000.0
        results.append(StandaloneResult(
            name: wl.name,
            width: pw,
            height: ph,
            tapMS: VideoStats(tapSamples),
            frameTapMS: VideoStats(frameTapSamples),
            lzfseBytes: lzfseBytes,
            lzfseEncMS: lzfseEncMS,
            lzfseDecMS: lzfseDecMS,
            idrBytes: idrBytes,
            idrEncMS: idrEncMS,
            pBytesMedian: VideoStats(pSizes).median,
            pEncMS: VideoStats(pEncSamples),
            decPresentMS: VideoStats(decPresentSamples),
            avgBitrateMbps60: avgMbps
        ))
    }

    print("## A1. Capture & Payload Size Comparison (LZFSE vs HEVC @ 60 fps)\n")
    print("| Workload | Res | FrameTap CPU (ms) | **SurfaceTap IOSurf (ms)** | LZFSE Size | HEVC IDR | HEVC P-frame (med) | 60fps LZFSE (Mbps) | **60fps HEVC (Mbps)** | BW Reduction |")
    print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for m in results {
        let lzSize = m.lzfseBytes.map(vkb) ?? ">4 MiB"
        let lzMbps = m.lzfseBytes.map { vmbps(bytes: Double($0), fps: 60) } ?? "—"
        let bwRatio = m.lzfseBytes.map { String(format: "%.1f×", (Double($0) * 60.0 * 8.0 / 1_000_000.0) / max(m.avgBitrateMbps60, 0.01)) } ?? "—"
        print("| \(m.name) | \(m.width)×\(m.height) | \(vfmt(m.frameTapMS.median)) / \(vfmt(m.frameTapMS.p95)) | **\(vfmt(m.tapMS.median)) / \(vfmt(m.tapMS.p95))** | \(lzSize) | \(vkb(m.idrBytes)) | \(vkb(Int(m.pBytesMedian))) | \(lzMbps) | **\(vfmt(m.avgBitrateMbps60, digits: 1))** | **\(bwRatio)** |")
    }

    print("\n## A2. Codec & Present Latency Comparison (ms, Median / P95)\n")
    print("| Workload | LZFSE Enc | HEVC IDR Enc | **HEVC P Enc** | Enc Speedup | LZFSE Dec | **HEVC Dec+IOSurf** | Total Codec+Tap (LZFSE → HEVC) |")
    print("|---|---:|---:|---:|---:|---:|---:|---|")
    for m in results {
        let lzEnc = m.lzfseEncMS.map { vfmt($0) } ?? "—"
        let lzDec = m.lzfseDecMS.map { vfmt($0) } ?? "—"
        let speedup = m.lzfseEncMS.map { String(format: "%.1f×", $0 / max(m.pEncMS.median, 0.01)) } ?? "—"
        let hevcTotal = m.tapMS.median + m.pEncMS.median + m.decPresentMS.median
        let lzTotal = (m.frameTapMS.median) + (m.lzfseEncMS ?? 0) + (m.lzfseDecMS ?? 0)
        print("| \(m.name) | \(lzEnc) | \(vfmt(m.idrEncMS)) | **\(vfmt(m.pEncMS.median)) / \(vfmt(m.pEncMS.p95))** | **\(speedup)** | \(lzDec) | **\(vfmt(m.decPresentMS.median)) / \(vfmt(m.decPresentMS.p95))** | \(vfmt(lzTotal)) ms → **\(vfmt(hevcTotal)) ms** |")
    }
}

@MainActor
private func measureQUICWireForPackets(packets: [(data: Data, isKeyframe: Bool)], mode: PreviewQUICLink.FrameStreamMode) async throws -> VideoStats {
    let server = PreviewQUICLink(loopbackOnly: true, mode: mode)
    let client = PreviewQUICLink(loopbackOnly: true, mode: mode)
    let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
    let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
    let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
    let (recvStream, recvWriter) = AsyncStream<(Int, Double)>.makeStream()

    let serverTask = Task {
        defer { inviteWriter.finish(); hostReadyWriter.finish() }
        try await server.listen(
            waiting: .seconds(10), lifetime: .seconds(60),
            onReady: { inviteWriter.yield(($0, $1)) },
            onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
            onEvent: { _ in }
        )
    }
    defer { serverTask.cancel(); server.stop(); client.stop() }

    var inviteIter = inviteStream.makeAsyncIterator()
    let (port, key) = await inviteIter.next()!
    let clientTask = Task {
        defer { clientReadyWriter.finish(); recvWriter.finish() }
        try await client.connect(
            host: "127.0.0.1", port: port, key: key,
            onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
            onFrame: { data in recvWriter.yield((data.count, CACurrentMediaTime())) }
        )
    }
    defer { clientTask.cancel() }

    var hostReadyIter = hostReadyStream.makeAsyncIterator()
    _ = await hostReadyIter.next()
    var clientReadyIter = clientReadyStream.makeAsyncIterator()
    _ = await clientReadyIter.next()
    var recvIter = recvStream.makeAsyncIterator()

    var samples: [Double] = []
    for (idx, pkt) in packets.enumerated() {
        let t0 = CACurrentMediaTime()
        server.sendFrame(pkt.data, isKeyframe: pkt.isKeyframe)
        guard let (bytes, t1) = await recvIter.next(), bytes == pkt.data.count else {
            throw NSError(domain: "VideoBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "Wire mismatch"])
        }
        if idx >= 1 {
            samples.append((t1 - t0) * 1000)
        }
    }
    server.stop()
    try? await serverTask.value
    try? await clientTask.value
    return VideoStats(samples)
}

@MainActor
private func measureQUICVideoReverseEvents(
    workload: AnimatedWorkload,
    eventCount: Int
) async throws -> (idle: VideoStats, streaming60fps: VideoStats) {
    func run(streaming: Bool) async throws -> VideoStats {
        let server = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
        let client = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
        let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
        let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let (eventStream, eventWriter) = AsyncStream<Double>.makeStream()

        let serverTask = Task {
            defer { inviteWriter.finish(); hostReadyWriter.finish(); eventWriter.finish() }
            try await server.listen(
                waiting: .seconds(10), lifetime: .seconds(60),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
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

        var hostReadyIter = hostReadyStream.makeAsyncIterator()
        _ = await hostReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()
        var eventIter = eventStream.makeAsyncIterator()

        // Pre-encode a 30-frame HEVC GOP loop for clean 60 fps streaming load
        var preencoded: [(data: Data, isKeyframe: Bool)] = []
        if streaming {
            let r = try MetalBackgroundRenderer()
            let pw = Int(workload.viewport.width * workload.scale)
            let ph = Int(workload.viewport.height * workload.scale)
            if workload.needsGlassTexture {
                try r.textures.register(makeVideoGlassBackdrop(width: pw, height: ph), for: "preview.video.glass")
            }
            let layer = makeVideoMetalLayer(device: r.device, viewport: workload.viewport, scale: workload.scale)
            let encoder = LiveVideoEncoder(codec: .hevc, maxFPS: 60, keyFrameInterval: 30)
            defer { encoder.invalidate() }
            let (pbStream, pbWriter) = AsyncStream<SendablePixelBuffer>.makeStream()
            r.setPreviewPixelBufferHandler(maxFPS: 0) { pbWriter.yield($0) }
            var pbIter = pbStream.makeAsyncIterator()
            for i in 0..<30 {
                r.submit(scene: workload.buildScene(i))
                _ = await r.render(to: layer)
                if let pb = await pbIter.next() {
                    preencoded.append(try await encoder.encodeAsync(pb.buffer, timestamp: Double(i) / 60.0, forceKeyframe: i == 0))
                }
            }
            r.setPreviewPixelBufferHandler(nil)
            pbWriter.finish()
        }

        let streamTask: Task<Void, Never>? = streaming ? Task {
            var idx = 0
            while !Task.isCancelled {
                let pkt = preencoded[idx % preencoded.count]
                server.sendFrame(pkt.data, isKeyframe: pkt.isKeyframe)
                idx += 1
                try? await Task.sleep(for: .microseconds(16_666))
            }
        } : nil
        defer { streamTask?.cancel() }

        let eventBytes = try JSONEncoder().encode(LiveEvent(kind: .drag, x: 0.42, y: 0.63))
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
        streamTask?.cancel()
        server.stop()
        try? await serverTask.value
        try? await clientTask.value
        return VideoStats(samples)
    }

    let idle = try await run(streaming: false)
    let streaming = try await run(streaming: true)
    return (idle, streaming)
}

@MainActor
func runVideoOverQUICBench() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("\n# SwiftalPreview Part B — End-to-End `IOSurface` + VideoToolbox HEVC over QUIC (`.perGOP` vs `.perFrame`)")
    print("Host: \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · Loopback (`127.0.0.1`)")
    print("Full live path: Metal render → PreviewSurfaceTap (IOSurface) → VT HEVC HW Encode → PreviewQUICLink (.perGOP) → VT HEVC HW Decode → CALayer.contents (45 measured animated frames after 5 warmup).\n")

    let workloads = makeAnimatedWorkloads()

    print("## B1. Full Live E2E Latency, Wire Mode Comparison & Sustained FPS\n")
    print("| Workload | Res | QUIC `.perFrame` Wire (ms) | **QUIC `.perGOP` Wire (ms)** | **Full E2E med / P95 / P99 (ms)** | Sustained FPS | Wire Bitrate (Mbps) |")
    print("|---|---|---:|---:|---:|---:|---:|")

    for wl in workloads {
        let r = try MetalBackgroundRenderer()
        let pw = Int(wl.viewport.width * wl.scale)
        let ph = Int(wl.viewport.height * wl.scale)
        if wl.needsGlassTexture {
            try r.textures.register(makeVideoGlassBackdrop(width: pw, height: ph), for: "preview.video.glass")
        }
        let layer = makeVideoMetalLayer(device: r.device, viewport: wl.viewport, scale: wl.scale)

        // Pre-encode a 30-frame GOP sequence for fair wire-only .perFrame vs .perGOP comparison on real HEVC packet sizes
        let probeEncoder = LiveVideoEncoder(codec: .hevc, maxFPS: 60, keyFrameInterval: 120)
        let (probeStream, probeWriter) = AsyncStream<SendablePixelBuffer>.makeStream()
        r.setPreviewPixelBufferHandler(maxFPS: 0) { probeWriter.yield($0) }
        var probeIter = probeStream.makeAsyncIterator()
        var wirePackets: [(data: Data, isKeyframe: Bool)] = []
        for i in 0..<30 {
            r.submit(scene: wl.buildScene(i))
            _ = await r.render(to: layer)
            if let pb = await probeIter.next() {
                wirePackets.append(try await probeEncoder.encodeAsync(pb.buffer, timestamp: Double(i) / 60.0, forceKeyframe: i == 0))
            }
        }
        r.setPreviewPixelBufferHandler(nil)
        probeWriter.finish()
        probeEncoder.invalidate()

        let perFrameWire = try await measureQUICWireForPackets(packets: wirePackets, mode: .perFrame)
        let perGOPWire = try await measureQUICWireForPackets(packets: wirePackets, mode: .perGOP)

        // Full E2E pipeline over QUIC .perGOP
        let server = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
        let client = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
        let encoder = LiveVideoEncoder(codec: .hevc, maxFPS: 60, keyFrameInterval: 120)
        let decoder = LiveVideoDecoder()
        let presentLayer = CALayer()
        presentLayer.contentsGravity = .resizeAspect
        defer { encoder.invalidate(); decoder.invalidate() }

        let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
        let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let (doneStream, doneWriter) = AsyncStream<(LiveVideoDecoder.DecodedFrame, Int)>.makeStream()
        let renderStartLock = OSAllocatedUnfairLock(initialState: 0.0)

        let serverTask = Task {
            defer { inviteWriter.finish(); hostReadyWriter.finish() }
            try await server.listen(
                waiting: .seconds(10), lifetime: .seconds(60),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
                onEvent: { _ in }
            )
        }
        defer { serverTask.cancel(); server.stop(); client.stop() }

        var inviteIter = inviteStream.makeAsyncIterator()
        let (port, key) = await inviteIter.next()!

        let clientTask = Task {
            defer { clientReadyWriter.finish(); doneWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: port, key: key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onFrame: { data in
                    guard let decoded = try? decoder.decode(data) else { return }
                    doneWriter.yield((decoded, data.count))
                }
            )
        }
        defer { clientTask.cancel() }

        var hostReadyIter = hostReadyStream.makeAsyncIterator()
        _ = await hostReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()

        let (pbStream, pbWriter) = AsyncStream<SendablePixelBuffer>.makeStream()
        r.setPreviewPixelBufferHandler(maxFPS: 0) { pb in
            pbWriter.yield(pb)
        }
        var pbIter = pbStream.makeAsyncIterator()
        var doneIter = doneStream.makeAsyncIterator()

        // Warmup 5 frames
        for i in 0..<5 {
            r.submit(scene: wl.buildScene(i))
            let t0 = CACurrentMediaTime()
            renderStartLock.withLock { $0 = t0 }
            _ = await r.render(to: layer)
            if let pb = await pbIter.next() {
                let enc = try await encoder.encodeAsync(pb.buffer, timestamp: t0, forceKeyframe: i == 0)
                server.sendFrame(enc.data, isKeyframe: enc.isKeyframe)
                if let (decoded, _) = await doneIter.next(),
                   let surface = CVPixelBufferGetIOSurface(decoded.pixelBuffer)?.takeUnretainedValue() {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    presentLayer.contents = surface
                    CATransaction.commit()
                }
            }
        }

        // Measure 45 animated frames end-to-end
        var e2eSamples: [Double] = []
        var totalBytes = 0
        let wallStart = CACurrentMediaTime()
        for i in 0..<45 {
            r.submit(scene: wl.buildScene(50 + i))
            let t0 = CACurrentMediaTime()
            _ = await r.render(to: layer)
            guard let pb = await pbIter.next() else { break }
            let enc = try await encoder.encodeAsync(pb.buffer, timestamp: t0, forceKeyframe: false)
            server.sendFrame(enc.data, isKeyframe: enc.isKeyframe)
            guard let (decoded, bytes) = await doneIter.next() else { break }
            if let surface = CVPixelBufferGetIOSurface(decoded.pixelBuffer)?.takeUnretainedValue() {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                presentLayer.contents = surface
                CATransaction.commit()
            }
            let presentedAt = CACurrentMediaTime()
            e2eSamples.append((presentedAt - decoded.timestamp) * 1000)
            totalBytes += bytes
        }
        let wallElapsed = CACurrentMediaTime() - wallStart
        let fps = 45.0 / max(wallElapsed, 1e-6)
        let mbps = (Double(totalBytes) * 8.0 / 1_000_000.0) / max(wallElapsed, 1e-6)

        r.setPreviewPixelBufferHandler(nil)
        pbWriter.finish()
        server.stop()
        try? await serverTask.value
        try? await clientTask.value

        let e2e = VideoStats(e2eSamples)
        print("| \(wl.name) | \(pw)×\(ph) | \(vfmt(perFrameWire.median)) / \(vfmt(perFrameWire.p95)) | **\(vfmt(perGOPWire.median)) / \(vfmt(perGOPWire.p95))** | **\(vfmt(e2e.median)) / \(vfmt(e2e.p95)) / \(vfmt(e2e.p99))** | **\(vfmt(fps, digits: 1)) fps** | \(vfmt(mbps, digits: 1)) Mbps |")
    }

    // Reverse LiveEvent contention under 60 fps Retina Large HEVC over QUIC .perGOP
    if let retina = workloads.last {
        let rev = try await measureQUICVideoReverseEvents(workload: retina, eventCount: 30)
        print("\n## B2. Reverse Input (`LiveEvent`) Latency During 60 fps Retina Large HEVC over QUIC `.perGOP` (ms)\n")
        print("| Condition | Median | P95 | P99 | Max |")
        print("|---|---:|---:|---:|---:|")
        print("| Idle (no video) | \(vfmt(rev.idle.median)) | \(vfmt(rev.idle.p95)) | \(vfmt(rev.idle.p99)) | \(vfmt(rev.idle.max)) |")
        print("| **60 fps HEVC (`2880×1800`)** | **\(vfmt(rev.streaming60fps.median))** | **\(vfmt(rev.streaming60fps.p95))** | **\(vfmt(rev.streaming60fps.p99))** | **\(vfmt(rev.streaming60fps.max))** |")
    }
}

@MainActor
func runVideoPipelinedQUICBench() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("\n# SwiftalPreview Part C — 3-Stage Overlapped Pipeline (`IOSurface` × 2 → VT HEVC → QUIC `.perGOP` → Decode → `IOSurface`) + Lossless Settle")
    print("Host: \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · Loopback (`127.0.0.1`)")
    print("90 animated frames after 10 warmup frames; overlapped GPU/encode/network/decode stages + 150 ms debounced lossless LZFSE settle.\n")

    print("| Workload | Res | Uncapped Pipelined FPS | 60 Hz Paced FPS | Accepted / 90 | **E2E med / P95 / P99 (ms)** | Wire Bitrate | Lossless Settle (ms) |")
    print("|---|---|---:|---:|---:|---:|---:|---:|")

    let workloads = makeAnimatedWorkloads()
    for wl in workloads {
        let pw = Int(wl.viewport.width * wl.scale)
        let ph = Int(wl.viewport.height * wl.scale)
        func runPass(pacedMaxFPS: Double, frames: Int, measureSettle: Bool) async throws -> (fps: Double, accepted: Int, e2e: VideoStats, mbps: Double, settleMS: Double?) {
            let r = try MetalBackgroundRenderer()
            if wl.needsGlassTexture {
                try r.textures.register(makeVideoGlassBackdrop(width: pw, height: ph), for: "preview.video.glass")
            }
            let layer = makeVideoMetalLayer(device: r.device, viewport: wl.viewport, scale: wl.scale)
            let presentLayer = CALayer()
            presentLayer.contentsGravity = .resizeAspect
            struct LayerBox: @unchecked Sendable { let layer: CALayer }
            let layerBox = LayerBox(layer: presentLayer)
            struct SurfaceBox: @unchecked Sendable { let value: Any }

            let server = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
            let client = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
            let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
            let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
            let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
            let (videoDoneStream, videoDoneWriter) = AsyncStream<(Double, Double)>.makeStream()
            let (settleDoneStream, settleDoneWriter) = AsyncStream<Double>.makeStream()
            let totalBytesBox = OSAllocatedUnfairLock(initialState: 0)
            let receivedCountBox = OSAllocatedUnfairLock(initialState: 0)
            let acceptedCountBox = OSAllocatedUnfairLock(initialState: 0)
            let measuringBox = OSAllocatedUnfairLock(initialState: false)

            let receiver = LiveMediaReceiver(
                onPixelBuffer: { frame, _ in
                    let presented = CACurrentMediaTime()
                    let ts = frame.timestamp
                    if let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() {
                        let content = SurfaceBox(value: surface)
                        DispatchQueue.main.async {
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            layerBox.layer.contents = content.value
                            CATransaction.commit()
                        }
                    }
                    if measuringBox.withLock({ $0 }) {
                        receivedCountBox.withLock { $0 += 1 }
                        videoDoneWriter.yield((ts, presented))
                    }
                },
                onImage: { image, isSettle in
                    let done = CACurrentMediaTime()
                    let content = SurfaceBox(value: image)
                    DispatchQueue.main.async {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        layerBox.layer.contents = content.value
                        CATransaction.commit()
                    }
                    if isSettle {
                        settleDoneWriter.yield(done)
                    }
                },
                onInvalidFrame: {}
            )

            let serverTask = Task {
                defer { inviteWriter.finish(); hostReadyWriter.finish() }
                try await server.listen(
                    waiting: .seconds(10), lifetime: .seconds(60),
                    onReady: { inviteWriter.yield(($0, $1)) },
                    onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
                    onEvent: { _ in }
                )
            }
            defer { serverTask.cancel(); server.stop(); client.stop(); receiver.clear() }

            var inviteIter = inviteStream.makeAsyncIterator()
            let (port, key) = await inviteIter.next()!
            let clientTask = Task {
                defer { clientReadyWriter.finish(); videoDoneWriter.finish(); settleDoneWriter.finish() }
                try await client.connect(
                    host: "127.0.0.1", port: port, key: key,
                    onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                    onFrame: { data in
                        if measuringBox.withLock({ $0 }) {
                            totalBytesBox.withLock { $0 += data.count }
                        }
                        receiver.accept(data)
                    }
                )
            }
            defer { clientTask.cancel() }

            var hostReadyIter = hostReadyStream.makeAsyncIterator()
            _ = await hostReadyIter.next()
            var clientReadyIter = clientReadyStream.makeAsyncIterator()
            _ = await clientReadyIter.next()

            let pipeline = LiveVideoSenderPipeline(
                codec: .hevc,
                maxFPS: 60,
                keyFrameInterval: 120,
                maxInFlight: 2,
                settleDelay: 0.150,
                enableLosslessSettle: measureSettle,
                onVideoFrame: { [weak server] packet, isKey in
                    server?.sendFrame(packet, isKeyframe: isKey)
                },
                onSettleFrame: { [weak server] packet in
                    server?.sendAuxiliaryFrame(packet)
                }
            )
            defer { pipeline.cancel() }

            r.setPreviewPixelBufferHandler(maxFPS: pacedMaxFPS, inFlightLimit: 2) { surface in
                if pipeline.submit(surface) {
                    if measuringBox.withLock({ $0 }) {
                        acceptedCountBox.withLock { $0 += 1 }
                    }
                }
            }

            // Warmup 10 frames (force pipeline prime)
            for i in 0..<10 {
                r.submit(scene: wl.buildScene(i))
                _ = await r.render(to: layer)
                try await Task.sleep(for: .milliseconds(16))
            }
            try await Task.sleep(for: .milliseconds(50))

            // Start measured window
            totalBytesBox.withLock { $0 = 0 }
            receivedCountBox.withLock { $0 = 0 }
            acceptedCountBox.withLock { $0 = 0 }
            measuringBox.withLock { $0 = true }

            let wallStart = CACurrentMediaTime()
            var nextDeadline = wallStart
            let framePeriod = pacedMaxFPS > 0 ? (1.0 / pacedMaxFPS) : 0.0
            var lastRenderAt = wallStart
            for i in 0..<frames {
                r.submit(scene: wl.buildScene(100 + i))
                lastRenderAt = CACurrentMediaTime()
                _ = await r.render(to: layer)
                if pacedMaxFPS > 0 {
                    nextDeadline += framePeriod
                    let remain = nextDeadline - CACurrentMediaTime()
                    if remain > 0.0005 {
                        try await Task.sleep(for: .microseconds(Int(remain * 1_000_000)))
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(4))
                }
            }
            let accepted = acceptedCountBox.withLock { $0 }
            // Drain up to accepted frames (bounded timeout)
            var e2eSamples: [Double] = []
            var vIter = videoDoneStream.makeAsyncIterator()
            let drainTask = Task {
                try? await Task.sleep(for: .seconds(3))
                videoDoneWriter.finish()
            }
            while e2eSamples.count < max(1, accepted) {
                guard let (sentTS, presented) = await vIter.next() else { break }
                e2eSamples.append((presented - sentTS) * 1000)
            }
            drainTask.cancel()
            let wallElapsed = CACurrentMediaTime() - wallStart
            let totalBytes = totalBytesBox.withLock { $0 }
            let fps = Double(e2eSamples.count) / max(wallElapsed, 1e-6)
            let mbps = (Double(totalBytes) * 8.0 / 1_000_000.0) / max(wallElapsed, 1e-6)

            var settleMS: Double?
            if measureSettle {
                let sTimeout = Task {
                    try? await Task.sleep(for: .seconds(3))
                    settleDoneWriter.finish()
                }
                var sIter = settleDoneStream.makeAsyncIterator()
                if let settledAt = await sIter.next() {
                    settleMS = (settledAt - lastRenderAt) * 1000
                }
                sTimeout.cancel()
            }

            r.setPreviewPixelBufferHandler(nil)
            server.stop()
            try? await serverTask.value
            try? await clientTask.value
            return (fps, accepted, VideoStats(e2eSamples), mbps, settleMS)
        }

        let uncapped = try await runPass(pacedMaxFPS: 0, frames: 90, measureSettle: false)
        let paced = try await runPass(pacedMaxFPS: 60, frames: 90, measureSettle: true)
        let settleStr = paced.settleMS.map { "\(vfmt($0, digits: 0)) ms" } ?? ">4 MiB / skip"
        print("| \(wl.name) | \(pw)×\(ph) | **\(vfmt(uncapped.fps, digits: 1)) fps** | **\(vfmt(paced.fps, digits: 1)) fps** | \(paced.accepted) / 90 | **\(vfmt(paced.e2e.median)) / \(vfmt(paced.e2e.p95)) / \(vfmt(paced.e2e.p99))** | \(vfmt(paced.mbps, digits: 1)) Mbps | \(settleStr) |")
    }
}

// MARK: - Part D: TCP Relay Path (`.tcpVideo` HW HEVC + Lossless Settle over `PreviewLiveLink`)

@MainActor
func runVideoTCPRelayBench() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("\n# SwiftalPreview Part D — TCP Relay Path (`.tcpVideo`: `IOSurface` → VT HEVC → `PreviewLiveLink` ChaCha20-Poly1305 TCP → Decode → `IOSurface`)")
    print("Host: \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · Loopback (`127.0.0.1`)")
    print("Simulates Cydeck RemoteSudo / Tailscale TCP-only relay: 45 animated frames after 5 warmup frames + 150 ms debounced lossless LZFSE settle.\n")

    print("| Workload | Res | Sustained FPS | Accepted / 45 | **E2E med / P95 / P99 (ms)** | Wire Bitrate | Lossless Settle (ms) |")
    print("|---|---|---:|---:|---:|---:|---:|")

    let workloads = makeAnimatedWorkloads()
    for wl in workloads {
        let pw = Int(wl.viewport.width * wl.scale)
        let ph = Int(wl.viewport.height * wl.scale)
        let r = try MetalBackgroundRenderer()
        if wl.needsGlassTexture {
            try r.textures.register(makeVideoGlassBackdrop(width: pw, height: ph), for: "preview.video.glass")
        }
        let layer = makeVideoMetalLayer(device: r.device, viewport: wl.viewport, scale: wl.scale)
        let presentLayer = CALayer()
        presentLayer.contentsGravity = .resizeAspect
        struct LayerBox: @unchecked Sendable { let layer: CALayer }
        let layerBox = LayerBox(layer: presentLayer)
        struct SurfaceBox: @unchecked Sendable { let value: Any }

        let server = PreviewLiveLink(loopbackOnly: true)
        let client = PreviewLiveLink(loopbackOnly: true)
        let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
        let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let (videoDoneStream, videoDoneWriter) = AsyncStream<(Double, Double)>.makeStream()
        let (settleDoneStream, settleDoneWriter) = AsyncStream<Double>.makeStream()
        let totalBytesBox = OSAllocatedUnfairLock(initialState: 0)
        let acceptedCountBox = OSAllocatedUnfairLock(initialState: 0)
        let measuringBox = OSAllocatedUnfairLock(initialState: false)

        let receiver = LiveMediaReceiver(
            onPixelBuffer: { frame, _ in
                let presented = CACurrentMediaTime()
                let ts = frame.timestamp
                if let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() {
                    let content = SurfaceBox(value: surface)
                    DispatchQueue.main.async {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        layerBox.layer.contents = content.value
                        CATransaction.commit()
                    }
                }
                if measuringBox.withLock({ $0 }) {
                    videoDoneWriter.yield((ts, presented))
                }
            },
            onImage: { image, isSettle in
                let done = CACurrentMediaTime()
                let content = SurfaceBox(value: image)
                DispatchQueue.main.async {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layerBox.layer.contents = content.value
                    CATransaction.commit()
                }
                if isSettle {
                    settleDoneWriter.yield(done)
                }
            },
            onInvalidFrame: {}
        )

        let serverTask = Task { @MainActor in
            defer { inviteWriter.finish(); hostReadyWriter.finish() }
            try await server.listen(
                loopbackOnly: true,
                waiting: .seconds(10), lifetime: .seconds(60),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
                onMessage: { _ in }
            )
        }
        defer { serverTask.cancel(); server.stop(); client.stop(); receiver.clear() }

        var inviteIter = inviteStream.makeAsyncIterator()
        let (port, key) = await inviteIter.next()!
        let clientTask = Task { @MainActor in
            defer { clientReadyWriter.finish(); videoDoneWriter.finish(); settleDoneWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: port, key: key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onMessage: { data in
                    if measuringBox.withLock({ $0 }) {
                        totalBytesBox.withLock { $0 += data.count }
                    }
                    receiver.accept(data)
                }
            )
        }
        defer { clientTask.cancel() }

        var hostReadyIter = hostReadyStream.makeAsyncIterator()
        _ = await hostReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()

        let pipeline = LiveVideoSenderPipeline(
            codec: .hevc,
            maxFPS: 60,
            keyFrameInterval: 120,
            maxInFlight: 2,
            settleDelay: 0.150,
            enableLosslessSettle: true,
            onVideoFrame: { [weak server] packet, isKey in
                DispatchQueue.main.async { [weak server] in
                    MainActor.assumeIsolated {
                        server?.sendVideoFrame(packet, isKeyframe: isKey)
                    }
                }
            },
            onSettleFrame: { [weak server] packet in
                DispatchQueue.main.async { [weak server] in
                    MainActor.assumeIsolated {
                        server?.sendAuxiliaryFrame(packet)
                    }
                }
            }
        )
        defer { pipeline.cancel() }

        r.setPreviewPixelBufferHandler(maxFPS: 60, inFlightLimit: 2) { surface in
            if pipeline.submit(surface) {
                if measuringBox.withLock({ $0 }) {
                    acceptedCountBox.withLock { $0 += 1 }
                }
            }
        }

        // Warmup 5 frames
        for i in 0..<5 {
            r.submit(scene: wl.buildScene(i))
            _ = await r.render(to: layer)
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(50))

        totalBytesBox.withLock { $0 = 0 }
        acceptedCountBox.withLock { $0 = 0 }
        measuringBox.withLock { $0 = true }

        let frames = 45
        let wallStart = CACurrentMediaTime()
        var nextDeadline = wallStart
        let framePeriod = 1.0 / 60.0
        var lastRenderAt = wallStart
        for i in 0..<frames {
            r.submit(scene: wl.buildScene(200 + i))
            lastRenderAt = CACurrentMediaTime()
            _ = await r.render(to: layer)
            nextDeadline += framePeriod
            let remain = nextDeadline - CACurrentMediaTime()
            if remain > 0.0005 {
                try await Task.sleep(for: .microseconds(Int(remain * 1_000_000)))
            }
        }

        let accepted = acceptedCountBox.withLock { $0 }
        var e2eSamples: [Double] = []
        var vIter = videoDoneStream.makeAsyncIterator()
        let drainTask = Task {
            try? await Task.sleep(for: .seconds(3))
            videoDoneWriter.finish()
        }
        while e2eSamples.count < max(1, accepted) {
            guard let (sentTS, presented) = await vIter.next() else { break }
            e2eSamples.append((presented - sentTS) * 1000)
        }
        drainTask.cancel()
        let wallElapsed = CACurrentMediaTime() - wallStart
        let totalBytes = totalBytesBox.withLock { $0 }
        let fps = Double(e2eSamples.count) / max(wallElapsed, 1e-6)
        let mbps = (Double(totalBytes) * 8.0 / 1_000_000.0) / max(wallElapsed, 1e-6)

        var settleMS: Double?
        let sTimeout = Task {
            try? await Task.sleep(for: .seconds(3))
            settleDoneWriter.finish()
        }
        var sIter = settleDoneStream.makeAsyncIterator()
        if let settledAt = await sIter.next() {
            settleMS = (settledAt - lastRenderAt) * 1000
        }
        sTimeout.cancel()

        r.setPreviewPixelBufferHandler(nil)
        server.stop()
        try? await serverTask.value
        try? await clientTask.value

        let e2e = VideoStats(e2eSamples)
        let settleStr = settleMS.map { "\(vfmt($0, digits: 0)) ms" } ?? ">4 MiB / skip"
        print("| \(wl.name) | \(pw)×\(ph) | **\(vfmt(fps, digits: 1)) fps** | \(accepted) / \(frames) | **\(vfmt(e2e.median)) / \(vfmt(e2e.p95)) / \(vfmt(e2e.p99))** | \(vfmt(mbps, digits: 1)) Mbps | \(settleStr) |")
    }
}
