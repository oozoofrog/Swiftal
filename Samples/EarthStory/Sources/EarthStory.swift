import Foundation
import Swiftal

let ink = ColorRGBA(hex: 0x060F1D)
let panel = ColorRGBA(hex: 0x101F32)
let edge = ColorRGBA(hex: 0x273E54)
let muted = ColorRGBA(hex: 0xA7BCD2)
let mint = ColorRGBA(hex: 0x64E3D1)
let honey = ColorRGBA(hex: 0xFFC572)
private let paper = ColorRGBA(hex: 0xE1EDF6)
private let faded = ColorRGBA(hex: 0x7890AB)
private let soft = ColorRGBA(hex: 0x172E43)

private func readingFont(size: Float, weight: FontWeight = .regular, monospaced: Bool = false) -> FontSpec {
    #if os(Windows)
    let family: String? = monospaced ? nil : "Malgun Gothic"
    #else
    let family: String? = nil
    #endif
    return FontSpec(family: family, size: size, weight: weight, monospaced: monospaced)
}

private func label(_ value: String, _ size: Float = 15, _ color: ColorRGBA = .white,
                   _ weight: FontWeight = .regular, mono: Bool = false) -> some SwiftalView {
    Text(value).font(readingFont(size: size, weight: weight, monospaced: mono))
        .foregroundColor(color).lineLimit(1)
}

private func number(_ i: Int) -> String { i < 10 ? "0\(i)" : String(i) }

private extension SwiftalView {
    func control(_ model: Expedition, _ id: String, _ name: String, selected: Bool = false,
                 _ action: @escaping @Sendable (inout Journey) -> Void) -> some SwiftalView {
        let perform: @Sendable () -> Void = { model.state.update(action) }
        return self.background(.white.opacity(model.hover.value == id ? 0.10 : 0), cornerRadius: 10)
            .onHover { inside in
                if inside { model.hover.value = id }
                else if model.hover.peek() == id { model.hover.value = "" }
            }
            .cursor(.pointingHand)
            .onTap(perform).focusable(id: id, action: perform)
            .accessibility(identifier: id, label: name, isSelected: selected, pressAction: perform)
    }
}

struct EarthStory: SwiftalView {
    let model: Expedition

