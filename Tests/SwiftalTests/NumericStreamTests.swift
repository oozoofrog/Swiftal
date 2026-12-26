import CoreGraphics
import Foundation
import Metal
import os
import Testing
@testable import Swiftal

private func pixelBytes(of image: CGImage) -> [UInt8] {
    let w = image.width, h = image.height
    var data = [UInt8](repeating: 0, count: w * h * 4)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    data.withUnsafeMutableBytes { ptr in
        if let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: w * 4, space: colorSpace, bitmapInfo: info) {
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }
    return data
}

private func nonBackgroundBounds(in image: CGImage, bg: (UInt8, UInt8, UInt8) = (0, 0, 0)) -> (minX: Int, maxX: Int, count: Int) {
    let bytes = pixelBytes(of: image)
    let w = image.width, h = image.height
    var minX = w, maxX = -1, count = 0
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let b = bytes[idx], g = bytes[idx + 1], r = bytes[idx + 2], a = bytes[idx + 3]
            if a > 16 && (abs(Int(r) - Int(bg.0)) > 16 || abs(Int(g) - Int(bg.1)) > 16 || abs(Int(b) - Int(bg.2)) > 16) {
                minX = min(minX, x)
                maxX = max(maxX, x)
                count += 1
            }
        }
    }
    return (minX, maxX, count)
}

@Test func numericStreamTruncationDeduplicationAndObservers() {
    let stream = GPUNumericStream(initial: "12.3%", maxSlots: 5)
    #expect(stream.currentText == "12.3%")
    #expect(stream.generation == 0)

    let calls = OSAllocatedUnfairLock(initialState: 0)
    let token = stream.addObserver { _, _ in calls.withLock { $0 += 1 } }
    defer { stream.removeObserver(token) }

    // Same text and color should be a no-op (no GPU wake).
    stream.set("12.3%")
    #expect(stream.generation == 0)
    #expect(calls.withLock { $0 } == 0)

    // Overflow truncates safely to maxSlots.
    stream.set("123456789")
    #expect(stream.currentText == "12345")
    #expect(stream.generation == 1)
    #expect(calls.withLock { $0 } == 1)

    // Color-only override wakes once.
    stream.set("12345", color: .danger)
    #expect(stream.colorOverride == .danger)
    #expect(stream.generation == 2)
    #expect(calls.withLock { $0 } == 2)
}

