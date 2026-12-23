import SwiftalCore
import SwiftalDSL
import Testing

@MainActor @Suite("Hit-testing & interaction routing")
struct InteractionTests {
    @Test func laterSiblingWinsByPaintOrder() async {
        let log = Log<String>()
        let engine = makeEngine(ZStack {
            block(100, 100).onTap { log.append("a") }
            block(100, 100).onTap { log.append("b") }
        })
        _ = await engine.buildScene()
        #expect(engine.handleTap(at: Point2D(x: 50, y: 50)))
        #expect(log.entries == ["b"])
    }

    @Test func zIndexBeatsPaintOrder() async {
        let log = Log<String>()
        let engine = makeEngine(ZStack {
            block(100, 100).onTap { log.append("a") }.zIndex(1)
            block(100, 100).onTap { log.append("b") }
        })
        let scene = await engine.buildScene()
        #expect(scene.hitRegions.map(\.zIndex) == [1, 0])
        #expect(engine.handleTap(at: Point2D(x: 50, y: 50)))
        #expect(log.entries == ["a"])
    }

    @Test func nestedTapTargetIsTopmost() async {
        let log = Log<String>()
        let engine = makeEngine(ZStack {
            block(20, 20).onTap { log.append("inner") }
        }
        .frame(width: 100, height: 100)
        .onTap { log.append("card") })
        _ = await engine.buildScene()
        engine.handleTap(at: Point2D(x: 50, y: 50))
        engine.handleTap(at: Point2D(x: 5, y: 5))
        #expect(log.entries == ["inner", "card"])
    }

    @Test func clippedBoundsLimitHits() async {
        let log = Log<String>()
        let engine = makeEngine(
            block(200, 200)
                .onTap { log.append("clipped") }
                .frame(width: 50, height: 50, alignment: .topLeading)
                .clipped()
        )
        let scene = await engine.buildScene()
        #expect(scene.hitRegions.first?.clipRect == rect(0, 0, 50, 50))
        #expect(engine.handleTap(at: Point2D(x: 100, y: 100)) == false)
        #expect(engine.handleTap(at: Point2D(x: 25, y: 25)))
        #expect(log.entries == ["clipped"])
    }

    @Test func buttonRegistersHitRegionAndLabel() async {
        let log = Log<String>()
        let engine = makeEngine(VStack(alignment: .leading, spacing: 0) {
            Button("Go") { log.append("go") }
            Button(action: { log.append("custom") }) {
                Text("Custom").padding(4)
            }
        })
        let scene = await engine.buildScene()
        // "Go" = 16x16 text + (14, 6) padding → 44x28 label.
        #expect(scene.hitRegions.map(\.frame) == [rect(0, 0, 44, 28), rect(0, 28, 56, 24)])
        #expect(scene.primitives.map(\.kind) == [.roundedRect, .roundedRect])
        #expect(scene.textRuns.map(\.text) == ["Go", "Custom"])
        #expect(engine.handleTap(at: Point2D(x: 22, y: 14)))
        #expect(engine.handleTap(at: Point2D(x: 30, y: 40)))
        #expect(engine.handleTap(at: Point2D(x: 300, y: 300)) == false)
        #expect(log.entries == ["go", "custom"])
    }

    @Test func hoverEnterExitAndMergedRegion() async {
        let log = Log<String>()
        let engine = makeEngine(
            block(100, 100)
                .onTap { log.append("tap") }
                .onHover { log.append("hover:\($0)") }
        )
        let scene = await engine.buildScene()
        #expect(scene.hitRegions.count == 1)

        #expect(engine.handleHover(at: Point2D(x: 50, y: 50)))
        #expect(engine.handleHover(at: Point2D(x: 60, y: 60)))
        #expect(engine.hoveredNodeID == scene.hitRegions[0].nodeID)
        #expect(engine.handleHover(at: Point2D(x: 150, y: 150)) == false)
        #expect(engine.handleHover(at: Point2D(x: 10, y: 10)))
        #expect(engine.handleHover(at: nil) == false)
        #expect(engine.hoveredNodeID == nil)
        #expect(engine.handleTap(at: Point2D(x: 10, y: 10)))
        #expect(log.entries == ["hover:true", "hover:false", "hover:true", "hover:false", "tap"])
    }

    @Test func hoverRespectsZIndex() async {
        let log = Log<String>()
        let engine = makeEngine(ZStack {
            block(100, 100).onHover { log.append("low:\($0)") }
            block(100, 100).onHover { log.append("high:\($0)") }.zIndex(2)
            block(100, 100).onHover { log.append("late:\($0)") }
        })
        _ = await engine.buildScene()
        engine.handleHover(at: Point2D(x: 50, y: 50))
        #expect(log.entries == ["high:true"])
    }

    @Test func tapsFromManyTasksAreSafe() async {
        let log = Log<Int>()
        let engine = makeEngine(block(100, 100).onTap { log.append(1) })
        _ = await engine.buildScene()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    await engine.handleTap(at: Point2D(x: 10, y: 10))
                    await engine.handleHover(at: Point2D(x: 10, y: 10))
                }
            }
        }
        #expect(log.entries.count == 64)
    }
}
