import Foundation
import Swiftal

struct ParticleDemo: SwiftalView {
    private let morph = Signal<MorphDemo?>(nil)
    private let effect: Signal<ParticleAttraction>
    private let selection: Signal<ParticleAttraction.Preset>
    private let close: @MainActor @Sendable () -> Void

    init(preset: ParticleAttraction.Preset = .vortex, start: Double = GPUMotionClock.now(),
         close: @escaping @MainActor @Sendable () -> Void) {
        selection = Signal(preset)
        effect = Signal(.init(preset: preset, center: .zero, pulseStart: start))
        self.close = close
        if CommandLine.arguments.contains("--morph") { openMorph() }
    }

    private func openMorph() {
        morph.value = MorphDemo { [weak morph] in morph?.value = nil }
    }

    private func select(_ preset: ParticleAttraction.Preset) {
        selection.value = preset
        effect.value = .init(preset: preset, center: .zero, pulseStart: GPUMotionClock.now())
    }

    @MainActor func replay() {
        effect.update {
            if $0.timing.speed == 0 { $0.setSpeed(1) }
            $0.pulseStart = GPUMotionClock.now()
        }
    }

    var body: some SwiftalView {
        if let demo = morph.value {
            demo
        } else {
            presetsPanel
        }
    }

    private var presetsPanel: some SwiftalView {
        let flow = effect.value
        let preset = selection.value
        let presets = ParticleAttraction.Preset.allCases
        let shapes = ParticleAttraction.Shape.allCases
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text("Particles").font(.init(size: 24, weight: .bold)).foregroundColor(.white)
                Text(preset.rawValue.uppercased()).font(.init(size: 12, weight: .bold, monospaced: true))
                    .foregroundColor(.cyan)
                Spacer()
                Button("글자 전환", action: openMorph)
                    .accessibility(label: "글자 전환", pressAction: openMorph)
                Button("Replay", action: replay)
                Button("Reset") { select(preset) }
                Button("Dashboard", action: close)
                    .accessibility(label: "Dashboard", pressAction: close)
            }
            SegmentedControl(options: presets.map { $0.rawValue.capitalized },
                             selectedIndex: presets.firstIndex(of: preset) ?? 0) { select(presets[$0]) }
            HStack(spacing: 24) {
                Canvas { frame, out in
                    Self.draw(frame, into: &out, flow: flow)
                }
                .accessibility(identifier: "particles.stage", label: preset.rawValue, role: .staticText)
                VStack(alignment: .leading, spacing: 9) {
                    control("Speed", flow.timing.speed, 0...4) { value in
                        effect.update { $0.setSpeed(value) }
                    }
                    control("Size", Double(flow.style.size), 0.25...4) { value in
                        effect.update { $0.style.size = Float(value) }
                    }
                    control("Density", Double(flow.style.density), 0.05...2) { value in
                        effect.update { $0.style.density = Float(value) }
                    }
                    control("Opacity", Double(flow.style.opacity), 0...1) { value in
                        effect.update { $0.style.opacity = Float(value) }
                    }
                    control("Wave", Double(flow.animation.waveAmplitude), 0...100) { value in
                        effect.update { $0.animation.waveAmplitude = Float(value) }
                    }
                    control("Scatter", Double(flow.animation.scatter), 0...120) { value in
                        effect.update { $0.animation.scatter = Float(value) }
                    }
                    Button("Shape   /   " + String(describing: flow.style.shape).capitalized) {
                        effect.update { value in
                            let i = shapes.firstIndex(of: value.style.shape) ?? 0
                            value.style.shape = shapes[(i + 1) % shapes.count]
                        }
                    }
                }.frame(width: 226)
            }
        }.padding(22)
    }

    private func control(_ name: String, _ value: Double, _ range: ClosedRange<Double>,
                         change: @escaping @MainActor @Sendable (Double) -> Void) -> some SwiftalView {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name).font(.init(size: 13, weight: .medium)).foregroundColor(.white)
                Spacer()
                Text(String(format: "%.2f", value))
                    .font(.init(size: 12, weight: .semibold, monospaced: true)).foregroundColor(.cyan)
            }
            Slider(value: value, in: range, step: range.upperBound > 4 ? 1 : 0.05, label: name, onChange: change)
                .frame(height: 24)
        }
    }

    private static func draw(_ frame: Rect2D, into out: inout PrimitiveEmitter, flow: ParticleAttraction) {
        let center = Point2D(x: frame.midX, y: frame.midY)
        let radius = min(frame.width, frame.height) * 0.45
        guard radius > 0 else { return }
        out.linearGradient(frame, startColor: .init(hex: 0x0E1420), endColor: .init(hex: 0x150E20),
                           angleRadians: 1.1, cornerRadius: 18)
        let tau = Float.pi * 2
        for band in 0..<28 {
            let t = Float(band) / 27
            let color = ColorRGBA(r: 0.23 + 0.76*t, g: 0.91 - 0.6*t, b: 1, a: 0.9)
            func point(_ index: Int) -> Point2D {
                let a = Float(index) * tau / 144
                let r = radius * (0.32 + 0.43*t + 0.18*cos(6*a + 4.7*t))
                return .init(x: center.x + r*cos(a), y: center.y + r*sin(a))
            }
            var last = point(0)
            for i in 1...144 {
                let next = point(i)
                out.line(from: last, to: next, color: color, width: 1.6, glow: 1)
                last = next
            }
        }
        out.circle(.init(x: center.x-7, y: center.y-7, width: 14, height: 14), fill: .white)
        var value = flow
        value.region = frame
        value.center = center
        out.attractParticles(value)
    }
}