@Test @MainActor func numericTextZeroLayoutZeroShapingZeroRasterSteadyState() async throws {
    guard let device = MTLCreateSystemDefaultDevice() else { return }
    let cpu = GPUNumericStream(initial: "12.4%", maxSlots: 6)
    let mem = GPUNumericStream(initial: "64.0%", maxSlots: 6)
    let temp = GPUNumericStream(initial: "54°C", maxSlots: 5)

    // A new glyph from any renderer on the shared context replaces the glyph page and rebuilds every slot.
    let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
    let viewport = Size2D(width: 320, height: 120)
    let engine = SwiftalEngine(
        consumer: renderer,
        viewport: viewport,
        scale: 2,
        clearColor: .black
    ) {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("CPU").font(.caption).foregroundColor(.muted)
                NumericText(cpu).font(.readout).foregroundColor(.cyan).multilineTextAlignment(.trailing)
            }
            HStack(spacing: 12) {
                Text("MEM").font(.caption).foregroundColor(.muted)
                NumericText(mem).font(.readout).foregroundColor(.green).multilineTextAlignment(.trailing)
            }
            Canvas(size: Size2D(width: 120, height: 24)) { rect, out in
                out.numericText(temp, frame: rect, font: .readout, color: .amber, alignment: .trailing)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    let scene = await engine.buildScene(viewport: viewport, scale: 2, clearColor: .black)
    #expect(scene.numericTextSlots.count == 3)
    let passCountBefore = engine.layoutPassCount

    // Warm up all 3 flight slots once.
    for _ in 0..<3 {
        _ = try await renderer.measureSubmittedFrame()
    }
    let baseline = await renderer.metrics

    // 100 live telemetry mutations must trigger 0 layout passes, 0 CoreText shapes, 0 glyph rasterizations, 0 rebuilds.
    for i in 0..<100 {
        cpu.set(String(format: "%4.1f%%", Double(i % 100) + 0.5))
        mem.set(String(format: "%4.1f%%", Double((i * 7) % 100) + 0.2))
        temp.set("\(45 + (i % 45))°C", color: (i % 45) > 35 ? .danger : nil)
        _ = try await renderer.measureSubmittedFrame()
    }

    let after = await renderer.metrics
    #expect(engine.layoutPassCount == passCountBefore)
    #expect(after.shapedLineMisses == baseline.shapedLineMisses)
    #expect(after.glyphRasterMisses == baseline.glyphRasterMisses)
    #expect(after.slotRebuilds == baseline.slotRebuilds)
    #expect(after.gpuOnlyFrames - baseline.gpuOnlyFrames == 100)
    #expect(after.glyphCount > 0)
}

@Test @MainActor func numericTextPixelsChangeShrinkClearColorOverrideAndAlign() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let stream = GPUNumericStream(initial: "100.0%", maxSlots: 7)

    // Numeric-only scene (no static TextRuns) must still publish a GlyphPage and render.
    let renderer = try MetalBackgroundRenderer()
    let viewport = Size2D(width: 240, height: 48)
    let engine = SwiftalEngine(
        consumer: renderer,
        viewport: viewport,
        scale: 2,
        clearColor: .black
    ) {
        Canvas(size: viewport) { rect, out in
            out.numericText(stream, frame: Rect2D(x: 10, y: 8, width: 220, height: 32),
                            font: .readout, color: .cyan, alignment: .trailing)
        }
    }

    let scene = await engine.buildScene(viewport: viewport, scale: 2, clearColor: .black)
    #expect(scene.textRuns.isEmpty)
    #expect(scene.numericTextSlots.count == 1)

    let imgLong = try await renderer.renderOffscreen(scene: scene, numericStreams: [stream])
    let longBounds = nonBackgroundBounds(in: imgLong)
    #expect(longBounds.count > 40)

    // Shrink to "7%" — stale leading/trailing quads from "100.0%" must clear completely.
    stream.set("7%")
    let imgShortAfterShrink = try await renderer.renderOffscreen(scene: scene, numericStreams: [stream])
    let freshRenderer = try MetalBackgroundRenderer()
    let freshStream = GPUNumericStream(initial: "7%", maxSlots: 7)
    let freshScene = RenderScene(
        viewport: viewport,
        scale: 2,
        clearColor: .black,
        numericTextSlots: [NumericTextSlot(
            streamID: freshStream.id,
            frame: Rect2D(x: 10, y: 8, width: 220, height: 32),
            font: .readout,
            color: .cyan,
            alignment: .trailing,
            maxSlots: 7
        )]
    )
    let imgFreshShort = try await freshRenderer.renderOffscreen(scene: freshScene, numericStreams: [freshStream])
    #expect(pixelBytes(of: imgShortAfterShrink) == pixelBytes(of: imgFreshShort))
    #expect(pixelBytes(of: imgShortAfterShrink) != pixelBytes(of: imgLong))

    // Color override changes pixel colors without scene rebuild.
    stream.set("7%", color: .danger)
    let imgDanger = try await renderer.renderOffscreen(scene: scene, numericStreams: [stream])
    #expect(pixelBytes(of: imgDanger) != pixelBytes(of: imgShortAfterShrink))

    // Alignment test: leading sits on the left half, trailing sits on the right half.
    let alignStream = GPUNumericStream(initial: "42%", maxSlots: 6)
    let leadScene = RenderScene(
        viewport: viewport, scale: 2, clearColor: .black,
        numericTextSlots: [NumericTextSlot(
            streamID: alignStream.id,
            frame: Rect2D(x: 10, y: 8, width: 220, height: 32),
            font: .readout, color: .white, alignment: .leading, maxSlots: 6
        )]
    )
    let trailScene = RenderScene(
        viewport: viewport, scale: 2, clearColor: .black,
        numericTextSlots: [NumericTextSlot(
            streamID: alignStream.id,
            frame: Rect2D(x: 10, y: 8, width: 220, height: 32),
            font: .readout, color: .white, alignment: .trailing, maxSlots: 6
        )]
    )
    let leadImg = try await renderer.renderOffscreen(scene: leadScene, numericStreams: [alignStream])
    let trailImg = try await renderer.renderOffscreen(scene: trailScene, numericStreams: [alignStream])
    let leadBox = nonBackgroundBounds(in: leadImg)
    let trailBox = nonBackgroundBounds(in: trailImg)
    #expect(leadBox.count > 20 && trailBox.count > 20)
    #expect(leadBox.maxX < trailBox.minX)
}

@Test @MainActor func numericTextRespectsZOrderAndReleasesToZeroBytes() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let stream = GPUNumericStream(initial: "88.8%", maxSlots: 6)
    let context = try SwiftalMetalContext(device: MTLCreateSystemDefaultDevice()!)
    let renderer = try MetalBackgroundRenderer(context: context)
    let viewport = Size2D(width: 160, height: 48)
    let slotFrame = Rect2D(x: 10, y: 8, width: 140, height: 32)

    // Higher-z opaque black cover over the numeric slot must occlude it completely.
    let occludedScene = RenderScene(
        viewport: viewport,
        scale: 2,
        clearColor: .black,
        primitives: [
            RenderPrimitive(frame: slotFrame, kind: .roundedRect, fill: .black, zIndex: 10)
        ],
        numericTextSlots: [
            NumericTextSlot(streamID: stream.id, frame: slotFrame, font: .readout, color: .white,
                            alignment: .center, zIndex: 0, maxSlots: 6)
        ]
    )
    renderer.registerNumericStream(stream)
    renderer.submit(scene: occludedScene)
    _ = try await renderer.measureSubmittedFrame()
    let occludedImg = try await renderer.renderOffscreen(scene: occludedScene, numericStreams: [stream])
    #expect(nonBackgroundBounds(in: occludedImg).count == 0)

    // Resources allocated while active, then drop to 0 bytes after releaseResources(.allRecreatable).
    #expect(renderer.resourceSnapshot().glyphBufferBytes > 0)
    await renderer.releaseResources(.allRecreatable)
    let released = renderer.resourceSnapshot()
    #expect(released.glyphBufferBytes == 0)
    #expect(released.atlasBytes == 0)
    #expect(released.geometryBufferBytes == 0)
    #expect(released.streamBufferBytes == 0)
    #expect(released.intermediateTextureBytes == 0)
}