    var body: some SwiftalView {
        let size = model.viewport
        let state = model.state.value
        let narrow = size.width < 980
        let chapter = Chapter(model: model, state: state, compact: narrow)
        let bar = Navigation(model: model, state: state, compact: narrow)
        let height = max(516, size.height - 76 - 152 - 36)
        VStack(spacing: 0) {
            Masthead(model: model, state: state, compact: narrow)
            RoundedRect(cornerRadius: 0, fill: edge).frame(height: 1)
            if narrow {
                ScrollView(.vertical, id: state.listEra == nil ? "journey" : "contents") {
                    VStack(spacing: 15) {
                        if state.listEra == nil {
                            Atlas(model: model, state: state, compact: true)
                                .frame(height: model.atlasHeight)
                        }
                        chapter
                        bar.chapters
                    }
                    .padding(horizontal: 12, vertical: 14)
                    .frame(maxWidth: 660).frame(maxWidth: .infinity)
                }
                bar
            } else {
                if size.height < 780 {
                    ScrollView(.vertical, id: "short-window") {
                        stage(chapter, state, height: height)
                    }
                } else {
                    stage(chapter, state, height: height)
                }
                bar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func stage(_ chapter: Chapter, _ state: Journey, height: Float) -> some SwiftalView {
        let w = model.viewport.width
        let cardWidth = max(416, min(545, w * 0.385))
        return HStack(spacing: 24) {
            Atlas(model: model, state: state, compact: false)
                .frame(height: height, maxWidth: .infinity)
            chapter.frame(width: cardWidth, height: min(height, 682))
        }
        .padding(horizontal: 32, vertical: 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Masthead: SwiftalView {
    let model: Expedition
    let state: Journey
    let compact: Bool

    private var brand: some SwiftalView {
        HStack(spacing: compact ? 6 : 12) {
            Canvas { r, e in
                let x = r.midX, y = r.midY, radius = r.height * 0.38
                e.dot(x,y,radius,mint,ring: 2)
                e.stroke(x-radius, y, x+radius, y, mint, 1.6)
                for i in 0..<44 {
                    let a = Float(i) * .pi / 22
                    let b = Float(i+1) * .pi / 22
                    e.stroke(x+radius*0.48*cos(a),y+radius*sin(a),
                             x+radius*0.48*cos(b),y+radius*sin(b),mint,1.25)
                }
                e.dot(x+radius*0.78,y-radius*0.77,5.5,ink)
                e.dot(x+radius*0.78,y-radius*0.77,3.4,honey)
            }.frame(width: compact ? 27 : 40, height: compact ? 30 : 42)
            label("지구 연대기", compact ? 19 : 26, .white, .bold)
        }
    }

    var body: some SwiftalView {
        let open = state.listEra != nil
        let title = open ? "이야기" : "사건 목록"
        let tiny = model.viewport.width < 365
        HStack(spacing: tiny ? 3 : (compact ? 6 : 18)) {
            brand
            if !compact {
                RoundedRect(cornerRadius: 1, fill: edge).frame(width: 1, height: 21)
                label("45억 4천만 년 전부터  2026년 12월 29일까지", 14, muted, .medium)
            }
            Spacer()
            HStack(spacing: 5) {
                Canvas { r, e in e.star(r.midX, r.midY, 8, honey) }.frame(width: 20, height: 20)
                if !compact { label("모은 별", 14, paper, .medium) }
                label(tiny ? "\(state.solved.count)" : "\(state.solved.count) / 48", compact ? 13 : 15, honey, .bold)
            }
            HStack(spacing: 7) {
                Canvas { r, e in
                    e.roundedRect(r, fill: .clear, cornerRadius: 4, border: mint, borderWidth: 1.7)
                    for v in [-4,4] {
                        e.dot(r.midX+Float(v),r.midY-4,1.4,mint)
                        e.dot(r.midX+Float(v),r.midY+4,1.4,mint)
                    }
                    e.dot(r.midX,r.midY,1.4,mint)
                }.frame(width: 18, height: 18)
                if !compact { label("무작위", 14, mint, .semibold) }
            }.frame(width: tiny ? 32 : (compact ? 38 : 96), height: 40)
                .control(model, "random", "무작위 사건") { $0.surprise() }
            HStack(spacing: 8) {
                if !compact {
                    Canvas { r, e in
                        for offset in [-5,0,5] {
                            let y = r.midY + Float(offset)
                            e.stroke(r.x, y, r.maxX, y, paper, 1.7)
                        }
                    }.frame(width: 16, height: 20)
                }
                label(title, compact ? 13 : 14, .white, .semibold)
            }.frame(width: compact ? 72 : 119, height: 40)
                .background(open ? soft : panel, cornerRadius: 10)
                .border(open ? mint : edge, cornerRadius: 10)
                .control(model, "contents", title, selected: open) {
                    if $0.exploring { $0.toggleExploration() }
                    $0.pause()
                    $0.listEra = $0.listEra == nil ? $0.era : nil
                }
        }.padding(horizontal: tiny ? 8 : (compact ? 12 : 34))
            .frame(height: compact ? 58 : 75, maxWidth: .infinity)
    }
}

private struct Atlas: SwiftalView {
    let model: Expedition
    let state: Journey
    let compact: Bool

    private func paint(_ r: Rect2D, _ e: inout PrimitiveEmitter) {
        let globe = state.globe
        guard let key = model.surface.texture(for: globe, frame: state.displayedFrame,
                                              size: r.size, preview: state.preview) else {
            e.text("지형 데이터를 열 수 없습니다", frame: r, color: honey, alignment: .center)
            return
        }
        e.image(rect: r, textureKey: key)
        if state.exploring {
            // The centre reading compares one fixed latitude and longitude.
            let x = r.midX, y = r.midY
            e.dot(x, y, 10, ink.opacity(0.68), ring: 4)
            e.dot(x, y, 10, .white, ring: 1.5)
            e.dot(x, y, 3.5, ink)
            e.dot(x, y, 2.3, honey)
            return
        }
        let camera = Projection(globe, in: r, markers: state.markers)
        let pins = camera.pins(selected: state.index, detail: state.detail)
        for pin in pins.reversed() {
            let x = pin.point.x, y = pin.point.y
            if pin.index == state.index {
                e.dot(x,y,20,honey.opacity(0.18))
                e.dot(x,y,16,honey,ring: 1.6)
                e.dot(x,y,9,ink); e.dot(x,y,6.5,honey); e.dot(x-1,y-1,2.3,.white)
            } else {
                let color = state.solved.contains(pin.index) ? honey : mint
                e.dot(x,y,6.5,ink.opacity(0.7))
                e.dot(x,y,4.7,color)
                e.dot(x,y,2.3,ink)
            }
        }
        guard let note = camera.annotation(selected: state.index, detail: state.detail) else { return }
        let box = note.label
        let selected = pins.first { $0.index == state.index }?.point
        if let lens = note.lens {
            if let p = selected { e.stroke(p.x, p.y, lens.midX, lens.midY, honey, 2) }
            e.dot(lens.midX, lens.midY, lens.width * 0.48, ink)
            e.dot(lens.midX, lens.midY, lens.width * 0.48, honey, ring: 2)
            state.moment.emblem.draw(in: lens, into: &e)
        } else if let p = selected {
            let above = box.midY < p.y
            let anchor = box.midX > p.x ? box.x + 10 : box.maxX - 10
            e.stroke(p.x, p.y + (above ? -15 : 15), anchor, above ? box.maxY : box.y, honey, 1.5)
        }
        e.roundedRect(box, fill: ink.opacity(0.96), cornerRadius: 8, border: honey.opacity(0.74), borderWidth: 1)
        let caption = Rect2D(x: box.x, y: box.y+6, width: box.width, height: 20)
        e.text(note.caption, frame: caption, font: readingFont(size: 13, weight: .semibold),
               color: honey, alignment: .center)
    }

    private var mapBar: some SwiftalView {
        let narrow = model.viewport.width < 430
        let map = state.visibleMap
        let name = state.exploring ? "이야기로" : "지형 탐험"
        let compare = state.comparing ? "당시 지형" : "현재 비교"
        return HStack(spacing: narrow ? 4 : 9) {
            HStack(spacing: 7) {
                if !narrow {
                    Canvas { r, e in
                        for dy: Float in [-5, 0, 5] {
                            let y = r.midY + dy
                            e.stroke(r.midX-8, y-2, r.midX, y+2, mint, 1.7)
                            e.stroke(r.midX, y+2, r.midX+8, y-2, mint, 1.7)
                        }
                    }.frame(width: 18, height: 20)
                }
                label(name, narrow ? 13 : 14, mint, .semibold)
            }.frame(width: narrow ? 73 : 111, height: 42)
                .background(mint.opacity(0.10), cornerRadius: 10)
                .border(mint.opacity(0.46), cornerRadius: 10)
                .control(model, "explore", name, selected: state.exploring) { $0.toggleExploration() }
            Spacer()
            VStack(spacing: 2) {
                label(map.kind, narrow ? 11 : 12, map.illustrative ? honey : muted, .medium)
                if map.age > 0 {
                    label(state.displayedFrame.date, narrow ? 12 : 15, .white, .semibold)
                } else if !narrow || !state.comparing {
                    label(state.exploring ? "끌어서 지형 탐색" : "끌어서 회전 · 핀 선택", narrow ? 11 : 14, paper, .medium)
                }
            }
            Spacer()
            if state.terrain.age > 0 {
                label(compare, narrow ? 13 : 14, state.comparing ? ink : paper, .semibold)
                    .frame(width: narrow ? 73 : 101, height: 42)
                    .background(state.comparing ? honey : panel, cornerRadius: 10)
                    .border(state.comparing ? honey : edge, cornerRadius: 10)
                    .control(model, "compare", compare, selected: state.comparing) { $0.toggleComparison() }
            }
        }.padding(horizontal: compact ? 0 : 6).frame(height: 44)
    }

    @ViewBuilder private var sphere: some SwiftalView {
        let zoom: @Sendable (Float) -> Void = { [model] scale in
            model.state.update { $0.pause(); $0.globe.magnify(by: scale) }
        }
        let canvas = Canvas { frame, emitter in paint(frame, &emitter) }.clipped()
            .onPointer { [model] event in model.state.update { $0.point(event) } }
            .onMagnify { event in zoom(1 + event.magnification) }
            .cursor(.openHand)
            .accessibility(identifier: "globe", label: state.visibleMap.kind,
                           value: state.displayedFrame.date + " · " + (state.exploring ? state.reading : state.moment.place),
                           help: state.exploring ? "끌어서 중앙 지점의 지형을 살펴보세요" : "끌어서 회전하고 단서를 선택하세요",
                           role: .group)
        if compact {
            // A wheel over a full-width globe must still reach the story below.
            canvas
        } else {
            canvas.onScroll { event in zoom(1 + min(0.35, max(-0.35, event.deltaY * 0.005))) }
        }
    }

    private func zoomButton(_ factor: Float) -> some SwiftalView {
        let increasing = factor > 1
        return Canvas { r, e in
            e.stroke(r.midX-6,r.midY,r.midX+6,r.midY,.white,1.9)
            if increasing { e.stroke(r.midX,r.midY-6,r.midX,r.midY+6,.white,1.9) }
        }.frame(width: compact ? 35 : 42, height: 42)
            .control(model, increasing ? "plus" : "minus", increasing ? "확대" : "축소") {
                $0.pause()
                $0.globe.magnify(by: factor)
            }
    }

    var body: some SwiftalView {
        let tiny = model.viewport.width < 430
        let level = Int((state.globe.zoom * 10).rounded())
        VStack(spacing: 4) {
            mapBar
            sphere.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    label(state.exploring ? "중앙 지점 · 드래그로 회전" : "지구 역사를 1년으로 줄이면", tiny ? 11 : 13, muted)
                    label(state.exploring ? state.reading : state.moment.compressedTime,
                          tiny ? 13 : 16, mint, .semibold)
                }
                Spacer()
                HStack(spacing: 0) {
                    zoomButton(0.8)
                    if !tiny { label("\(level / 10).\(level % 10)×", 14, paper, .medium).frame(width: 44) }
                    zoomButton(1.25)
                }.background(panel, cornerRadius: 10).border(edge, cornerRadius: 10)
                label(tiny ? "복귀" : "위치 복귀", compact ? 13 : 14, paper, .semibold)
                    .frame(width: tiny ? 50 : 86, height: 42)
                    .background(panel, cornerRadius: 10).border(edge, cornerRadius: 10)
                    .control(model, "center", "추천 위치로 복귀") { $0.center() }
            }.padding(horizontal: compact ? 0 : 6).frame(height: 52)
        }
    }
}

private struct Chapter: SwiftalView {
    let model: Expedition
    let state: Journey
    let compact: Bool

    private var moment: Moment { state.moment }
    private var tiny: Bool { model.viewport.width < 465 }
    private var tight: Bool { !compact && model.viewport.height < 830 }
    private var large: Bool { !compact && model.viewport.height >= 924 && model.viewport.width >= 1170 }
    private var padding: Float { tiny ? 15 : (tight ? 20 : 25) }

    private var intro: some SwiftalView {
        let titleSize: Float = tiny ? 21 : (model.viewport.width < 1120 ? 25 : (large ? 32 : 29))
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        label("\(number(state.index+1)) / 48", 13, mint, .bold, mono: true)
                        RoundedRect(cornerRadius: 1, fill: edge).frame(width: 1, height: 12)
                        label(Moment.eras[state.era], tiny ? 12 : 14, mint, .semibold)
                    }
                    label(moment.date, tiny ? 15 : (large ? 21 : 18), honey, .semibold)
                }
                Spacer()
                Stamp(symbol: moment.emblem).frame(width: tiny ? 54 : 77, height: tiny ? 54 : 77)
            }
            Text(moment.title).font(readingFont(size: titleSize, weight: .bold)).foregroundColor(.white)
            HStack(spacing: 7) {
                Canvas { r, e in
                    let x = r.midX, y = r.midY-2
                    e.dot(x,y,5.6,muted,ring: 1.6); e.dot(x,y,1.65,muted)
                    e.stroke(x-4,y+3,x,y+9,muted,1.65); e.stroke(x,y+9,x+4,y+3,muted,1.65)
                }.frame(width: 15, height: 20)
                label((state.terrain.age >= 5_000_000 ? "현재  ·  " : "") + moment.place, tiny ? 12 : 14, muted)
            }
        }
    }

