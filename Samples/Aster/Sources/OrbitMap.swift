import Foundation
import Swiftal

struct OrbitMap: SwiftalView {
    let model: Observatory
    let index: Int
    let planet: Planet

    private func diagram(_ day: Double) -> some SwiftalView {
        Canvas { r, e in
            let scale = max(0, min(r.width / 2.36, r.height / 1.77))
            let small = r.width < 480
            let center = Point2D(x: r.midX, y: r.midY)
            func disc(_ p: Point2D, _ radius: Float) -> Rect2D {
                Rect2D(x: p.x-radius, y: p.y-radius, width: radius*2, height: radius*2)
            }
            for i in 0..<180 {
                let x = r.x + r.width * Float(i*73 % 181)/181
                let y = r.y + r.height * Float(i*i*29 % 191)/191
                e.roundedRect(Rect2D(x: x, y: y, width: 1.5, height: 1.5), fill: muted.opacity(0.4))
            }
            let sun: Float = small ? 10 : 18
            for i in 1...16 {
                e.circle(disc(center, sun * (1 + Float(i*i)*0.012)), fill: ColorRGBA(hex: 0xFFAA40, alpha: 0.042))
            }
            e.circle(disc(center, sun), fill: .init(hex: 0xFFCD75))
            e.circle(disc(center, sun*0.78), fill: .init(hex: 0xFFF1C0))
            for (i, p) in Planet.all.enumerated() {
                let selected = i == index
                let a = scale * (0.24 + Float(i) * 0.18)
                let angle = Float(day.truncatingRemainder(dividingBy: Double(p.days))) * 2 * .pi / Float(p.days) + Float(i)*2.38
                func at(_ t: Float) -> Point2D {
                    Point2D(x: center.x + a*cos(t), y: center.y + a*(0.69*sin(t)-0.15*cos(t)))
                }
                for j in 0..<128 {
                    let t = Float(j) / 128
                    let color = selected ? p.tint.opacity(1 - 0.82*t) : edge
                    e.line(from: at(angle-t*2 * .pi), to: at(angle-(t+1/128)*2 * .pi),
                           color: color, width: selected ? 2 : 1.2, glow: 0)
                }
                let pos = at(angle)
                let radius: Float = (5 + Float(p.diameter).squareRoot()/48) * (small ? 0.66 : 1)
                if selected {
                    e.circle(disc(pos, radius+8), fill: p.tint.opacity(0.75), ringWidth: 1.5)
                }
                e.circle(disc(pos, radius), fill: p.tint)
                e.circle(disc(Point2D(x: pos.x-radius/3, y: pos.y-radius/3), radius*0.47), fill: .white.opacity(0.28))
                if selected || !small {
                    let tx = min(r.maxX-88, max(r.x, pos.x-44))
                    let ty = min(r.maxY-24, pos.y+radius+11)
                    e.text(p.name, frame: Rect2D(x: tx, y: ty, width: 88, height: 24),
                           font: FontSpec(size: 14, weight: .semibold), color: selected ? p.tint : .text, alignment: .center)
                }
            }
        }
    }

    private var inspector: some SwiftalView {
        let compact = model.compact
        return VStack(alignment: .leading, spacing: compact ? 9 : 14) {
            label("관측 대상", 20, .white, .bold)
            ForEach(0..<Planet.all.count) { i in
                let p = Planet.all[i]
                HStack(spacing: 14) {
                    Circle(fill: p.tint).frame(width: 12, height: 12)
                    label(p.name, 17, .white, .semibold)
                    Spacer()
                    label("\(p.distance) AU", 14, muted, mono: true)
                }.padding(15)
                    .background(index == i ? p.tint.opacity(0.09) : panel, cornerRadius: 10)
                    .border(index == i ? p.tint : edge, cornerRadius: 10)
                    .control(model, p.name) { model.select(i) }
            }
            if !compact { Spacer() }
            HStack(spacing: 32) {
                stat("공전 주기", "\(planet.days.formatted()) 일")
                stat("중심별 거리", "\(planet.distance) AU")
            }
            actionButton("행성 탐색으로   →", model, primary: true) { model.page.value = .explore }
        }.padding(compact ? 16 : 26)
            .frame(width: compact ? nil : 332, maxHeight: compact ? nil : .infinity)
            .background(panel, cornerRadius: 18).border(edge, cornerRadius: 18)
    }

    private var playback: some SwiftalView {
        let playing = model.playing.value
        return HStack(spacing: 12) {
            actionButton(playing ? "일시 정지" : "재생", model, primary: true) { model.playing.value.toggle() }
            actionButton("처음으로", model) { model.day.value = 0 }
        }
    }

    private var speedControls: some SwiftalView {
        HStack(spacing: 10) {
            ForEach([1, 5, 20], id: \.self) { speed in
                let selected = speed == model.speed.value
                label("\(speed)×", 15, selected ? ink : muted, .semibold)
                    .frame(width: 55, height: 44)
                    .background(selected ? accent : panel, cornerRadius: 9)
                    .control(model, "speed\(speed)", title: "\(speed)배속") { model.speed.value = speed }
            }
        }
    }

    private var timeline: some SwiftalView {
        let compact = model.compact
        let day = model.day.value
        return VStack(spacing: 14) {
            HStack {
                label("궤도 지도", compact ? 21 : 26, .white, .bold)
                Spacer()
                label("DAY  \(Int(day))", 17, accent, .semibold, mono: true)
            }
            diagram(day).frame(height: compact ? min(460, model.viewport.width * 0.75) : nil)
            if compact {
                playback
                speedControls
            } else {
                HStack { playback; Spacer(); speedControls }
            }
            Text("궤도 간격과 행성 크기는 보기 쉽게 조정했습니다.").font(FontSpec(size: 13)).foregroundColor(muted)
        }.padding(compact ? 12 : 24).border(edge, cornerRadius: 18)
    }

    var body: some SwiftalView {
        if model.compact {
            VStack(spacing: 16) { timeline; inspector }.padding(12)
        } else {
            HStack(spacing: 22) { timeline; inspector }.padding(horizontal: 42, vertical: 32)
        }
    }
}
