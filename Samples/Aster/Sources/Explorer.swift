import Foundation
import Swiftal

let ink = ColorRGBA(hex: 0x090C15)
let panel = ColorRGBA(hex: 0x121826)
let muted = ColorRGBA(hex: 0xA5AFC5)
let edge = ColorRGBA(hex: 0x303749)
let accent = ColorRGBA(hex: 0xB7B0FF)

func label(_ value: String, _ size: Float = 15, _ color: ColorRGBA = .white,
           _ weight: FontWeight = .regular, mono: Bool = false) -> some SwiftalView {
    Text(value).font(FontSpec(size: size, weight: weight, monospaced: mono))
        .foregroundColor(color).lineLimit(1)
}

extension SwiftalView {
    func control(_ model: Observatory, _ id: String, title: String? = nil,
                 action: @escaping @Sendable () -> Void) -> some SwiftalView {
        self.background(.white.opacity(model.hover.value == id ? 0.09 : 0), cornerRadius: 10)
            .onHover { inside in
                if inside { model.hover.value = id }
                else if model.hover.peek() == id { model.hover.value = "" }
            }
            .onTap(action).focusable(id: id, action: action)
            .accessibility(identifier: id, label: title ?? id)
    }
}

func actionButton(_ title: String, _ model: Observatory, primary: Bool = false, id: String? = nil,
                  action: @escaping @Sendable () -> Void) -> some SwiftalView {
    let compact = model.compact
    return label(title, compact ? 14 : 15, primary ? ink : .white, .bold)
        .padding(horizontal: compact ? 14 : 22, vertical: 13)
        .frame(minHeight: 44)
        .background(primary ? accent : panel, cornerRadius: 10)
        .border(primary ? accent : edge, cornerRadius: 10)
        .control(model, id ?? title, title: title, action: action)
}

func stat(_ title: String, _ value: String, compact: Bool = false) -> some SwiftalView {
    VStack(alignment: .leading, spacing: 5) {
        label(title, 13, muted)
        label(value, compact ? 15 : 19, .white, .semibold)
    }
}

struct Aster: SwiftalView {
    let model: Observatory

    private func tabs(compact: Bool) -> some SwiftalView {
        ForEach(Page.allCases, id: \.self) { tab in
            let active = model.page.value == tab
            VStack(spacing: 0) {
                label(tab.rawValue, compact ? 13 : 16, active ? .white : muted, active ? .bold : .medium)
                    .frame(width: compact ? nil : 120, height: 46, maxWidth: compact ? .infinity : nil)
                RoundedRect(cornerRadius: 1, fill: active ? accent : .clear).frame(width: 60, height: 3)
            }.control(model, tab.rawValue) { model.page.value = tab }
        }
    }