    private func side(_ detail: Bool) -> some SwiftalView {
        let selected = state.detail == detail
        let text = detail ? "미시  ·  작은 단서" : "거시  ·  큰 흐름"
        let tint = detail ? honey : mint
        return label(text, tiny ? 13 : 15, selected ? tint : muted, .semibold)
            .frame(height: 40, maxWidth: .infinity)
            .background(selected ? tint.opacity(0.14) : .clear, cornerRadius: 8)
            .border(selected ? tint.opacity(0.58) : .clear, cornerRadius: 8)
            .control(model, detail ? "micro" : "macro", text, selected: selected) {
                $0.pause()
                $0.detail = detail
            }
    }

    private func choice(_ index: Int) -> some SwiftalView {
        let solved = state.solved.contains(state.index)
        let chosen = solved ? state.correctChoice == index : state.guess == index
        let tint = solved ? mint : ColorRGBA(hex: 0xFF9985)
        let answer = state.choices[index]
        return label(answer, tiny ? 12 : 14, chosen ? tint : (solved ? faded : paper), .semibold)
            .frame(height: 42, maxWidth: .infinity)
            .background(chosen ? tint.opacity(0.09) : panel, cornerRadius: 9)
            .border(chosen ? tint : edge, cornerRadius: 9)
            .control(model, "answer-\(index)", answer, selected: chosen) { $0.answer(index) }
    }

