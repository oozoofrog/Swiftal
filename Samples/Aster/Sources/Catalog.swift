import Foundation
import Swiftal

// A fictional five-planet system. Distances and periods are in AU and Earth days.
struct Planet: Sendable {
    let name, type, summary, detail: String
    let diameter, days, moons: Int
    let distance: Float
    let tint: ColorRGBA
    enum Surface { case mottled, banded, ringed }
    let surface: Surface
    var ringed: Bool { surface == .ringed }

    static let all: [Planet] = [
        .init(name: "Cinder", type: "화산 행성",
              summary: "붉은 협곡을 따라 용암이 흐르는 곳입니다.",
              detail: "밤이 되면 뜨거운 지각의 균열이 빛납니다.",
              diameter: 6740, days: 86, moons: 0, distance: 0.38, tint: .init(hex: 0xFF8254), surface: .mottled),
        .init(name: "Pelagos", type: "해양 행성",
              summary: "깊은 바다가 표면의 대부분을 덮고 있습니다.",
              detail: "바람을 따라 긴 구름 띠가 적도를 가로지릅니다.",
              diameter: 14210, days: 312, moons: 2, distance: 0.9, tint: .init(hex: 0x52CEF5), surface: .mottled),
        .init(name: "Aurelia", type: "고리 행성",
              summary: "수많은 얼음 조각이 황금빛 고리를 이룹니다.",
              detail: "고리 사이로 작은 위성들이 길을 냅니다.",
              diameter: 118460, days: 984, moons: 23, distance: 1.94, tint: .init(hex: 0xFFBD7F), surface: .ringed),
        .init(name: "Zephyr", type: "가스 행성",
              summary: "보랏빛 구름 아래 거대한 폭풍이 회전합니다.",
              detail: "빠른 자전으로 대기가 여러 층으로 갈라집니다.",
              diameter: 89420, days: 2340, moons: 16, distance: 3.45, tint: .init(hex: 0xBA94FF), surface: .banded),
        .init(name: "Niveus", type: "얼음 행성",
              summary: "별빛이 희미한 가장 바깥쪽 궤도를 돕니다.",
              detail: "얼어붙은 평원 위로 푸른 안개가 흐릅니다.",
              diameter: 38650, days: 4268, moons: 6, distance: 5.15, tint: .init(hex: 0x78E6C9), surface: .mottled)
    ]
}

enum Page: String, CaseIterable {
    case explore = "행성 탐색", map = "궤도 지도", data = "데이터 분석", log = "관측 기록"
}

final class Observatory: Sendable {
    static let initialSize = Size2D(width: 1240, height: 804)
    // A viewport change already causes layout. Read its current size during that
    // pass without retaining the engine through its own root view.
    private let readSize = Signal<@Sendable () -> Size2D>({ Observatory.initialSize })
    var viewport: Size2D { readSize.value() }
    var compact: Bool {
        let size = viewport
        return size.width < 1040 || size.height < 680
    }

    func attach(to engine: SwiftalEngine) {
        readSize.value = { [weak engine] in engine?.viewport ?? Observatory.initialSize }
    }

    func makeEngine() -> SwiftalEngine {
        let engine = SwiftalEngine(root: Aster(model: self), viewport: Self.initialSize, scale: 1, clearColor: ink)
        attach(to: engine)
        return engine
    }

    let page = Signal(Page.explore)
    let index = Signal(2)
    let saved = Signal([1, 3])
    let playing = Signal(true)
    let speed = Signal(1)
    let day = Signal(0.0)
    let metric = Signal(0)
    let hover = Signal("")

    func select(_ i: Int) {
        index.value = (i + Planet.all.count) % Planet.all.count
    }

    func bookmark(_ i: Int) {
        saved.update { ids in
            if ids.contains(i) { ids.removeAll { $0 == i } }
            else { ids.insert(i, at: 0) }
        }
    }

    func tick() {
        if page.peek() == .map && playing.peek() {
            let step = Double(speed.peek()) * 0.5
            day.update { $0 += step }
        }
    }
}