extension ParticleDemo {
    private enum ExportError: Error { case missingSpeed, wrongSpeed, wrongPreset, failedToClose }

    /// Exercise the same controls as the live app, then capture a reproducible phase.
    @MainActor static func exportFrames(to directory: String, root: DemoRoot) async throws {
        let engine = SwiftalEngine(root: root, viewport: .init(width: 820, height: 540), scale: 1)
        let renderer = try MetalBackgroundRenderer()
        func tap(_ label: String) async throws -> RenderScene {
            let scene = await engine.buildScene()
            guard let node = scene.accessibilityNodes.first(where: { $0.label == label }),
                  engine.handleTap(at: .init(x: node.frame.midX, y: node.frame.midY)) else {
                throw NSError(domain: "ParticleDemo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing \(label)"])
            }
            return await engine.buildScene()
        }
        let initial = try await tap("Particles")
        guard let slider = initial.accessibilityNodes.first(where: { $0.label == "Speed" }) else {
            throw ExportError.missingSpeed
        }
        let point = Point2D(x: slider.frame.midX, y: slider.frame.midY)
        _ = engine.handlePointer(.init(phase: .began, location: point))
        _ = engine.handlePointer(.init(phase: .ended, location: point))
        guard await engine.buildScene().particleAttraction?.timing.speed == 2 else {
            throw ExportError.wrongSpeed
        }
        for preset in ParticleAttraction.Preset.allCases {
            let scene = try await tap(preset.rawValue.capitalized)
            guard let flow = scene.particleAttraction, let start = flow.pulseStart,
                  flow.region != nil else { throw ExportError.wrongPreset }
            var expected = ParticleAttraction(preset: preset, center: flow.center, pulseStart: start)
            expected.region = flow.region
            guard flow == expected else { throw ExportError.wrongPreset }
            let time = flow.playback == .burst ? 0.72 : flow.timing.absorption * 0.47
            let image = try await renderer.renderOffscreen(scene: scene, animationClock: start + time)
            try savePNG(image, to: directory + "/" + preset.rawValue + ".png")
        }
        guard try await tap("Dashboard").particleAttraction == nil else { throw ExportError.failedToClose }
    }
}