    private var puzzle: some SwiftalView {
        let solved = state.solved.contains(state.index)
        let result = solved ? "정답!  별을 모았어요" : (state.guess == nil ? "두 가지 중 하나를 골라요" : "작은 단서를 읽고 다시 도전!")
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Canvas { r,e in e.star(r.midX, r.midY, 7, honey) }.frame(width: 17, height: 18)
                label("별 퀴즈", tiny ? 12 : 14, honey, .bold)
                Spacer()
                label(result, tiny ? 11 : 13, solved ? mint : muted)
            }
            Text(moment.question).font(readingFont(size: tiny ? 14 : 16, weight: .semibold))
                .foregroundColor(.white)
            HStack(spacing: 9) { choice(0); choice(1) }
        }.padding(tiny ? 12 : 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ink.opacity(0.74), cornerRadius: 14)
    }

    private var jump: some SwiftalView {
        let destination = Moment.all[moment.related]
        return HStack(spacing: 7) {
            if large || compact {
                Stamp(symbol: destination.emblem).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 4) {
                    label("시간 점프   ·   \(moment.connection)", 12, mint, .medium)
                    label(destination.title, tiny ? 13 : 15, paper, .semibold)
                }
                Spacer()
            } else {
                label("시간 점프  ·  \(moment.connection)", 13, mint, .semibold)
            }
            Chevron(delta: 1, color: mint).frame(width: 16, height: 18)
        }
        .padding(horizontal: large || compact ? 12 : 6)
        .frame(height: large || compact ? 62 : 35)
        .background(large || compact ? soft : .clear, cornerRadius: 10)
        .control(model, "related", "시간 점프 · \(destination.title)") { $0.visit(moment.related) }
    }

    private var attribution: some SwiftalView {
        HStack(spacing: 6) {
            label("자료", 12, muted, .semibold)
            label(moment.source, 12, muted)
            if !large && !compact { Spacer(); jump }
        }
    }

    private var story: some SwiftalView {
        let text = state.detail ? moment.detail : moment.overview
        let gap: Float = tight ? 9 : 14
        return VStack(alignment: .leading, spacing: gap) {
            intro
            HStack(spacing: 3) { side(false); side(true) }
                .padding(4).background(ink, cornerRadius: 11)
            Text(text).font(readingFont(size: tiny ? 15 : (tight ? 16 : (large ? 20 : 17))))
                .foregroundColor(paper).frame(maxWidth: .infinity, alignment: .leading)
            if !compact && !large { Spacer() }
            attribution
            if large { Spacer() }
            puzzle
            if compact || large { jump }
        }.frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity, alignment: .topLeading)
    }

    private func changePage(_ delta: Int, era: Int) -> some SwiftalView {
        let name = delta < 0 ? "이전 시대" : "다음 시대"
        return Chevron(delta: delta, color: paper)
            .frame(width: 38, height: 40)
            .background(soft, cornerRadius: 10)
            .control(model, "page-\(delta)", name) {
                $0.chapter((era + delta + Moment.eras.count) % Moment.eras.count)
            }
    }

    private func contents(_ era: Int) -> some SwiftalView {
        VStack(spacing: tight ? 7 : 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    label("시대  \(number(era+1)) / 08", 13, mint, .bold)
                    label(Moment.eras[era], tiny ? 18 : 23, .white, .bold)
                }
                Spacer()
                changePage(-1, era: era)
                changePage(1, era: era)
            }.padding(vertical: 3)
            ForEach(0..<Moment.perEra) { k in
                let i = era*Moment.perEra + k
                let m = Moment.all[i]
                HStack(spacing: 10) {
                    Stamp(symbol: m.emblem).frame(width: tiny ? 38 : 49, height: tiny ? 38 : 49)
                    VStack(alignment: .leading, spacing: 4) {
                        label(m.date, 12, honey, .medium)
                        label(m.title, tiny ? 13 : 16, paper, .semibold)
                    }
                    Spacer()
                    if state.solved.contains(i) {
                        Canvas { r, e in e.star(r.midX, r.midY, 7, honey) }.frame(width: 17, height: 20)
                    } else if state.seen.contains(i) {
                        Circle(fill: mint).frame(width: 7, height: 7)
                    }
                }.padding(horizontal: 10)
                    .frame(height: compact ? 65 : nil, maxWidth: .infinity, maxHeight: compact ? nil : .infinity)
                    .background(i == state.index ? mint.opacity(0.09) : ink.opacity(0.6), cornerRadius: 12)
                    .border(i == state.index ? mint : edge, cornerRadius: 12)
                    .control(model, "visit-\(i)", m.title, selected: i == state.index) { $0.visit(i) }
            }
        }
    }

    var body: some SwiftalView {
        VStack(spacing: 0) {
            if let era = state.listEra { contents(era) }
            else if state.exploring { TerrainGuide(model: model, state: state, compact: compact) }
            else { story }
        }
        .padding(padding)
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity, alignment: .topLeading)
        .background(panel, cornerRadius: 22)
        .border(edge, cornerRadius: 22)
    }
}

