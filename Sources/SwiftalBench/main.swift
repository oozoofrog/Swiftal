import Foundation
import Metal
import Swiftal

struct Matrix10KView: SwiftalView {
    let rows: Int
    let cols: Int
    let seed: Signal<Int>

    var body: some SwiftalView {
        let s = seed.value
        VStack(alignment: .leading, spacing: 1) {
            ForEach(0..<rows, id: \.self) { r in
                HStack(spacing: 1) {
                    ForEach(0..<cols, id: \.self) { c in
                        let v = Float((r * cols + c + s * 7) % 100) / 100.0
                        let color: ColorRGBA = v > 0.85 ? .danger : (v > 0.55 ? .amber : .cyan)
                        RoundedRect(cornerRadius: 2, fill: color.opacity(0.4 + v * 0.6))
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
        .padding(8)
    }
}

struct StreamDeckView: SwiftalView {
    let streams: [GPURingStream]

    var body: some SwiftalView {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<streams.count, id: \.self) { i in
                Sparkline(stream: streams[i], color: i % 2 == 0 ? .cyan : .magenta, strokeWidth: 2, fillAlpha: 0.25)
                    .frame(height: 44)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

do {
    let renderer = try MetalBackgroundRenderer()
    print("SwiftalBench on GPU: \(renderer.device.name)")

    // 1. 10,000-Node End-to-End Declarative DSL + Background Layout + Metal Single-Draw-Call Benchmark
    let seed = Signal(0)
    let viewport = Size2D(width: 1000, height: 1000)
    let engine = SwiftalEngine(
        root: Matrix10KView(rows: 100, cols: 100, seed: seed),
        consumer: renderer,
        viewport: viewport,
        scale: 1,
        clearColor: .ground
    )
    let coldScene = engine.buildSceneSync(viewport: viewport, scale: 1, clearColor: .ground)
    var warmLayoutMS: [Double] = []
    var latestScene = coldScene
    for i in 1...10 {
        seed.value = i
        latestScene = engine.buildSceneSync(viewport: viewport, scale: 1, clearColor: .ground)
        warmLayoutMS.append(latestScene.layoutDurationUs / 1000.0)
    }
    let avgLayoutMS = warmLayoutMS.reduce(0, +) / Double(warmLayoutMS.count)
    let gpuBench = try renderer.benchmarkOffscreen(scene: latestScene, iterations: 60)

    print("\n=== Benchmark 1: 10,000 Declarative UI Nodes (100x100 ForEach Grid) ===")
    print(String(format: "Primitives emitted:   %d", latestScene.primitives.count))
    print(String(format: "DSL+Layout (cold):    %.3f ms", coldScene.layoutDurationUs / 1000.0))
    print(String(format: "DSL+Layout (warm):    %.3f ms (avg over 10 passes, off-main-thread)", avgLayoutMS))
    print(String(format: "Metal Draw Calls:     %d", gpuBench.drawCallCount))
    print(String(format: "Metal CPU Encode:     avg %.3f ms | p95 %.3f ms", gpuBench.averageCPUEncodeMS, gpuBench.p95CPUEncodeMS))
    print(String(format: "Metal GPU Render:     avg %.3f ms | p95 %.3f ms", gpuBench.averageGPUMS, gpuBench.p95GPUMS))
    print(String(format: "GPU Wall Frame Time:  %.3f ms (%.0f FPS equivalent)", gpuBench.averageFrameMS, 1000.0 / max(0.001, gpuBench.averageFrameMS)))

    // 2. Zero-Layout-Invalidation 8-Stream 120Hz GPU Sparkline Update Benchmark
    let streams = (0..<8).map { _ in GPURingStream(capacity: 120, minValue: 0, maxValue: 100) }
    for (idx, stream) in streams.enumerated() {
        for j in 0..<120 { stream.push(50 + sin(Float(j + idx) * 0.15) * 40) }
    }
    let streamEngine = SwiftalEngine(
        root: StreamDeckView(streams: streams),
        consumer: renderer,
        viewport: Size2D(width: 800, height: 480),
        scale: 2,
        clearColor: .ground
    )
    let streamScene = streamEngine.buildSceneSync(viewport: Size2D(width: 800, height: 480), scale: 2, clearColor: .ground)
    let passesBefore = streamEngine.layoutPassCount
    let t0 = ContinuousClock.now
    for step in 0..<120 {
        for (idx, stream) in streams.enumerated() {
            stream.push(50 + sin(Float(step + idx) * 0.2) * 42)
        }
        _ = try renderer.renderOffscreen(scene: streamScene, streams: streams)
    }
    let elapsed = t0.duration(to: .now)
    let totalMS = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
    let passesAfter = streamEngine.layoutPassCount

    print("\n=== Benchmark 2: 8 Live GPU Sparkline Streams x 120 Frames (Retina 1600x960) ===")
    print("DSL Layout passes during 120 stream frames: \(passesAfter - passesBefore) (0 = zero tree rebuilds!)")
    print(String(format: "120 full Retina offscreen readbacks: %.2f ms total (%.3f ms/frame)", totalMS, totalMS / 120.0))
} catch {
    fputs("SwiftalBench failed: \(error)\n", stderr)
    exit(1)
}
