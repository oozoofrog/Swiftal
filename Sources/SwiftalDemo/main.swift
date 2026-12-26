import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Swiftal
import UniformTypeIdentifiers

/// Demo reactive state shared across background threads and live GPU streams.
final class DemoModel: Sendable {
    let particles = Signal(CommandLine.arguments.contains("--particles") || CommandLine.arguments.contains("--morph"))
    let stressMode = Signal(false)
    let overdrive = Signal(false)
    let tapCount = Signal(0)
    let cpuStream = GPURingStream(capacity: 96, minValue: 0, maxValue: 100)
    let gpuStream = GPURingStream(capacity: 96, minValue: 0, maxValue: 100)
    let aneStream = GPURingStream(capacity: 96, minValue: 0, maxValue: 100)

    init() {
        for i in 0..<96 {
            let t = Float(i) * 0.16
            cpuStream.push(42 + sin(t) * 18 + cos(t * 2.3) * 10)
            gpuStream.push(64 + cos(t * 0.85) * 20 + sin(t * 1.9) * 8)
            aneStream.push(28 + max(0, sin(t * 1.4)) * 52)
        }
    }
}

struct MetricTile: SwiftalView {
    let tag: String
    let value: String
    let detail: String
    let fraction: Float
    let accent: ColorRGBA

    var body: some SwiftalView {
        ChamferCard(cut: 10, fill: ColorRGBA.surface.opacity(0.92), border: accent.opacity(0.85), borderWidth: 1.2, glow: 6) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 6) {
                    Circle(fill: accent)
                        .frame(width: 7, height: 7)
                    Text(tag)
                        .font(FontSpec(size: 10, weight: .bold, monospaced: true))
                        .foregroundColor(accent)
                    Spacer()
                    Text(detail)
                        .font(FontSpec(size: 10, weight: .medium, monospaced: true))
                        .foregroundColor(.muted)
                }
                Text(value)
                    .font(FontSpec(size: 26, weight: .heavy, monospaced: true, monospacedDigits: true))
                    .foregroundColor(.text)
                HeatBar(fraction: fraction, segments: 14, gap: 2, fill: accent, track: .track)
                    .frame(height: 6)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity)
    }
}

struct DemoRoot: SwiftalView {
    let model: DemoModel
    let stage: ParticleDemo

    init(model: DemoModel) {
        self.model = model
        stage = ParticleDemo { model.particles.value = false }
    }

    var body: some SwiftalView {
        if model.particles.value {
            stage
        } else {
            SwiftalHUDView(model: model) {
                stage.replay()
                model.particles.value = true
            }
        }
    }
}

struct SwiftalHUDView: SwiftalView {
    let model: DemoModel
    var openParticles: (@MainActor @Sendable () -> Void)? = nil