private struct TerrainGuide: SwiftalView {
    let model: Expedition
    let state: Journey
    let compact: Bool
    private var map: Relief { state.terrain }
    private var tiny: Bool { model.viewport.width < 465 }
    private var tight: Bool { !compact && model.viewport.height < 830 }

    private var coordinates: String {
        let p = state.globe.center
        let lat = Int((abs(p.lat)*10).rounded()), lon = Int((abs(p.lon)*10).rounded())
        let north = p.lat >= 0 ? "N" : "S", east = p.lon >= 0 ? "E" : "W"
        return "\(lat/10).\(lat%10)°\(north)  \(lon/10).\(lon%10)°\(east)"
    }

    private func reading(_ terrain: Relief, _ title: String) -> some SwiftalView {
        let active = terrain.age == state.visibleMap.age
        let point = state.globe.center
        return VStack(alignment: .leading, spacing: 5) {
            label(title, 12, active ? mint : muted, .medium)
            label(terrain.age == 0 ? terrain.observation(at: point) : state.currentFrame.observation(at: point), tiny ? 12 : 16, .white, .semibold)
        }.padding(tiny ? 7 : 12).frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? mint.opacity(0.08) : panel, cornerRadius: 9)
            .border(active ? mint.opacity(0.58) : edge, cornerRadius: 9)
    }

    private var comparison: some SwiftalView {
        VStack(alignment: .leading, spacing: tight ? 7 : 10) {
            HStack(spacing: 5) {
                label("중앙 지점", tiny ? 12 : 14, paper, .semibold)
                Spacer()
                label(coordinates, tiny ? 11 : 13, muted, .medium, mono: true)
            }
            HStack(spacing: 6) {
                if map.age > 0 { reading(map, "당시") }
                reading(Relief.timeline[Journey.lastMap], "현재")
            }
            label(map.illustrative ? "초기 지형은 상상도로 표현했어요" : "끌어서 같은 좌표의 지형을 비교해 보세요",
                  tiny ? 11 : 13, muted)
        }.padding(tiny ? 10 : 14).frame(maxWidth: .infinity, alignment: .leading)
            .background(ink.opacity(0.78), cornerRadius: 14)
    }

    private var playbackSettings: some SwiftalView {
        let speed = state.rate == 1 ? "1×" : (state.rate == 2 ? "2×" : "0.5×")
        let limit = "\(state.fps) fps"
        return VStack(alignment: .leading, spacing: tiny ? 6 : 0) {
            if tiny { label(map.credit, 12, muted) }
            HStack(spacing: 7) {
                if tiny { label("지형 재생", 13, muted, .semibold) }
                else { label(map.credit, 12, muted) }
                Spacer()
                label(speed, 14, paper, .semibold)
                    .frame(width: 52, height: 36).background(soft, cornerRadius: 9)
                    .control(model, "speed", "재생 속도 \(speed)") { $0.changeRate() }
                label(limit, 13, mint, .semibold)
                    .frame(width: 67, height: 36).background(mint.opacity(0.1), cornerRadius: 9)
                    .control(model, "fps", "초당 최대 \(state.fps)프레임") { $0.changeFPS() }
            }
        }
    }

    private var storyLink: some SwiftalView {
        let i = state.closestStory
        let event = Moment.all[i]
        return HStack(spacing: tiny ? 7 : 12) {
            Stamp(symbol: event.emblem).frame(width: tiny ? 32 : 41, height: tiny ? 32 : 41)
            VStack(alignment: .leading, spacing: 3) {
                label("가까운 이야기  ·  \(event.date)", tiny ? 10 : 12, mint, .medium)
                label(event.title, tiny ? 12 : 15, paper, .semibold)
            }
            Spacer()
            Chevron(delta: 1, color: mint).frame(width: 14, height: 18)
        }.padding(horizontal: 10).frame(height: tight ? 55 : 63)
            .background(soft, cornerRadius: 10)
            .control(model, "nearest", "가까운 이야기 · \(event.title)") { $0.visit(i) }
    }

    var body: some SwiftalView {
        let guide = map.guide
        let titleSize: Float = tiny ? 21 : (model.viewport.width < 1130 ? 24 : 28)
        return VStack(alignment: .leading, spacing: tight ? 9 : 14) {
            HStack(spacing: 7) {
                label("지형 탐험", tiny ? 13 : 15, mint, .bold)
                label("\(state.position + 1) / \(state.limit + 1)", 13, mint, .bold, mono: true)
                Spacer()
                label(map.kind, tiny ? 11 : 13, muted, .medium)
            }
            VStack(alignment: .leading, spacing: 6) {
                label(state.currentFrame.date, tiny ? 16 : 19, honey, .semibold)
                Text(guide.title).font(readingFont(size: titleSize, weight: .bold)).foregroundColor(.white)
            }
            Text(guide.body).font(readingFont(size: tiny ? 15 : (tight ? 16 : 17)))
                .foregroundColor(paper).frame(maxWidth: .infinity, alignment: .leading)
            playbackSettings
            if !compact { Spacer() }
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    Canvas { r,e in
                        e.dot(r.midX, r.midY, 7, mint, ring: 1.6)
                        e.dot(r.midX, r.midY, 2.3, mint)
                    }.frame(width: 18, height: 18)
                    label(guide.region + (tiny ? " 보기" : " 중심으로 보기"), tiny ? 13 : 15, mint, .semibold)
                    Spacer()
                    if !tiny { Chevron(delta: 1, color: mint).frame(width: 16, height: 18) }
                }.padding(horizontal: tiny ? 7 : 11).frame(height: 41)
                    .background(mint.opacity(0.07), cornerRadius: 10)
                    .control(model, "region", "\(guide.region) 중심으로 보기") { $0.center() }
                if !state.reduceMotion {
                    let on = state.following
                    HStack(spacing: 6) {
                        Canvas { r,e in
                            e.dot(r.midX, r.midY, 6, on ? mint : muted, ring: 1.5)
                            if on { e.dot(r.midX, r.midY, 3, mint) }
                        }.frame(width: 14, height: 16)
                        label("자동 시점", tiny ? 12 : 14, on ? mint : paper, .semibold)
                    }.frame(width: tiny ? 90 : 110, height: 41)
                        .background(on ? mint.opacity(0.14) : soft, cornerRadius: 10)
                        .control(model, "follow", "지형 변화를 따라 시점 이동", selected: on) {
                            $0.toggleFollowing()
                        }
                }
            }
            comparison
            storyLink
        }.frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity, alignment: .topLeading)
    }
}

