import Foundation
import Swiftal

struct OrbitScene: SwiftalView {
    private struct Palette: Sendable {
        let name: String
        let primary, secondary: ColorRGBA
        let lobes: Float

        static let all = [
            Palette(name: "Tidal", primary: .init(hex: 0x57F4DC), secondary: .init(hex: 0x6487FF), lobes: 5),
            Palette(name: "Solar", primary: .init(hex: 0xFFC170), secondary: .init(hex: 0xFF5576), lobes: 7),
            Palette(name: "Iris", primary: .init(hex: 0xDEABFF), secondary: .init(hex: 0x9266FF), lobes: 3)
        ]
    }

    private struct Particles: Sendable {
        let preset: ParticleAttraction.Preset
        var flow: ParticleAttraction

        init(_ preset: ParticleAttraction.Preset, speed: Double = 1) {
            self.preset = preset
            flow = .init(preset: preset, center: .zero, pulseStart: GPUMotionClock.now())
            flow.timing.speed = speed
        }
    }

    private let particles = Signal<Particles?>(nil)
    private let index = Signal(0)
    private let rotor: Signal<GPURotor>
    let platform: String
    let scale: Float

    init(platform: String, scale: Float, reducedMotion: Bool) {
        self.platform = platform
        self.scale = scale
        rotor = Signal(reducedMotion ? GPURotor() : GPURotor().rebased(rate: 0.035))
    }

    var body: some SwiftalView {
        let current = index.value
        let palette = Palette.all[current]
        let motion = rotor.value
        let stage = particles.value
        VStack(spacing: 0) {
            HStack(spacing: 9 * scale) {
                Canvas { rect, out in
                    for i in 0..<4 {
                        let h = [11, 21, 16, 8][i]
                        out.roundedRect(.init(x: rect.x + Float(i) * 6 * scale, y: rect.midY - Float(h) * scale / 2,
                                              width: 4 * scale, height: Float(h) * scale), fill: palette.primary, cornerRadius: 2 * scale)
                    }
                }.frame(width: 22 * scale, height: 24 * scale)
                Text("Swiftal").font(.init(size: 20 * scale, weight: .bold)).foregroundColor(.white)
                Spacer()
                Text(platform + "  /  METAL").font(.init(size: 11 * scale, weight: .semibold, monospaced: true))
                    .foregroundColor(.init(hex: 0xADBBD3))
            }
            .frame(height: 42 * scale)
            Canvas { rect, out in
                drawOrbit(in: rect, into: &out, number: current + 1, palette: palette,
                          rotor: stage == nil ? motion : GPURotor(), stage: stage)
            }
            .accessibility(identifier: "orbit.art", label: stage?.preset.rawValue ?? palette.name,
                           value: stage.map { String($0.flow.timing.speed) + "×" } ?? (motion.isSpinning ? "Playing" : "Paused"),
                           role: .staticText)
            if let stage {
                HStack(spacing: 8 * scale) {
                    control("Back", id: "particles.back", tint: nil) { particles.value = nil }
                    control("Replay", id: "particles.replay", tint: nil) {
                        particles.value = Particles(stage.preset, speed: stage.flow.timing.speed)
                    }
                    control(String(stage.flow.timing.speed) + "×", id: "particles.speed", tint: nil) {
                        let rate = stage.flow.timing.speed
                        particles.update { $0?.flow.setSpeed(rate == 2 ? 0.5 : rate * 2) }
                    }
                    control("Next", id: "particles.next", tint: palette.primary) {
                        let all = ParticleAttraction.Preset.allCases
                        let i = all.firstIndex(of: stage.preset) ?? 0
                        particles.value = Particles(all[(i + 1) % all.count], speed: stage.flow.timing.speed)
                    }
                }.frame(height: 54 * scale, maxWidth: 480 * scale)
            } else {
                HStack(spacing: 8 * scale) {
                    control(motion.isSpinning ? "Pause" : "Play", id: "orbit.motion", tint: nil) {
                        rotor.update { $0 = $0.isSpinning ? $0.frozen() : $0.rebased(rate: 0.035) }
                    }
                    control("Next orbit", id: "orbit.next", tint: palette.primary) {
                        index.update { $0 = ($0 + 1) % Palette.all.count }
                    }
                    control("Particles", id: "orbit.particles", tint: nil) {
                        particles.value = Particles(.vortex)
                    }
                }.frame(height: 54 * scale, maxWidth: 480 * scale)
            }
        }
        .padding(horizontal: 18 * scale, vertical: 14 * scale)
    }