@Test @MainActor func numericStreamVsTextLayoutBenchmark() async throws {
    guard let device = MTLCreateSystemDefaultDevice() else { return }
    let fieldCount = 12
    let iterations = 120
    let viewport = Size2D(width: 360, height: 280)

    // Path A: Signal + Text (one background layout + CoreText shaping + buffer upload per tick).
    let textValues = Signal<[String]>((0..<fieldCount).map { String(format: "%4.1f%%", Double($0)) })
    let textRenderer = try MetalBackgroundRenderer()
    let textEngine = SwiftalEngine(consumer: textRenderer, viewport: viewport, scale: 2, clearColor: .ground) {
        let vals = textValues.value
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<vals.count) { idx in
                HStack(spacing: 8) {
                    Text("M\(idx)").font(.caption).foregroundColor(.muted)
                    Spacer()
                    Text(vals[idx]).font(.readout).foregroundColor(.cyan).multilineTextAlignment(.trailing)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    _ = await textEngine.buildScene(viewport: viewport, scale: 2, clearColor: .ground)
    for _ in 0..<3 { _ = try await textRenderer.measureSubmittedFrame() }
    let textLayoutsBefore = textEngine.layoutPassCount
    let textBaseline = await textRenderer.metrics

    let textStart = CFAbsoluteTimeGetCurrent()
    for i in 0..<iterations {
        textValues.value = (0..<fieldCount).map { idx in
            String(format: "%4.1f%%", Double((i * 13 + idx * 7) % 1000) / 10.0)
        }
        await textEngine.waitUntilIdle()
        _ = try await textRenderer.measureSubmittedFrame()
    }
    let textElapsedMS = (CFAbsoluteTimeGetCurrent() - textStart) * 1000
    let textLayoutsDelta = textEngine.layoutPassCount - textLayoutsBefore
    let textShapeMissDelta = await textRenderer.metrics.shapedLineMisses - textBaseline.shapedLineMisses

    // Path B: GPUNumericStream + NumericText (0 layout, 0 CoreText shaping, in-place quad swap).
    let streams = (0..<fieldCount).map { GPUNumericStream(initial: String(format: "%4.1f%%", Double($0)), maxSlots: 6) }
    let streamRenderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
    let streamEngine = SwiftalEngine(consumer: streamRenderer, viewport: viewport, scale: 2, clearColor: .ground) {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<streams.count) { idx in
                HStack(spacing: 8) {
                    Text("M\(idx)").font(.caption).foregroundColor(.muted)
                    Spacer()
                    NumericText(streams[idx]).font(.readout).foregroundColor(.cyan).multilineTextAlignment(.trailing)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    _ = await streamEngine.buildScene(viewport: viewport, scale: 2, clearColor: .ground)
    for _ in 0..<3 { _ = try await streamRenderer.measureSubmittedFrame() }
    let streamBaseline = await streamRenderer.metrics
    let streamLayoutsBefore = streamEngine.layoutPassCount

    let streamStart = CFAbsoluteTimeGetCurrent()
    for i in 0..<iterations {
        for idx in 0..<fieldCount {
            streams[idx].set(String(format: "%4.1f%%", Double((i * 13 + idx * 7) % 1000) / 10.0))
        }
        _ = try await streamRenderer.measureSubmittedFrame()
    }
    let streamElapsedMS = (CFAbsoluteTimeGetCurrent() - streamStart) * 1000
    let streamAfter = await streamRenderer.metrics

    #expect(textLayoutsDelta == iterations)
    #expect(streamEngine.layoutPassCount == streamLayoutsBefore)
    #expect(streamAfter.shapedLineMisses == streamBaseline.shapedLineMisses)
    #expect(streamAfter.glyphRasterMisses == streamBaseline.glyphRasterMisses)
    #expect(streamAfter.slotRebuilds == streamBaseline.slotRebuilds)
    #expect(streamElapsedMS < textElapsedMS)
    print(String(
        format: "[BENCH 12 fields x %d frames] Text(layout+shape): %.2f ms (%.3f ms/f, %d layouts, %llu shapeMiss) | GPUNumericStream: %.2f ms (%.3f ms/f, 0 layouts, 0 shapeMiss) | speedup: %.2fx",
        iterations, textElapsedMS, textElapsedMS / Double(iterations), textLayoutsDelta,
        textShapeMissDelta, streamElapsedMS, streamElapsedMS / Double(iterations),
        textElapsedMS / max(0.001, streamElapsedMS)
    ))
}