private struct Chevron: SwiftalView {
    let delta: Int
    let color: ColorRGBA

    var body: some SwiftalView {
        Canvas { r, e in
            let d = Float(delta)
            for y: Float in [-6, 6] {
                e.stroke(r.midX + d*3, r.midY, r.midX - d*3, r.midY + y, color, 2)
            }
        }
    }
}

private struct Navigation: SwiftalView {
    let model: Expedition
    let state: Journey
    let compact: Bool

    private func jump(_ story: Bool) -> some SwiftalView {
        let title = story ? "본문" : "지구본"
        let id = story ? "read" : "map"
        let action: @Sendable () -> Void = { [model] in model.revealStory(story) }
        return label(title, 12, mint, .semibold)
            .frame(width: 46, height: 40)
            .onTap(action).focusable(id: id, action: action)
            .accessibility(identifier: id, label: "\(title)으로 이동", pressAction: action)
    }

    private func eraButton(_ i: Int) -> some SwiftalView {
        let active = state.activeChapter == i
        let title = state.exploring ? Relief.chapters[i].title : Moment.eras[i]
        let date = state.exploring ? Relief.timeline[Relief.closest(to: Double(Relief.chapters[i].age))].date
                                   : Moment.all[i * Moment.perEra].date.replacingOccurrences(of: "약 ", with: "")
        return VStack(spacing: 4) {
            label(title, compact ? 12 : 15, active ? mint : paper, .semibold)
            if !compact {
                label(date, 12, active ? mint : muted)
            }
        }.frame(height: compact ? 43 : 58, maxWidth: .infinity)
            .background(active ? mint.opacity(0.11) : panel, cornerRadius: 10)
            .border(active ? mint.opacity(0.75) : edge, cornerRadius: 10)
            .control(model, "chapter-\(i)", title, selected: active) { $0.chapter(i) }
    }