    private var header: some SwiftalView {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Canvas { r, e in
                    e.circle(Rect2D(x: r.midX-10, y: r.midY-10, width: 20, height: 20), fill: accent)
                    for i in 0..<48 {
                        func pt(_ j: Int) -> Point2D {
                            let a = Float(j) * .pi / 24
                            return Point2D(x: r.midX + 17*cos(a) + 3*sin(a), y: r.midY - 9*cos(a) + 7*sin(a))
                        }
                        e.line(from: pt(i), to: pt(i+1), color: .white, width: 1.8)
                    }
                }.frame(width: 38, height: 32)
                label("Aster", 27, .white, .bold)
            }.frame(width: 174, alignment: .leading)
            Spacer()
            tabs(compact: false)
            Spacer()
            HStack(spacing: 9) {
                Circle(fill: .init(hex: 0x67E1C1)).frame(width: 7, height: 7)
                label("시뮬레이션", 14, muted)
            }.frame(width: 174, alignment: .trailing)
        }.padding(horizontal: 42).frame(maxWidth: .infinity, minHeight: 76)
    }

    @ViewBuilder private var content: some SwiftalView {
        let i = model.index.value
        let planet = Planet.all[i]
        switch model.page.value {
        case .explore: Explorer(model: model, index: i, planet: planet)
        case .map: OrbitMap(model: model, index: i, planet: planet)
        case .data: Analysis(model: model, index: i)
        case .log: Journal(model: model)
        }
    }

    var body: some SwiftalView {
        let compact = model.compact
        VStack(spacing: 0) {
            if compact { HStack(spacing: 0) { tabs(compact: true) } }
            else { header }
            RoundedRect(cornerRadius: 0, fill: edge).frame(height: 1)
            if compact {
                ScrollView(.vertical, id: "compact-\(model.page.value.rawValue)") {
                    content.frame(maxWidth: 680).frame(maxWidth: .infinity)
                }
            } else {
                content
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct Explorer: SwiftalView {
    let model: Observatory
    let index: Int
    let planet: Planet

    private var details: some SwiftalView {
        let compact = model.compact
        let saved = model.saved.value.contains(index)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                RoundedRect(cornerRadius: 1, fill: planet.tint).frame(width: 32, height: 2)
                label("ASTER  /  0\(index+1)", 15, planet.tint, .bold, mono: true)
                label(planet.type, 15, planet.tint, .semibold)
            }
            Text(planet.name).font(FontSpec(family: "Georgia", size: compact ? 43 : 76))
                .foregroundColor(.white).padding(vertical: 10)
            VStack(alignment: .leading, spacing: 6) {
                Text(planet.summary)
                Text(planet.detail)
            }
            .font(FontSpec(size: compact ? 14 : 17)).foregroundColor(.text)
            HStack(spacing: compact ? 20 : 34) {
                stat("지름", "\(planet.diameter.formatted()) km", compact: compact)
                stat("공전 주기", "\(planet.days.formatted()) 일", compact: compact)
                stat("위성", "\(planet.moons) 개", compact: compact)
            }.padding(vertical: compact ? 18 : 32)
            HStack(spacing: 12) {
                actionButton("궤도 보기   →", model, primary: true) { model.page.value = .map }
                actionButton(saved ? "✓  기록됨" : "＋  관측 기록", model) { model.bookmark(index) }
            }
        }.padding(horizontal: compact ? 18 : 60)
    }

    private func arrow(_ delta: Int) -> some SwiftalView {
        Canvas { r, e in
            let dx = Float(delta) * 3
            let a = Point2D(x: r.midX + dx, y: r.midY)
            for y in [-6, 6] {
                e.line(from: a, to: Point2D(x: r.midX - dx, y: r.midY + Float(y)), color: .white, width: 2)
            }
        }.frame(width: 44, height: 44).border(edge, cornerRadius: 10)
            .control(model, "step\(delta)", title: delta < 0 ? "이전 행성" : "다음 행성") { model.select(index + delta) }
    }

    private var catalog: some SwiftalView {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                label("행성 목록", 19, .white, .bold)
                label("05", 15, muted, .medium, mono: true)
                Spacer()
                arrow(-1)
                arrow(1)
            }
            HStack(spacing: 13) {
                ForEach(0..<Planet.all.count) { i in
                    let p = Planet.all[i]
                    HStack(spacing: 10) {
                        Portrait(id: "preview\(i)", planet: p).frame(width: 78, height: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            label(p.name, 18, .white, .semibold)
                            label(p.type, 13, muted)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 96)
                    .background(i == index ? p.tint.opacity(0.09) : .white.opacity(0.035), cornerRadius: 14)
                    .border(i == index ? p.tint : edge, width: i == index ? 1.6 : 1, cornerRadius: 14)
                    .control(model, p.name) { model.select(i) }
                }
            }
        }.padding(.init(top: 22, leading: 42, bottom: 32, trailing: 42))
    }

    private var compactCatalog: some SwiftalView {
        HStack(spacing: 4) {
            ForEach(0..<Planet.all.count) { i in
                let p = Planet.all[i]
                VStack(spacing: 5) {
                    Portrait(id: "preview\(i)", planet: p).frame(height: 43)
                    label(p.name, 12, .text, .semibold)
                }.padding(vertical: 8).frame(maxWidth: .infinity)
                    .border(i == index ? p.tint : edge, cornerRadius: 10)
                    .control(model, p.name) { model.select(i) }
            }
        }.padding(horizontal: 8)
    }

    var body: some SwiftalView {
        if model.compact {
            VStack(alignment: .leading, spacing: 16) {
                Portrait(id: "featured", planet: planet, heroCenter: 0.5)
                    .frame(height: min(340, model.viewport.width * 0.62))
                compactCatalog
                details.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.init(top: 0, leading: 0, bottom: 24, trailing: 0))
        } else {
            VStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    Portrait(id: "featured", planet: planet, heroCenter: 0.70)
                    details
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                RoundedRect(cornerRadius: 0, fill: edge).frame(height: 1)
                catalog
            }
        }
    }
}