    var body: some SwiftalView {
        let isOverdrive = model.overdrive.value
        let isStress = model.stressMode.value
        let accent: ColorRGBA = isOverdrive ? .danger : .cyan
        let taps = model.tapCount.value

        VStack(alignment: .leading, spacing: 14) {
            // Header Banner
            ChamferCard(cut: 12, fill: isOverdrive ? .danger : .yellow, border: .clear, borderWidth: 0, glow: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Text("SWIFTAL // METAL GPU UI KIT")
                        .font(FontSpec(size: 16, weight: .heavy, monospaced: true))
                        .foregroundColor(.ground)
                    Spacer()
                    if let openParticles {
                        Button("Particles", action: openParticles)
                            .accessibility(label: "Particles", pressAction: openParticles)
                    }
                    Text("120Hz BACKGROUND RENDERER · 0% MAIN-THREAD LAYOUT")
                        .font(FontSpec(size: 10, weight: .bold, monospaced: true))
                        .foregroundColor(.ground)
                }
                .padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }
            .frame(maxWidth: .infinity)

            // 4-Column Hardware Telemetry Row
            HStack(alignment: .top, spacing: 12) {
                MetricTile(tag: "CPU P+E", value: isOverdrive ? "96%" : "34%", detail: "8P 4E · 68°C",
                           fraction: isOverdrive ? 0.96 : 0.34, accent: isOverdrive ? .danger : .yellow)
                MetricTile(tag: "METAL GPU", value: isOverdrive ? "92%" : "64%", detail: "0.84ms/10k",
                           fraction: isOverdrive ? 0.92 : 0.64, accent: .magenta)
                MetricTile(tag: "UNIFIED MEM", value: isOverdrive ? "94%" : "58%", detail: "SWAP 0.4G",
                           fraction: isOverdrive ? 0.94 : 0.58, accent: .cyan)
                MetricTile(tag: "ANE / PWR", value: isOverdrive ? "91W" : "22W", detail: "1.4k RPM",
                           fraction: isOverdrive ? 0.91 : 0.28, accent: .green)
            }
            .frame(maxWidth: .infinity)

            // Liquid Glass Live GPU Stream Waveform Deck
            GlassPanel(cornerRadius: 16, tint: ColorRGBA.surface.opacity(0.68), specular: 0.85, border: accent.opacity(0.75)) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        Text("// ZERO-LAYOUT GPU RING STREAM")
                            .font(FontSpec(size: 11, weight: .bold, monospaced: true))
                            .foregroundColor(accent)
                        Spacer()
                        Text("STREAM UPDATES BYPASS VIEW TREE & LAYOUT")
                            .font(FontSpec(size: 10, weight: .medium, monospaced: true))
                            .foregroundColor(.muted)
                    }
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("CPU WAVE")
                                .font(FontSpec(size: 9, weight: .bold, monospaced: true))
                                .foregroundColor(.yellow)
                            Sparkline(stream: model.cpuStream, color: .yellow, strokeWidth: 2.2, fillAlpha: 0.26)
                                .frame(height: 68)
                        }
                        .frame(maxWidth: .infinity)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("GPU WAVE")
                                .font(FontSpec(size: 9, weight: .bold, monospaced: true))
                                .foregroundColor(.magenta)
                            Sparkline(stream: model.gpuStream, color: .magenta, strokeWidth: 2.2, fillAlpha: 0.26)
                                .frame(height: 68)
                        }
                        .frame(maxWidth: .infinity)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("NEURAL ANE")
                                .font(FontSpec(size: 9, weight: .bold, monospaced: true))
                                .foregroundColor(.cyan)
                            Sparkline(stream: model.aneStream, color: .cyan, strokeWidth: 2.2, fillAlpha: 0.26)
                                .frame(height: 68)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity)

            // Bottom Row: Radial Gauges + Interactive Controls + Mini 128-Cell GPU Matrix
            HStack(alignment: .top, spacing: 12) {
                ChamferCard(cut: 10, fill: ColorRGBA.surface.opacity(0.9), border: ColorRGBA.cyan.opacity(0.55), borderWidth: 1) {
                    HStack(alignment: .center, spacing: 14) {
                        ZStack(alignment: .center) {
                            Circle(fill: .track, ringWidth: 5, sweep: 1).frame(width: 58, height: 58)
                            Circle(fill: isOverdrive ? .danger : .cyan, ringWidth: 5, sweep: isOverdrive ? 0.94 : 0.72)
                                .frame(width: 58, height: 58)
                            Text(isOverdrive ? "94" : "72")
                                .font(FontSpec(size: 16, weight: .heavy, monospaced: true))
                                .foregroundColor(.text)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SINGLE-PASS SDF MATRIX")
                                .font(FontSpec(size: 11, weight: .bold, monospaced: true))
                                .foregroundColor(.cyan)
                            Text(isStress ? "STRESS MODE ACTIVE" : "1 DRAW CALL · 6 SDF KINDS · CORETEXT ATLAS")
                                .font(FontSpec(size: 10, weight: .regular, monospaced: true))
                                .foregroundColor(.muted)
                            Text("INTERACTIVE TAPS: \(taps)")
                                .font(FontSpec(size: 10, weight: .semibold, monospaced: true))
                                .foregroundColor(.green)
                        }
                        Spacer()
                        HStack(spacing: 8) {
                            Button(action: {
                                model.overdrive.update { $0.toggle() }
                                model.tapCount.update { $0 += 1 }
                            }) {
                                ChamferCard(cut: 6, fill: isOverdrive ? .danger : .surface, border: .danger, borderWidth: 1) {
                                    Text(isOverdrive ? "OVERDRIVE ON" : "OVERDRIVE")
                                        .font(FontSpec(size: 11, weight: .bold, monospaced: true))
                                        .foregroundColor(isOverdrive ? .ground : .danger)
                                        .padding(EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12))
                                }
                            }
                            Button(action: {
                                model.stressMode.update { $0.toggle() }
                                model.tapCount.update { $0 += 1 }
                            }) {
                                ChamferCard(cut: 6, fill: isStress ? .cyan : .surface, border: .cyan, borderWidth: 1) {
                                    Text(isStress ? "10K GRID" : "TOGGLE GRID")
                                        .font(FontSpec(size: 11, weight: .bold, monospaced: true))
                                        .foregroundColor(isStress ? .ground : .cyan)
                                        .padding(EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12))
                                }
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity)

            // High-Density Single-Draw-Call Instanced GPU Thermal Cells
            ChamferCard(cut: 10, fill: ColorRGBA.ground.opacity(0.95), border: ColorRGBA.magenta.opacity(0.55), borderWidth: 1) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("// INSTANCED GPU CORE MATRIX (128 LIVE SDF CELLS IN SAME DRAW CALL)")
                        .font(FontSpec(size: 10, weight: .bold, monospaced: true))
                        .foregroundColor(.magenta)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(0..<4, id: \.self) { row in
                            HStack(spacing: 4) {
                                ForEach(0..<32, id: \.self) { col in
                                    let idx = row * 32 + col
                                    let load = Float((idx * 17 + (isOverdrive ? 63 : 19)) % 100) / 100.0
                                    let cellColor: ColorRGBA = load > 0.85 ? .danger : (load > 0.60 ? .amber : (load > 0.35 ? .cyan : .track))
                                    RoundedRect(cornerRadius: 2, fill: cellColor.opacity(0.35 + load * 0.65))
                                        .frame(height: 11)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

func savePNG(_ image: CGImage, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "SwiftalDemo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "SwiftalDemo", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
}

/// `SwiftalDemo <option> <path>` writes files and exits.
private let exports: [String: @MainActor (String) async throws -> Void] = [
    "--glass-profiles": { try await GlassDemo.profiles(to: $0, appearance: .light) },
    "--glass-profiles-dark": { try await GlassDemo.profiles(to: $0, appearance: .dark) },
    "--glass-frames": { try await GlassDemo.snapshots(to: $0) },
    "--particle-frames": { try await ParticleDemo.exportFrames(to: $0, root: DemoRoot(model: DemoModel())) },
    "--text-snapshot": { path in
        let result = try await SwiftalSnapshot.render(root: TextDemo(), viewport: Size2D(width: 820, height: 540), scale: 1)
        try savePNG(result.image, to: path)
    },
    "--render-preview": { path in
        let model = DemoModel()
        let result = try await SwiftalSnapshot.render(
            root: SwiftalHUDView(model: model),
            viewport: Size2D(width: 820, height: 540),
            scale: 2,
            clearColor: .ground,
            streams: [model.cpuStream, model.gpuStream, model.aneStream]
        )
        try savePNG(result.image, to: path)
        print("Rendered Swiftal GPU Preview: \(result.image.width)x\(result.image.height) px")
        print(String(format: "Layout: %.2f ms | Primitives: %d | TextRuns: %d | Glyphs: %d | DrawCalls: %d | CPU Encode: %.3f ms | GPU: %.3f ms",
                     result.scene.layoutDurationUs / 1000.0,
                     result.scene.primitives.count,
                     result.scene.textRuns.count,
                     result.metrics.glyphCount,
                     result.metrics.drawCallCount,
                     result.metrics.cpuEncodeMS,
                     result.metrics.gpuMS))
    },
    "--topview-3d-video": { directory in
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try await renderTopViewVideo(to: directory)
    },
    "--3d-snapshot": { directory in
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try await render3DSnapshots(to: directory)
    },
    "--3d-video": { directory in
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try await render3DVideoFrames(to: directory)
    }
]

/// Launch with --panel to exercise a fixed header and a scrollable keyboard/AX list.
private struct PanelDemo: SwiftalView {
    let selection = Signal(0)

    var body: some SwiftalView {
        let selected = selection.value
        VStack(spacing: 0) {
            Text("Swiftal   /   Selected row \(selected + 1)")
                .font(.headline).frame(height: 56, maxWidth: .infinity)
                .background {
                    Canvas { frame, draw in
                        draw.effect(.init(kind: .grid, speed: 0.3), in: frame, color: .cyan.opacity(0.25))
                        draw.effect(.init(kind: .shimmer, speed: 0.4), in: frame, color: .cyan.opacity(0.4))
                    }
                }
                .accessibility(label: "Selected row \(selected + 1)", role: .header)
            ScrollView {
                ForEach(0..<50) { index in
                    Text("Row \(index + 1)     •     스크롤 및 키보드 탐색")
                        .frame(height: 40, maxWidth: .infinity)
                        .background(selected == index ? .cyan.opacity(0.35) : .surface)
                        .focusable(id: "row-\(index)", action: { selection.value = index })
                        .accessibility(identifier: "row-\(index)", label: "Row \(index + 1)",
                                       role: .radioButton, isSelected: selected == index)
                }
            }
        }
    }
}

@MainActor
final class DemoAppDelegate: NSObject, NSApplicationDelegate {
    let model = DemoModel()
    let model3D = Demo3DModel()
    let controller3D = Demo3DController()
    var window: NSWindow?
    var timer: Timer?
    var phase: Float = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            if CommandLine.arguments.contains("--glass") || Bundle.main.bundleIdentifier == "local.swiftal.GlassDemo" {
                window = try GlassDemo.window()
                return
            }
            if CommandLine.arguments.contains("--3d") {
                try launch3D()
                return
            }
            let panel = CommandLine.arguments.contains("--panel")
            let textDemo = CommandLine.arguments.contains("--text")
            let host: SwiftalHostView
            if textDemo { host = try SwiftalHostView(root: TextDemo()) }
            else if panel { host = try SwiftalHostView(root: PanelDemo()) }
            else { host = try SwiftalHostView(root: DemoRoot(model: model)) }
            host.allowsKeyboardFocus = panel || textDemo
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            w.title = "Swiftal — Metal Background UI Kit Demo"
            w.contentView = host
            w.center()
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.window = w

            if textDemo { return }
            if panel {
                w.makeFirstResponder(host.metalView)
                host.frameRatePolicy = .capped(120)
                host.setScreenEffect(.cyberpunkCRT())
                host.playCRTTransition(.init(kind: .powerOn, timeline: .init(duration: 0.7)))
                return
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard !self.model.particles.value else { return }
                    self.phase += 0.12
                    self.model.cpuStream.push(42 + sin(self.phase) * 24 + cos(self.phase * 2.1) * 10)
                    self.model.gpuStream.push(60 + cos(self.phase * 0.9) * 22 + sin(self.phase * 1.7) * 12)
                    self.model.aneStream.push(20 + max(0, sin(self.phase * 1.6)) * 68)
                }
            }
        } catch {
            fputs("SwiftalDemo error: \(error)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    /// `--3d`: multi-strata Z-depth deck (drag = orbit, click = focus) beside the mesh-occlusion scene.
    private func launch3D() throws {
        let host = try make3DHost(model: model3D, controller: controller3D)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 640),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "Swiftal 0.8 — Full 3D Spatial Metal"
        w.contentView = host
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(host.metalView)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        controller3D.startChassisSpin()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.phase += 0.1
                for (k, stream) in self.model3D.streams.enumerated() {
                    let t = self.phase + Float(k) * 1.7
                    stream.push(48 + sin(t) * 22 + cos(t * 2.6) * 9)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = DemoAppDelegate()
    let arguments = CommandLine.arguments
    if arguments.count == 3, let export = exports[arguments[1]] {
        // `app.run()` serves the main actor. A top-level `await` would occupy the main actor instead, and the
        // engines of the windows could not publish.
        Task {
            do {
                try await export(arguments[2])
                exit(0)
            } catch {
                fputs("SwiftalDemo error: \(error)\n", stderr)
                exit(1)
            }
        }
    } else {
        app.delegate = delegate
        app.setActivationPolicy(.regular)
    }
    app.run()
}
