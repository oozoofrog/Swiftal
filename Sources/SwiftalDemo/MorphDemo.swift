import Foundation
import Swiftal

struct MorphDemo: SwiftalView {
    private let effect: Signal<ParticleMorph>
    private let title: String
    let close: @MainActor @Sendable () -> Void

    init(start: Double = GPUMotionClock.now(), close: @escaping @MainActor @Sendable () -> Void) {
        let args = CommandLine.arguments
        let labels: (String, String)
        if let index = args.firstIndex(of: "--morph"), index + 2 < args.count,
           !args[index + 1].hasPrefix("--"), !args[index + 2].hasPrefix("--") {
            labels = (args[index + 1], args[index + 2])
        } else {
            labels = ("은하수", "銀河水")
        }
        title = labels.0 + "  ↔  " + labels.1
        let font = FontSpec(size: 144, weight: .semibold)
        let source = ParticleCloud(text: labels.0, font: font, spacing: 1.7)
        let target = ParticleCloud(text: labels.1, font: font, spacing: 1.7)
        effect = Signal(ParticleMorph(from: source, to: target, startTime: start))
        self.close = close
    }

    @MainActor func replay() {
        effect.update {
            if $0.speed == 0 { $0.setSpeed(1) }
            $0.restart()
        }
    }

    @MainActor private func change(_ edit: (inout ParticleMorph.Style) -> Void) {
        effect.update {
            var style = $0.style
            edit(&style)
            $0.transition(to: style)
        }
    }

    private func choices(_ label: String, _ names: [String], _ selected: Int,
                         select: @escaping @MainActor @Sendable (Int) -> Void) -> some SwiftalView {
        HStack(spacing: 12) {
            Text(label).font(.init(size: 14, weight: .semibold)).foregroundColor(.muted)
            SegmentedControl(options: names, selectedIndex: selected, onSelect: select)
        }
    }

    var body: some SwiftalView {
        let value = effect.value
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("글자 입자 전환").font(.init(size: 22, weight: .bold)).foregroundColor(.white)
                Text(title).font(.init(size: 15, weight: .medium)).foregroundColor(.cyan)
                Spacer()
                Button("다시 재생", action: replay)
                    .accessibility(label: "다시 재생", pressAction: replay)
                Button("Particles", action: close)
                    .accessibility(label: "Particles", pressAction: close)
            }
            Canvas { frame, out in
                out.linearGradient(frame, startColor: .init(hex: 0x091729), endColor: .init(hex: 0x171125),
                                   angleRadians: 0.6, cornerRadius: 14)
                out.particleMorph(value, in: frame)
            }
            .accessibility(identifier: "particles.morph", label: title + " 왕복 전환", role: .staticText)
            HStack(spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    choices("분리", ["획 따라", "폭발", "바람"], value.style.split.rawValue) { i in
                        change { $0.split = ParticleMorph.Split.allCases[i] }
                    }
                    choices("이동", ["회전", "소용돌이 흡수", "파도", "자유 비행"], value.style.motion.rawValue) { i in
                        change { $0.motion = ParticleMorph.Motion.allCases[i] }
                    }
                    choices("집합", ["획 완성", "동시 정착", "탄성 수렴"], value.style.gather.rawValue) { i in
                        change { $0.gather = ParticleMorph.Gather.allCases[i] }
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(format: "재생 속도    %.2f×", value.speed)).foregroundColor(.white)
                    Slider(value: value.speed, in: 0...3, step: 0.05, label: "재생 속도") { speed in
                        effect.update { $0.setSpeed(speed) }
                    }.frame(height: 22)
                    Text(String(format: "퍼짐    %.2f", value.spread)).foregroundColor(.white)
                    Slider(value: Double(value.spread), in: 0.1...1.3, step: 0.05, label: "퍼짐") { spread in
                        effect.update { $0.spread = Float(spread) }
                    }.frame(height: 22)
                }.frame(width: 212)
            }
        }.padding(22)
    }
}