    @ViewBuilder var chapters: some SwiftalView {
        if compact {
            VStack(spacing: 6) {
                HStack(spacing: 4) { ForEach(0..<4) { i in eraButton(i) } }
                HStack(spacing: 4) { ForEach(4..<8) { i in eraButton(i) } }
            }
        } else {
            HStack(spacing: 8) { ForEach(0..<Moment.eras.count) { i in eraButton(i) } }
        }
    }

    private func move(_ delta: Int) -> some SwiftalView {
        let first = delta < 0
        let disabled = first ? state.position == 0 : state.position == state.limit
        let title = first ? "이전" : "다음"
        let tint = disabled ? faded : paper
        return HStack(spacing: 4) {
            if first { Chevron(delta: delta, color: tint).frame(width: 14, height: 22) }
            label(title, 14, tint, .semibold)
            if !first { Chevron(delta: delta, color: tint).frame(width: 14, height: 22) }
        }.frame(width: compact ? 56 : 72, height: 44)
            .control(model, first ? "prev" : "next", title) { if !disabled { $0.seek($0.position + delta) } }
    }

    private var transport: some SwiftalView {
        let playing = state.playing
        let title = playing ? "일시 정지" : (state.exploring ? "지형 재생" : "자동 여행")
        let small = model.viewport.width < 365
        return HStack(spacing: compact ? 3 : 7) {
            label("처음", small ? 12 : 14, muted, .medium)
                .frame(width: small ? 35 : 46, height: 44)
                .control(model, "start", "지구 탄생") { $0.seek(0) }
            move(-1)
            HStack(spacing: 8) {
                Canvas { r,e in
                    if playing {
                        e.stroke(r.midX-3,r.midY-6,r.midX-3,r.midY+6,ink,3)
                        e.stroke(r.midX+3,r.midY-6,r.midX+3,r.midY+6,ink,3)
                    } else {
                        for i in 0...10 {
                            let x = r.midX-4+Float(i), half = 7 - Float(i)*0.6
                            e.stroke(x,r.midY-half,x,r.midY+half,ink,1.45)
                        }
                    }
                }.frame(width: 14, height: 20)
                label(title, small ? 13 : 15, ink, .bold)
            }.frame(width: small ? 99 : (compact ? 114 : 137), height: 44)
                .background(playing ? honey : mint, cornerRadius: 12)
                .control(model, "play", title, selected: playing) { $0.toggleTravel() }
            move(1)
            label("끝", small ? 12 : 14, muted, .medium)
                .frame(width: small ? 32 : 40, height: 44)
                .control(model, "end", "2026년 12월 29일") { $0.seek($0.limit) }
        }
    }

