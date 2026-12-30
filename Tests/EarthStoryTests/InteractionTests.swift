import Swiftal
import Testing
@testable import EarthStory

@Suite("EarthStory input and layout")
struct InteractionTests {
    private let small = Size2D(width: 320, height: 568)

    @Test func allControlsStayReachable() throws {
        let model = Expedition()
        let engine = model.makeEngine()
        let sizes = [small, Size2D(width: 390, height: 844), Size2D(width: 844, height: 390),
                     Size2D(width: 820, height: 1180), Size2D(width: 980, height: 720),
                     Size2D(width: 1024, height: 768), Expedition.initialSize,
                     Size2D(width: 1920, height: 1080)]
        for size in sizes {
            for page in ["story", "list", "terrain", "compare"] {
                let list = page == "list"
                let explore = page == "terrain" || page == "compare"
                model.state.update {
                    $0.visit(explore ? 9 : 46)
                    if explore { $0.toggleExploration() }
                    if page == "compare" { $0.toggleComparison() }
                    $0.listEra = list ? 7 : nil
                }
                let scene = engine.buildSceneSync(viewport: size)
                let nodes = scene.accessibilityNodes
                #expect(Set(nodes.compactMap(\.identifier)).count == nodes.count)
                let ids = Set(nodes.compactMap(\.focusID))
                #expect(["end", "next", "play", "timeline", "contents"].allSatisfy(ids.contains))
                #expect(ids.contains(list ? "visit-47" : (explore ? "nearest" : "micro")))
                if explore { #expect(["explore", "compare", "region", "fps", "speed", "follow"].allSatisfy(ids.contains)) }
                for node in nodes {
                    guard let id = node.focusID else { continue }
                    engine.setFocus(id: id)
                    let r = engine.viewRect(for: node.frame, group: node.scrollGroup)
                    let message = "Control \(id) at \(Int(size.width))×\(Int(size.height)) in \(r)"
                    #expect(r.width > 0 && r.height > 0, "\(message)")
                    #expect(node.frame.x >= -1 && node.frame.maxX <= size.width + 1, "\(message)")
                    let hit = engine.hitRegion(at: Point2D(x: r.midX, y: r.midY))
                    #expect(hit?.nodeID == node.id, "\(message)")
                }
            }
        }
    }

    @Test func focusAndPause() {
        let model = Expedition()
        let engine = model.makeEngine()
        func activate(_ id: String) {
            _ = engine.buildSceneSync()
            engine.setFocus(id: id)
            #expect(engine.activateFocus())
        }
        activate("chapter-6")
        #expect(model.state.peek().index == 36)
        activate("play")
        model.tick()
        #expect(model.state.peek().elapsed == 0.25)
        activate("play")
        let version = model.state.version
        model.tick()
        #expect(!model.state.peek().playing && model.state.version == version)
        activate("micro")
        #expect(model.state.peek().detail)
        activate("contents")
        activate("page-1")
        activate("visit-47")
        #expect(model.state.peek().index == 47)
        _ = engine.buildSceneSync()
        engine.setFocus(id: "timeline")
        #expect(engine.adjustFocus(-1))
        #expect(model.state.peek().index == 46)
        activate("answer-\(model.state.peek().correctChoice)")
        #expect(model.state.peek().solved == [46])
    }

    @Test func terrainFocusAndResize() {
        let model = Expedition()
        let engine = model.makeEngine()
        model.state.update { $0.explore(yearsAgo: 250_000_000) }
        #expect(model.state.peek().index == 9 && model.state.peek().exploring)
        _ = engine.buildSceneSync()
        engine.setFocus(id: "timeline")
        #expect(engine.adjustFocus(1))
        #expect(model.state.peek().terrain.age == 245_000_000)
        _ = engine.buildSceneSync(viewport: small)
        engine.setFocus(id: "compare")
        #expect(engine.activateFocus())
        #expect(model.state.peek().visibleMap.age == 0)
        _ = engine.buildSceneSync(viewport: Expedition.initialSize)
        #expect(model.state.peek().comparing && model.state.peek().terrain.age == 245_000_000)
        engine.setFocus(id: "nearest")
        #expect(engine.activateFocus())
        #expect(model.state.peek().index == 9 && !model.state.peek().exploring)
        #expect(!model.state.peek().comparing)
    }

    @Test func globePointerAndLens() throws {
        let model = Expedition()
        let engine = model.makeEngine()
        let scene = engine.buildSceneSync()
        let frame = try #require(scene.accessibilityNodes.first { $0.identifier == "globe" }?.frame)
        let center = Point2D(x: frame.midX, y: frame.midY)
        func pointer(_ phase: PointerPhase, _ location: Point2D) {
            #expect(engine.handlePointer(PointerEvent(phase: phase, location: location)))
        }
        func tap(_ p: Point2D) { pointer(.began, p); pointer(.ended, p) }
        tap(center)
        #expect(model.state.peek().detail)
        let early = Projection(model.state.peek().globe, in: frame, markers: model.state.peek().markers)
        let lens = try #require(early.annotation(selected: 0, detail: true)?.lens)
        tap(Point2D(x: lens.midX, y: lens.midY))
        #expect(!model.state.peek().detail)
        #expect(early.pins(selected: 0).isEmpty)
        model.state.update { $0.toggleComparison(); $0.center() }
        _ = engine.buildSceneSync()
        let camera = Projection(model.state.peek().globe, in: frame, markers: model.state.peek().markers)
        let pin = try #require(camera.pins(selected: 0).first { $0.index != 0 })
        tap(pin.point)
        let next = model.state.peek()
        #expect(next.index == pin.index)
        pointer(.began, center)
        let stop = Point2D(x: center.x - 65, y: center.y + 48)
        pointer(.changed, stop)
        #expect(model.state.peek().preview)
        pointer(.ended, stop)
        let rotated = model.state.peek()
        #expect(!rotated.preview && rotated.index == pin.index && rotated.globe != next.globe)
        #expect(engine.handleScroll(ScrollEvent(location: center, deltaY: 40)))
        #expect(model.state.peek().globe.zoom > 1)
        #expect(engine.handleMagnify(MagnifyEvent(location: center, magnification: 2, phase: .began)))
        #expect(model.state.peek().globe.zoom == 3)
        #expect(engine.handleMagnify(MagnifyEvent(location: center, magnification: -0.9, phase: .ended)))
        #expect(model.state.peek().globe.zoom == 1)
        pointer(.began, center)
        pointer(.cancelled, center)
        #expect(model.state.peek().index == pin.index)
    }
}
