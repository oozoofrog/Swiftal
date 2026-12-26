import AppKit
import Metal
import QuartzCore
import Swiftal
import SwiftalDSL
import SwiftUI

private func elapsed(_ start: Double) -> Double { (CACurrentMediaTime() - start) * 1000 }
private func ms(_ value: Double) -> String { String(format: "%.4f", value) }

private enum Backend: String, CaseIterable {
    case swiftal = "Swiftal"
    case swiftUI = "SwiftUI"
    case appKit = "AppKit/CALayer (UIKit equiv.)"
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private extension ColorRGBA {
    var cg: CGColor {
        CGColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
    }
    var color: SwiftUI.Color {
        SwiftUI.Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: Double(a))
    }
}

// Offscreen layer-hosting NSView. Use the same top-left point coordinates as the DSL and SwiftUI.
@MainActor
private final class Surface {
    let view: NSView
    let root = CALayer()

    init(width: Int, height: Int, scale: CGFloat) {
        view = NSView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        root.frame = view.bounds
        root.contentsScale = scale
        root.backgroundColor = ColorRGBA.ground.cg
        view.layer = root
        view.wantsLayer = true
    }

    func image() throws -> CGImage {
        let scale = root.contentsScale
        let w = Int(root.bounds.width * scale), h = Int(root.bounds.height * scale)
        let ctx = try Bitmap(w, h).context
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        root.render(in: ctx)
        guard let image = ctx.makeImage() else { throw Failure("Layer snapshot failed") }
        return image
    }
}

@MainActor
private func transaction(_ changes: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    changes()
    CATransaction.commit()
    CATransaction.flush()
}

@MainActor
private func snapshot<V: SwiftUI.View>(_ content: V, scale: CGFloat) throws -> CGImage {
    let renderer = ImageRenderer(content: content)
    renderer.scale = scale
    guard let image = renderer.cgImage else { throw Failure("ImageRenderer returned nil") }
    return image
}

// Force potentially deferred CGImages into the same CPU-readable destination on every backend.
private struct Bitmap {
    let context: CGContext

    init(_ width: Int, _ height: Int) throws {
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: info) else { throw Failure("Bitmap allocation failed") }
        self.context = context
    }

    func draw(_ image: CGImage) throws {
        guard image.width == context.width, image.height == context.height else {
            throw Failure("Invalid snapshot \(image.width)×\(image.height)")
        }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.flush()
    }

    private func lit(_ x: Int, _ y: Int) -> Bool {
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        let p = (y * context.width + x) * 4
        return max(bytes[p], bytes[p + 1], bytes[p + 2]) > 64
    }

    func checkGrid(_ count: Int) throws {
        for i in 0..<count where !lit(i % 100 * 10 + 5, i / 100 * 10 + 5) {
            throw Failure("Missing grid cell \(i)")
        }
    }

    func checkTraces(_ step: Int) throws {
        for row in 0..<8 {
            // Sample near the midpoint of the trace, well away from line caps.
            let y = 2 * (8 + row * 58) + Int(100 * (1 - sample(row, step - 60)))
            guard (y-3...y+3).contains(where: { lit(793, $0) }) else {
                throw Failure("Missing waveform \(row) at step \(step)")
            }
        }
    }
}

// MARK: - Grid and reactive state

private func cellColor(_ index: Int, _ seed: Int) -> ColorRGBA {
    let v = Float((index + seed * 7) % 100) / 100
    let base: ColorRGBA = v > 0.85 ? .danger : (v > 0.55 ? .amber : .cyan)
    return base.opacity(0.4 + 0.6 * v)
}

private struct MetalGrid: SwiftalView {
    let count: Int
    @Signal var seed = 0