    private var timeline: some SwiftalView {
        let adjust: @Sendable (Int) -> Void = { [model] delta in model.state.update { $0.seek($0.position + delta) } }
        return Canvas { r, e in
            let y = r.midY - (compact ? 0 : 7)
            let substep = Float(state.terrainFraction) * max(1, r.width-24) / Float(max(state.limit,1))
            let x = r.x + Journey.mark(state.position, width: r.width, last: state.limit) + substep
            e.stroke(r.x+12,y,r.maxX-12,y,edge,2)
            e.stroke(r.x+12,y,x,y,mint,2)
            for i in 0...state.limit {
                let major = state.exploring ? (i == 0 || Relief.timeline[i].chapter != Relief.timeline[i-1].chapter)
                                           : i % Moment.perEra == 0
                let u = r.x + Journey.mark(i, width: r.width, last: state.limit)
                if state.exploring && !major && i != state.limit && (compact || i % 5 != 0) { continue }
                let color = !state.exploring && state.solved.contains(i) ? honey : (i <= state.position ? mint : faded)
                e.dot(u,y,major || i == state.limit ? 4 : (compact ? 1.35 : 2.1), color)
            }
            e.dot(x,y,10,ink); e.dot(x,y,8,mint); e.dot(x,y,4,panel)
            if state.playing {
                let progress = Float(state.exploring && !state.reduceMotion ? state.terrainFraction : state.elapsed / state.interval)
                e.circle(Rect2D(x: x-13, y: y-13, width: 26, height: 26),
                         fill: honey, ringWidth: 2, sweep: progress)
            }
            if !compact {
                let font = readingFont(size: 12, weight: .medium)
                let rect = Rect2D(x: r.x+5, y: y+12, width: r.width-10, height: 20)
                e.text("지구 탄생", frame: rect, font: font, color: muted)
                e.text(state.exploring ? (state.reduceMotion ? "지형 한 장씩  ·  끌어서 이동" : "연표를 끌어 중간 지형 보기") : "사건 간격 동일  ·  끌어서 이동", frame: rect, font: font, color: muted, alignment: .center)
                e.text("2026. 12. 29.", frame: rect, font: font, color: muted, alignment: .trailing)
            }
        }
        .frame(height: compact ? 34 : 51, maxWidth: .infinity)
        .onPointer { [model] event in model.state.update { $0.scrub(event) } }
        .cursor(.resizeLeftRight)
        .focusable(id: "timeline", onAdjust: adjust)
        .accessibility(identifier: "timeline", label: state.exploring ? "지형 연표" : "사건별 연표",
                       value: state.exploring ? state.currentFrame.date : state.moment.date,
                       role: .slider, adjustAction: adjust)
    }

    var body: some SwiftalView {
        VStack(spacing: 0) {
            RoundedRect(cornerRadius: 0, fill: edge).frame(height: 1)
            if compact {
                HStack(spacing: 4) {
                    if state.listEra == nil { jump(false) }
                    timeline
                    if state.listEra == nil { jump(true) }
                }.padding(horizontal: 10)
                transport.padding(vertical: 4)
            } else {
                VStack(spacing: 10) {
                    chapters
                    HStack(spacing: 32) { transport; timeline }
                }.padding(horizontal: 32, vertical: 16)
            }
        }.frame(maxWidth: .infinity).background(ColorRGBA(hex: 0x0A1626))
    }
}