    private func control(_ title: String, id: String, tint: ColorRGBA?,
                         action: @escaping @MainActor @Sendable () -> Void) -> some SwiftalView {
        Button(action: action) {
            Text(title)
                .font(.init(size: 16 * scale, weight: .semibold))
                .foregroundColor(tint == nil ? .white : .init(hex: 0x080F21))
                .frame(height: 52 * scale, maxWidth: .infinity)
                .background(tint ?? .init(hex: 0x1D253A), cornerRadius: 26 * scale)
        }
        .focusable(id: id, action: action)
        .accessibility(identifier: id, label: title)
    }

    private func drawOrbit(in frame: Rect2D, into out: inout PrimitiveEmitter, number: Int, palette: Palette,
                           rotor: GPURotor, stage: Particles?) {
        let s = scale
        let titleHeight = min(frame.height * 0.30, 100 * s)
        let diameter = min(frame.width, frame.height - titleHeight)
        guard diameter > 0 else { return }
        let center = Point2D(x: frame.midX, y: frame.midY - titleHeight / 2)
        let radius = diameter * 0.46
        let tau = 2 * Float.pi
        func ring(_ r: Float) -> Rect2D {
            .init(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
        }
        for pct: Float in [0.25, 0.5, 0.75, 1] {
            out.circle(ring(pct * radius), fill: .white.opacity(0.10), ringWidth: s)
        }
        for i in 0..<96 {
            let a = Float(i) * tau / 96
            let length: Float = i.isMultiple(of: 8) ? 0.045 : 0.015
            func tick(_ d: Float) -> Point2D {
                .init(x: center.x + cos(a) * radius * d, y: center.y + sin(a) * radius * d)
            }
            out.line(from: tick(1.01), to: tick(1.01 + length), color: .white.opacity(0.35), width: s, glow: 0)
        }
        out.rotating(about: center, rotor: rotor) { brush in
            // Each strand is laid out once. The vertex shader rotates all segments together.
            for band in 0..<18 {
                let t = Float(band) / 17
                let v = palette.primary.simd * (1 - t) + palette.secondary.simd * t
                let ink = ColorRGBA(r: v.x, g: v.y, b: v.z, a: 0.86)
                func point(_ n: Int) -> Point2D {
                    let a = Float(n) * tau / 180
                    let r = radius * (0.53 + 0.12 * t + 0.265 * cos(a * palette.lobes + 2.7 * t))
                    return .init(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
                }
                var last = point(0)
                for n in 1...180 {
                    let next = point(n)
                    brush.line(from: last, to: next, color: ink, width: 1.15 * s, glow: 1.25 * s)
                    last = next
                }
            }
        }
        out.circle(ring(radius * 0.082), fill: palette.primary)
        out.circle(ring(radius * 0.13), fill: palette.primary.opacity(0.45), ringWidth: s)
        if var flow = stage?.flow {
            flow.center = center
            flow.protectedRadius = radius * 0.1
            flow.region = .init(x: frame.x, y: frame.y, width: frame.width, height: frame.height - titleHeight)
            out.attractParticles(flow)
        }
        let heading = min(38 * s, titleHeight * 0.48)
        out.text(stage?.preset.rawValue.capitalized ?? palette.name, frame: .init(x: frame.x, y: frame.maxY - titleHeight, width: frame.width,
                                            height: heading * 1.25),
                 font: .init(size: heading, weight: .bold, design: .rounded), color: .white, alignment: .center)
        let subtitle = stage != nil ? "PARTICLES" : "ORBIT  0\(number)   /   03"
        out.text(subtitle, frame: .init(x: frame.x, y: frame.maxY - titleHeight + heading * 1.36,
                                        width: frame.width, height: heading * 0.55),
                 font: .init(size: min(12 * s, heading * 0.42), weight: .medium, monospaced: true, tracking: 1.8),
                 color: palette.primary, alignment: .center)
    }
}
