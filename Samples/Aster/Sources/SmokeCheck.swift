import Foundation
import Swiftal
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@MainActor
func smokeCheck() throws {
    let model = Observatory()
    let engine = model.makeEngine()
    #if os(Windows)
    let host = SwiftalWindowsHost(engine: engine)
    #else
    let renderer = try MetalBackgroundRenderer()
    #endif

    func tap(_ text: String) {
        let scene = engine.buildSceneSync()
        guard let run = scene.textRuns.first(where: { $0.text == text }) else {
            fatalError("Missing label: \(text)")
        }
        if let region = scene.scrollRegions.first(where: { UInt32($0.groupId) == run.scrollGroup }) {
            engine.setScrollOffsetY(max(0, run.frame.midY - region.viewport.midY))
        }
        let r = engine.viewRect(for: run.frame, group: run.scrollGroup)
        let point = Point2D(x: r.midX, y: r.midY)
        precondition(engine.handleTap(at: point), "Missing tap: \(text)")
    }

    func check(_ page: Page, suffix: String = "") throws {
        let scene = engine.buildSceneSync()
        precondition(model.page.value == page && !scene.hitRegions.isEmpty)
        for region in scene.hitRegions {
            precondition(region.frame.x >= -1 && region.frame.maxX <= scene.viewport.width + 1,
                         "Control outside viewport on \(page): \(region.frame)")
        }
        #if os(Windows)
        let pixels = try host.renderOffscreen()
        #else
        let image = try renderer.renderOffscreen(scene: scene)
        guard let data = image.dataProvider?.data else { fatalError("Missing Metal pixels") }
        let pixels = [UInt8](data as Data)
        #endif
        precondition(pixels.count == Int(scene.viewport.width * scene.viewport.height) * 4)
        precondition(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] > 150 })
        if let dir = ProcessInfo.processInfo.environment["ASTER_FRAMES"] {
            try Data(pixels).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(page)\(suffix).bgra"))
        }
        print("Verified \(page)\(suffix), \(scene.hitRegions.count) controls")
    }

    try check(.explore)
    tap("＋  관측 기록")
    precondition(model.saved.value.contains(2))
    tap("궤도 보기   →")
    model.tick()
    try check(.map)
    tap("일시 정지")
    model.tick()
    precondition(!model.playing.value && model.day.value == 0.5)
    tap("5×")
    tap("재생")
    model.tick()
    precondition(model.day.value == 3)
    tap("처음으로")
    precondition(model.day.value == 0)
    tap("데이터 분석")
    tap("위성 수 (개)")
    precondition(model.metric.value == 2)
    try check(.data)
    tap("관측 기록")
    try check(.log)
    tap("열기   →")
    precondition(model.page.value == .explore)
    tap("Zephyr")
    precondition(model.index.value == 3)
    tap("관측 기록")
    tap("기록 삭제")
    precondition(model.saved.value == [1, 3])
    for size in [Size2D(width: 390, height: 760), Size2D(width: 320, height: 568),
                 Size2D(width: 820, height: 1024), Observatory.initialSize] {
        _ = engine.buildSceneSync(viewport: size)
        for page in Page.allCases {
            tap(page.rawValue)
            engine.setScrollOffsetY(0)
            try check(page, suffix: "-\(Int(size.width))")
            precondition(model.index.peek() == 3)
        }
    }
    _ = engine.buildSceneSync(viewport: Size2D(width: 390, height: 640))
    tap("행성 탐색")
    tap("Cinder")
    tap("궤도 보기   →")
    tap("20×")
    precondition(model.index.value == 0 && model.page.value == .map && model.speed.value == 20)
    tap("데이터 분석")
    tap("지름 (km)")
    precondition(model.metric.value == 0)
}
