import Foundation
import Swiftal

struct Analysis: SwiftalView {
    let model: Observatory
    let index: Int
    private let measures = ["지름 (km)", "공전 주기 (일)", "위성 수 (개)"]

    private func value(_ i: Int, _ measure: Int) -> Int {
        let p = Planet.all[i]
        return [p.diameter, p.days, p.moons][measure]
    }

    private func chart(_ measure: Int) -> some SwiftalView {
        let maximum = Planet.all.indices.map { value($0, measure) }.max() ?? 1
        let compact = model.compact
        return HStack(spacing: compact ? 2 : 18) {
            ForEach(0..<Planet.all.count) { i in
                let p = Planet.all[i]
                let number = value(i, measure)
                VStack(spacing: 9) {
                    Canvas { r, e in
                        let height = max(0, r.height-32) * Float(number) / Float(maximum)
                        let width = r.width*0.58
                        let bar = Rect2D(x: r.midX-width/2, y: r.maxY-height, width: width, height: height)
                        e.roundedRect(bar, fill: p.tint.opacity(i == index ? 1 : 0.58), cornerRadius: 6)
                        e.text(number.formatted(), frame: Rect2D(x: r.x, y: bar.y-29, width: r.width, height: 27),
                               font: FontSpec(size: compact ? 11 : 16, weight: .bold), color: p.tint, alignment: .center)
                    }
                    label(p.name, compact ? 12 : 15, i == index ? .white : muted, .semibold)
                }.padding(compact ? 0 : 5).control(model, p.name) { model.select(i) }
            }
        }
    }

    private func tableRow(_ i: Int) -> some SwiftalView {
        let p = Planet.all[i]
        let compact = model.compact
        let metric = model.metric.value
        return HStack(spacing: 8) {
            Circle(fill: p.tint).frame(width: 10, height: 10)
            label(p.name, 16, .white, .semibold).frame(maxWidth: .infinity, alignment: .leading)
            if compact {
                label(value(i, metric).formatted(), 16, p.tint, mono: true)
            } else {
                label(p.type, 14, muted).frame(maxWidth: .infinity)
                ForEach(0..<measures.count) { j in
                    label(value(i, j).formatted(), 16, metric == j ? p.tint : .text, mono: true)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }.padding(horizontal: 20, vertical: 11)
            .background(i == index ? p.tint.opacity(0.10) : .clear, cornerRadius: 8)
            .control(model, "row\(i)", title: "\(p.name) \(measures[metric]) \(value(i, metric))") { model.select(i) }
    }

    private var filters: some SwiftalView {
        let compact = model.compact
        return HStack(spacing: 6) {
            ForEach(0..<measures.count) { j in
                let selected = j == model.metric.value
                label(measures[j], compact ? 13 : 15, selected ? ink : muted, .semibold)
                    .padding(horizontal: compact ? 8 : 17, vertical: 11)
                    .frame(minHeight: 44)
                    .background(selected ? accent : panel, cornerRadius: 9)
                    .control(model, measures[j]) { model.metric.value = j }
            }
        }
    }

    private var open: some SwiftalView {
        actionButton("행성 살펴보기", model) { model.page.value = .explore }
    }

    private var desktop: some SwiftalView {
        let m = model.metric.value
        return VStack(alignment: .leading, spacing: 22) {
            HStack {
                label("행성 비교", 26, .white, .bold)
                Spacer()
                filters
            }
            HStack(spacing: 20) {
                chart(m).padding(20).background(panel, cornerRadius: 16)
                VStack(spacing: 10) {
                    Portrait(id: "analysis", planet: Planet.all[index])
                    label(Planet.all[index].name, 23, .white, .semibold)
                    label("\(measures[m])    \(value(index, m).formatted())", 16, Planet.all[index].tint)
                    open
                }.padding(18).frame(width: 295, maxHeight: .infinity)
                    .border(edge, cornerRadius: 16)
            }
            VStack(spacing: 2) {
                HStack(spacing: 8) {
                    Spacer().frame(width: 10)
                    label("행성", 14, muted).frame(maxWidth: .infinity, alignment: .leading)
                    label("유형", 14, muted).frame(maxWidth: .infinity)
                    ForEach(measures, id: \.self) { title in
                        label(title, 14, muted).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }.padding(horizontal: 20, vertical: 10)
                ForEach(0..<Planet.all.count) { i in tableRow(i) }
            }.padding(10).background(panel, cornerRadius: 16)
        }.padding(horizontal: 42, vertical: 30)
    }

    var body: some SwiftalView {
        if model.compact {
            VStack(spacing: 14) {
                label("행성 비교", 22, .white, .bold)
                filters
                chart(model.metric.value).frame(height: 195).padding(6).background(panel, cornerRadius: 12)
                HStack {
                    Portrait(id: "analysis", planet: Planet.all[index]).frame(width: 70, height: 56)
                    label(Planet.all[index].name, 17, .white, .bold)
                    Spacer()
                    open
                }
                VStack(spacing: 3) {
                    ForEach(0..<Planet.all.count) { i in tableRow(i) }
                }.background(panel, cornerRadius: 12)
            }.padding(horizontal: 12, vertical: 18)
        } else {
            desktop
        }
    }
}

struct Journal: SwiftalView {
    let model: Observatory

    private func entry(_ i: Int) -> some SwiftalView {
        let p = Planet.all[i]
        let compact = model.compact
        let info = HStack(spacing: compact ? 12 : 24) {
            Portrait(id: "saved\(i)", planet: p).frame(width: compact ? 80 : 144, height: compact ? 70 : 104)
            VStack(alignment: .leading, spacing: 7) {
                label("ASTER  /  0\(i+1)     \(p.type)", compact ? 12 : 14, p.tint, .semibold)
                label(p.name, compact ? 20 : 25, .white, .bold)
                if !compact { label(p.summary, 15, muted) }
            }
        }
        let actions = HStack(spacing: 14) {
            Spacer()
            actionButton("열기   →", model, primary: true, id: "open\(i)") {
                model.select(i)
                model.page.value = .explore
            }
            actionButton("기록 삭제", model, id: "delete\(i)") { model.bookmark(i) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            if compact {
                info
                Text(p.summary).font(FontSpec(size: 14)).foregroundColor(muted)
                actions
            } else {
                HStack { info; actions }
            }
        }.padding(compact ? 14 : 20).border(edge, cornerRadius: 14)
    }

    var body: some SwiftalView {
        let ids = model.saved.value
        let compact = model.compact
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                label("관측 기록", compact ? 20 : 27, .white, .bold)
                label("\(ids.count)", 21, accent, .bold)
                Spacer()
                actionButton("＋   행성 탐색", model) { model.page.value = .explore }
            }
            Text("행성 탐색에서 관측할 행성을 추가하세요. 기록은 앱을 닫을 때까지 유지됩니다.")
                .font(FontSpec(size: 15)).foregroundColor(muted)
            if ids.isEmpty {
                label("저장한 관측 기록이 없습니다.", 19, .text).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if compact {
                ForEach(ids, id: \.self) { i in entry(i) }
            } else {
                ScrollView(.vertical, id: "journal") {
                    VStack(spacing: 16) {
                        ForEach(ids, id: \.self) { i in entry(i) }
                    }
                }
            }
        }.padding(horizontal: compact ? 14 : 54, vertical: compact ? 20 : 36)
    }
}