    var body: some SwiftalView {
        let value = seed
        SwiftalDSL.VStack(alignment: .leading, spacing: 2) {
            SwiftalDSL.ForEach(0..<(count / 100), id: \.self) { row in
                SwiftalDSL.HStack(spacing: 2) {
                    SwiftalDSL.ForEach(0..<100, id: \.self) { column in
                        RoundedRect(cornerRadius: 2, fill: cellColor(row * 100 + column, value))
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }.padding(1)
    }

    @MainActor func engine() -> SwiftalEngine {
        SwiftalEngine(root: self, viewport: Size2D(width: 1000, height: 1000), scale: 1)
    }
}

@MainActor
private final class GridModel: ObservableObject {
    @Published var seed = 0
    var evaluatedSeed = -1

    func read() -> Int {
        evaluatedSeed = seed
        return seed
    }
}

private struct NativeGrid: SwiftUI.View {
    let count: Int
    @ObservedObject var model: GridModel

    var body: some SwiftUI.View {
        let value = model.read()
        SwiftUI.VStack(alignment: .leading, spacing: 2) {
            SwiftUI.ForEach(0..<(count / 100), id: \.self) { row in
                SwiftUI.HStack(spacing: 2) {
                    SwiftUI.ForEach(0..<100, id: \.self) { column in
                        RoundedRectangle(cornerRadius: 2, style: .circular)
                            .fill(cellColor(row * 100 + column, value).color)
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
        .padding(1)
        .frame(width: 1000, height: 1000, alignment: .topLeading)
        .background(ColorRGBA.ground.color)
    }
}

@MainActor
private final class GridHost: NSHostingView<NativeGrid> {
    var passes = 0
    override func layout() {
        passes += 1
        super.layout()
    }

    func update() {
        needsLayout = true
        layoutSubtreeIfNeeded()
    }
}

@MainActor
private func makeHost(_ grid: NativeGrid) -> GridHost {
    let host = GridHost(rootView: grid)
    host.frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    host.update()
    return host
}

@MainActor
private func layerGrid(_ count: Int) -> Surface {
    let surface = Surface(width: 1000, height: 1000, scale: 1)
    transaction {
        for i in 0..<count {
            let cell = CALayer()
            cell.frame = CGRect(x: i % 100 * 10 + 1, y: i / 100 * 10 + 1, width: 8, height: 8)
            cell.cornerRadius = 2
            cell.backgroundColor = cellColor(i, 0).cg
            surface.root.addSublayer(cell)
        }
        surface.root.layoutIfNeeded()
    }
    return surface
}

private struct GridResult {
    let main, total, raster: Double
    let passes: Int
    var enqueue: Double?
    var cold: Double?
    var warm: Double?
    var metal: OffscreenBenchmark?
}

@MainActor
private func grid(_ backend: Backend, count: Int, renderer: MetalBackgroundRenderer) async throws -> GridResult {
    switch backend {
    case .swiftal:
        let start = CACurrentMediaTime()
        let engine = MetalGrid(count: count).engine()
        let dispatch = CACurrentMediaTime()
        engine.invalidate()
        let enqueue = elapsed(dispatch)
        let main = elapsed(start)
        await engine.waitUntilIdle()
        guard let scene = engine.latestScene, scene.primitives.count == count else {
            throw Failure("Incomplete grid scene")
        }
        let (raster, total) = try await Task.detached {
            let t = CACurrentMediaTime()
            let bitmap = try Bitmap(1000, 1000)
            try await bitmap.draw(renderer.renderOffscreen(scene: scene))
            let duration = elapsed(t)
            let total = elapsed(start)
            try bitmap.checkGrid(count)
            return (duration, total)
        }.value
        let passes = engine.layoutPassCount
        engine.invalidate()
        await engine.waitUntilIdle()
        guard let warm = engine.latestScene, warm.revision > scene.revision else {
            throw Failure("Missing warm layout")
        }
        let metal = try await Task.detached {
            try await renderer.benchmarkOffscreen(scene: warm, iterations: 60)
        }.value
        return GridResult(main: main, total: total, raster: raster, passes: passes,
                          enqueue: enqueue, cold: scene.layoutDurationUs / 1000, warm: warm.layoutDurationUs / 1000, metal: metal)
    case .swiftUI:
        return try autoreleasepool {
            let start = CACurrentMediaTime()
            let content = NativeGrid(count: count, model: GridModel())
            let host = makeHost(content)
            let layout = elapsed(start)
            guard host.passes > 0, content.model.evaluatedSeed == 0 else { throw Failure("Host did not layout") }
            let t = CACurrentMediaTime()
            let bitmap = try Bitmap(1000, 1000)
            try bitmap.draw(snapshot(content, scale: 1))
            let raster = elapsed(t)
            try bitmap.checkGrid(count)
            return GridResult(main: layout + raster, total: layout + raster, raster: raster, passes: host.passes)
        }
    case .appKit:
        return try autoreleasepool {
            let start = CACurrentMediaTime()
            let surface = layerGrid(count)
            let layout = elapsed(start)
            guard surface.root.sublayers?.count == count else { throw Failure("Incomplete CA grid") }
            let t = CACurrentMediaTime()
            let bitmap = try Bitmap(1000, 1000)
            try bitmap.draw(surface.image())
            let raster = elapsed(t)
            try bitmap.checkGrid(count)
            return GridResult(main: layout + raster, total: layout + raster, raster: raster, passes: 1)
        }
    }
}

private struct UpdateResult: Sendable {
    /// Nil when the work changes between threads and nobody measured the part on main.
    let main: Double?
    let total: Double
    let passes: Int
}

@MainActor
private func burst(_ backend: Backend) async throws -> UpdateResult {
    switch backend {
    case .swiftal:
        let content = MetalGrid(count: 1000)
        let engine = content.engine()
        engine.invalidate()
        await engine.waitUntilIdle()
        let before = engine.layoutPassCount
        let start = CACurrentMediaTime()
        for seed in 1...50 { content.seed = seed }
        let main = elapsed(start)
        await engine.waitUntilIdle()
        let total = elapsed(start)
        guard let scene = engine.latestScene, scene.primitives.count == 1000,
              scene.primitives.first?.fill == cellColor(0, 50), engine.layoutPassCount > before else {
            throw Failure("Signal burst did not settle")
        }
        return UpdateResult(main: main, total: total, passes: engine.layoutPassCount - before)
    case .swiftUI:
        let model = GridModel()
        let host = makeHost(NativeGrid(count: 1000, model: model))
        let before = host.passes
        let start = CACurrentMediaTime()
        for seed in 1...50 {
            model.seed = seed
            host.update()
            guard model.evaluatedSeed == seed else { throw Failure("Stale SwiftUI grid at \(seed)") }
        }
        let total = elapsed(start)
        return UpdateResult(main: total, total: total, passes: host.passes - before)
    case .appKit:
        let surface = layerGrid(1000)
        guard let cells = surface.root.sublayers, cells.count == 1000 else { throw Failure("Missing layers") }
        let start = CACurrentMediaTime()
        for seed in 1...50 {
            transaction {
                for (index, cell) in cells.enumerated() { cell.backgroundColor = cellColor(index, seed).cg }
            }
        }
        let total = elapsed(start)
        guard cells[0].backgroundColor == cellColor(0, 50).cg else { throw Failure("Stale CA grid") }
        return UpdateResult(main: total, total: total, passes: 50)
    }
}

// MARK: - Eight 784×50 point traces with 8 point gaps

private func sample(_ row: Int, _ step: Int) -> Float {
    0.5 + 0.4 * sin(Float(step + row) * 0.15)
}

private func ink(_ row: Int) -> ColorRGBA { row.isMultiple(of: 2) ? .cyan : .magenta }

private struct Traces: Sendable {
    let streams = (0..<8).map { _ in GPURingStream(capacity: 120) }

    init() {
        for step in 0..<120 { push(step) }
    }

    func push(_ step: Int) {
        for (row, stream) in streams.enumerated() { stream.push(sample(row, step)) }
    }

    func path(_ row: Int) -> CGPath {
        let path = CGMutablePath()
        let values = streams[row].snapshotNormalized().values
        for (i, value) in values.enumerated() {
            let point = CGPoint(x: 8 + CGFloat(i) * 784 / 119,
                                y: CGFloat(8 + row * 58) + 50 * CGFloat(1 - value))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

private struct MetalTraces: SwiftalView {
    let traces: Traces
    var body: some SwiftalView {
        SwiftalDSL.VStack(alignment: .leading, spacing: 8) {
            SwiftalDSL.ForEach(0..<8, id: \.self) { row in
                Sparkline(stream: traces.streams[row], color: ink(row), strokeWidth: 2, fillAlpha: 0)
                    .frame(width: 784, height: 50)
            }
        }.padding(8)
    }
}

private struct NativeTraces: SwiftUI.View {
    let traces: Traces
    var body: some SwiftUI.View {
        SwiftUI.Canvas { context, _ in
            for row in 0..<8 {
                context.stroke(Path(traces.path(row)), with: .color(ink(row).color),
                               style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
        }
        .frame(width: 800, height: 480)
        .background(ColorRGBA.ground.color)
    }
}

// Measure full CGImage production, including ring pushes and per-frame allocations.
private func frames(_ traces: Traces, isolation: isolated (any Actor)? = #isolation,
                    render: () async throws -> CGImage) async throws -> UpdateResult {
    // The loop stays on the actor of its caller. Attribute the entire interval to it.
    let onMain = isolation === MainActor.shared
    var completed = 0
    let bitmap = try Bitmap(1600, 960)
    let start = CACurrentMediaTime()
    for step in 120..<240 {
        traces.push(step)
        let image = try await render()
        try autoreleasepool {
            try bitmap.draw(image)
            try bitmap.checkTraces(step)
        }
        completed += 1
    }
    let total = elapsed(start)
    guard traces.streams.allSatisfy({ $0.generation == 240 }) else {
        throw Failure("Incomplete waveform sequence")
    }
    return UpdateResult(main: onMain ? total : nil, total: total, passes: completed)
}

@MainActor
private func waveform(_ backend: Backend, renderer: MetalBackgroundRenderer) async throws -> UpdateResult {
    if backend == .swiftal {
        return try await Task.detached {
            precondition(!Thread.isMainThread)
            let traces = Traces()
            let engine = await SwiftalEngine(root: MetalTraces(traces: traces),
                                             viewport: Size2D(width: 800, height: 480), scale: 2)
            let scene = await engine.buildScene()
            guard scene.primitives.count == 8 else { throw Failure("Missing sparkline slots") }
            let before = await engine.layoutPassCount
            let result = try await frames(traces) {
                try await renderer.renderOffscreen(scene: scene, streams: traces.streams)
            }
            let passes = await engine.layoutPassCount - before
            return UpdateResult(main: result.main, total: result.total, passes: passes)
        }.value
    }
    let traces = Traces()
    if backend == .swiftUI {
        return try await frames(traces) { try autoreleasepool { try snapshot(NativeTraces(traces: traces), scale: 2) } }
    } else {
        let surface = Surface(width: 800, height: 480, scale: 2)
        let layers = (0..<8).map { row in
            let layer = CAShapeLayer()
            layer.frame = surface.root.bounds
            layer.contentsScale = 2
            layer.fillColor = nil
            layer.strokeColor = ink(row).cg
            layer.lineWidth = 2
            layer.lineJoin = .round
            surface.root.addSublayer(layer)
            return layer
        }
        return try await frames(traces) {
            try autoreleasepool {
                transaction {
                    for (row, layer) in layers.enumerated() { layer.path = traces.path(row) }
                }
                return try surface.image()
            }
        }
    }
}

// MARK: - Report the actual median-wall trial, keeping its component timings together.

private func summary<T>(_ samples: [T], by time: KeyPath<T, Double>) -> (T, String) {
    let sorted = samples.sorted { $0[keyPath: time] < $1[keyPath: time] }
    let middle = sorted[sorted.count / 2]
    let range = "\(ms(sorted.first![keyPath: time]))–\(ms(sorted.last![keyPath: time]))"
    return (middle, "\(ms(middle[keyPath: time])) [\(range)]")
}

private func drawMotionBenchHUD(_ out: inout PrimitiveEmitter, spin: Float, rotor: GPURotor?) {
    let labels = ["CPU", "GPU", "MEM", "SSD", "NET", "28%", "42%", "71%", "1.1T", "↓470K", "31W · 77°C · 1.1k RPM", "3"]
    out.roundedRect(Rect2D(x: 0, y: 0, width: 400, height: 88), fill: .surface, cornerRadius: 16, border: .cyan, borderWidth: 1)
    let center = Point2D(x: 44, y: 44)
    func blades(_ target: inout PrimitiveEmitter, angleOffset: Float) {
        for i in 0..<19 {
            let a = Float(i) * 2 * .pi / 19 + angleOffset
            let p0 = Point2D(x: center.x + 8 * cos(a), y: center.y + 8 * sin(a))
            let p1 = Point2D(x: center.x + 22 * cos(a + 0.15), y: center.y + 22 * sin(a + 0.15))
            target.line(from: p0, to: p1, color: .cyan, width: 1.2, glow: 0)
        }
    }
    if let rotor {
        out.rotating(about: center, rotor: rotor) { blades(&$0, angleOffset: 0) }
    } else {
        blades(&out, angleOffset: spin)
    }
    for (idx, text) in labels.enumerated() {
        let x = Float(96 + (idx % 6) * 48)
        let y: Float = idx < 6 ? 16 : 48
        out.text(text, frame: Rect2D(x: x, y: y, width: 46, height: 18),
                 font: FontSpec(family: "Menlo-Bold", size: 11), color: .text, alignment: .center)
    }
}

@MainActor
private func run() async throws {
    _ = NSApplication.shared
    let renderer = try MetalBackgroundRenderer()
    print("# SwiftalBench · \(renderer.device.name) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Median wall trial [min–max], 5 rotating trials unless capped. All times in ms.")
    print("Offscreen CGImages drawn to BGRA bitmaps, no WindowServer presentation. Main counts workload only, excluding async waits.")
    print("\n## 1. Eager grid · 100 columns · 1000×1000 @1x")
    print("SwiftUI host layout and independent ImageRenderer snapshot are additive. CA builds once then snapshots.")
    print("Swiftal main = engine setup + enqueue. Total includes first layout, scheduling and readback. Warm layout is separate.\n")
    print("| Cells | Backend | Main ms | Build/layout ms | Image ms | Total ms [range] | Layout passes | Draw calls / notes |")
    print("|---:|---|---:|---:|---:|---:|---:|---|")
    var metalRows = [String]()
    var capped = false
    for count in [1000, 5000, 10000] {
        var results = [Backend: [GridResult]]()
        for trial in 0..<5 {
            for offset in 0..<3 {
                let backend = Backend.allCases[(trial + offset) % 3]
                if backend == .swiftUI && capped { continue }
                let result = try await grid(backend, count: count, renderer: renderer)
                results[backend, default: []].append(result)
                if backend == .swiftUI && result.total > 5000 { capped = true }
            }
        }
        for backend in Backend.allCases {
            guard let samples = results[backend] else {
                print("| \(count) | \(backend.rawValue) | — | — | — | — | — | Skipped after >5 s trial |")
                continue
            }
            let (r, total) = summary(samples, by: \.total)
            var layout = ms(r.main - r.raster)
            var notes = backend == .swiftUI ? "Host layouts" : "Explicit placement"
            if let gpu = r.metal, let enqueue = r.enqueue, let cold = r.cold, let warm = r.warm {
                layout = "\(ms(cold)) cold / \(ms(warm)) warm (BG)"
                notes = "Enqueue \(ms(enqueue)) · \(gpu.drawCallCount) draw/frame"
                let fps = String(format: "%.0f", 1000 / gpu.averageFrameMS)
                metalRows.append("| \(count) | \(ms(gpu.averageCPUEncodeMS)) | \(ms(gpu.averageGPUMS)) | \(ms(gpu.averageFrameMS)) | \(fps) |")
            }
            if samples.count < 5 { notes += " · capped at \(samples.count) trial(s), >5 s" }
            print("| \(count) | \(backend.rawValue) | \(ms(r.main)) | \(layout) | \(ms(r.raster)) | \(total) | \(r.passes) | \(notes) |")
        }
    }
    print("\nSwiftal Metal means over 60 warmed, pipelined frames on a fixed scene, excluding readback. Other draw counts unavailable.\n")
    print("| Cells | CPU encode ms | GPU ms | Wall ms/frame | FPS equivalent |")
    print("|---:|---:|---:|---:|---:|")
    metalRows.forEach { print($0) }

    for live in [false, true] {
        print(live ? "\n## 3. Live telemetry · 8 × 120 samples · 120 frames · 800×480 @2x"
                   : "\n## 2. State burst · 50 mutations × 1000 cells · no rasterization")
        print("\n| Backend | Main ms | Total ms [range] | ms/frame | Layout passes / cycles | Notes |")
        print("|---|---:|---:|---:|---:|---|")
        var results = [Backend: [UpdateResult]]()
        for trial in 0..<5 {
            for offset in 0..<3 {
                let backend = Backend.allCases[(trial + offset) % 3]
                let result = live ? try await waveform(backend, renderer: renderer) : try await burst(backend)
                results[backend, default: []].append(result)
            }
        }
        for backend in Backend.allCases {
            let (r, total) = summary(results[backend]!, by: \.total)
            let note: String
            switch backend {
            case .swiftal: note = live ? "DSL layouts · Metal readbacks on the render thread" : "BG layouts · coalesced to idle"
            case .swiftUI: note = live ? "Main Canvas renders" : "Host layouts · forced per mutation"
            case .appKit: note = live ? "Main shape renders" : "Color batches + flushes"
            }
            print("| \(backend.rawValue) | \(r.main.map(ms) ?? "—") | \(total) | \(live ? ms(r.total / 120) : "—") | \(r.passes) | \(note) |")
        }
    }

    // Section 4: Zero-layout GPU motion vs layout-driven animation (19 blades + 12 text labels, 120 frames).
    print("\n## 4. Continuous GPU motion · 19-blade rotor + 12 labels · 120 frames · 400×88 @2x")
    print("Compares rebuilding a Signal-driven scene each frame versus retaining one scene with `GPURotor` + `PrimitiveEmitter.rotating`.\n")
    print("| Mode | Layout passes | CPU encode ms | GPU ms | Wall ms/frame | GPU-only ratio |")
    print("|---|---:|---:|---:|---:|---:|")
    let viewport = Size2D(width: 400, height: 88)

    // Layout-driven rebuild (120 Signal mutations)
    let angle = Signal(Float(0))
    let rebuildRenderer = try MetalBackgroundRenderer()
    let rebuildEngine = SwiftalEngine(consumer: rebuildRenderer, viewport: viewport, scale: 2, clearColor: .clear) {
        Canvas(size: viewport) { _, out in drawMotionBenchHUD(&out, spin: angle.value, rotor: nil) }
    }
    await rebuildEngine.buildScene()
    let rebuildPassesBefore = rebuildEngine.layoutPassCount
    let rebuildStart = CACurrentMediaTime()
    var rebuildEncode = 0.0, rebuildGPU = 0.0
    for i in 1...120 {
        angle.value = Float(i) * 0.05
        await rebuildEngine.buildScene()
        let m = try await rebuildRenderer.measureSubmittedFrame()
        rebuildEncode += m.cpuEncodeMS
        rebuildGPU += m.gpuMS
    }
    let rebuildWall = (CACurrentMediaTime() - rebuildStart) * 1000 / 120
    let rebuildPasses = rebuildEngine.layoutPassCount - rebuildPassesBefore
    let rebuildRatio = await rebuildRenderer.metrics.gpuOnlyRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "0%"
    print("| Layout-driven Signal | \(rebuildPasses) | \(ms(rebuildEncode / 120)) | \(ms(rebuildGPU / 120)) | \(ms(rebuildWall)) | \(rebuildRatio) |")

    // Zero-layout GPU rotor (1 layout pass, 120 GPU-only frames)
    let rotor = GPURotor().rebased(rate: 0.85, at: 0)
    let gpuRenderer = try MetalBackgroundRenderer()
    let gpuEngine = SwiftalEngine(consumer: gpuRenderer, viewport: viewport, scale: 2, clearColor: .clear) {
        Canvas(size: viewport) { _, out in drawMotionBenchHUD(&out, spin: 0, rotor: rotor) }
    }
    let gpuScene = await gpuEngine.buildScene()
    let gpuPassesBefore = gpuEngine.layoutPassCount
    let gpuBench = try await gpuRenderer.benchmarkOffscreen(scene: gpuScene, iterations: 120, reuseScene: true, animated: true)
    let gpuPasses = gpuEngine.layoutPassCount - gpuPassesBefore
    let gpuRatio = await gpuRenderer.metrics.gpuOnlyRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "0%"
    print("| Zero-layout GPURotor | \(gpuPasses) | \(ms(gpuBench.averageCPUEncodeMS)) | \(ms(gpuBench.averageGPUMS)) | \(ms(gpuBench.averageFrameMS)) | \(gpuRatio) |")
    print(String(format: "Warm GPU rotor CPU encode + commit (µs): median %.2f, P95 %.2f, P99 %.2f",
                 gpuBench.medianCPUEncodeMS * 1000, gpuBench.p95CPUEncodeMS * 1000, gpuBench.p99CPUEncodeMS * 1000))
}

do {
    let args = Set(CommandLine.arguments.dropFirst())
    if args.contains("--video") {
        try await runVideoStandaloneBench()
        print("\n---\n")
        try await runVideoOverQUICBench()
        print("\n---\n")
        try await runVideoPipelinedQUICBench()
        print("\n---\n")
        try await runVideoTCPRelayBench()
    } else if args.contains("--video-standalone") {
        try await runVideoStandaloneBench()
    } else if args.contains("--video-quic") {
        try await runVideoOverQUICBench()
        print("\n---\n")
        try await runVideoPipelinedQUICBench()
        print("\n---\n")
        try await runVideoTCPRelayBench()
    } else if args.contains("--quic") {
        try await runQUICComparisonBench()
    } else if args.contains("--preview") {
        try await runPreviewBench()
        print("\n---\n")
        try await runQUICComparisonBench()
    } else if args.contains("--all") {
        try await run()
        print("\n---\n")
        try await runPreviewBench()
        print("\n---\n")
        try await runQUICComparisonBench()
        print("\n---\n")
        try await runVideoStandaloneBench()
        print("\n---\n")
        try await runVideoOverQUICBench()
        print("\n---\n")
        try await runVideoPipelinedQUICBench()
        print("\n---\n")
        try await runVideoTCPRelayBench()
    } else {
        try await run()
    }
} catch {
    FileHandle.standardError.write(Data("SwiftalBench failed: \(error)\n".utf8))
    exit(1)
}
