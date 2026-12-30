import Swiftal
import Testing
@testable import Aster

@Suite("Aster shared screens")
struct AsterTests {
    @Test func compactControlsStayReachableAfterRotation() throws {
        let model = Observatory()
        let engine = model.makeEngine()
        model.select(4)
        model.bookmark(4)
        for size in [Size2D(width: 320, height: 520), Size2D(width: 760, height: 320),
                     Size2D(width: 820, height: 1024), Size2D(width: 1040, height: 680),
                     Size2D(width: 1920, height: 1080)] {
            for page in Page.allCases {
                model.page.value = page
                let scene = engine.buildSceneSync(viewport: size)
                let ids = scene.accessibilityNodes.compactMap(\.focusID)
                #expect(Set(ids).count == scene.hitRegions.count)
                #expect(Page.allCases.allSatisfy { ids.contains($0.rawValue) })
                for node in scene.accessibilityNodes {
                    let id = try #require(node.focusID)
                    engine.setFocus(id: id)
                    let r = engine.viewRect(for: node.frame, group: node.scrollGroup)
                    #expect(r.width > 0 && r.height > 0, "Cannot reach \(id) on \(page) at \(size)")
                    #expect(r.minX >= -1 && r.maxX <= size.width + 1)
                    let hit = engine.hitRegion(at: Point2D(x: r.midX, y: r.midY))
                    #expect(hit?.nodeID == node.id, "Hit target mismatch for \(id) at \(size)")
                }
            }
        }
        #expect(model.index.value == 4)
        #expect(model.saved.value.first == 4)
    }

    @Test func activateMapAndChangeSpeedWithFocus() {
        let model = Observatory()
        let engine = model.makeEngine()
        _ = engine.buildSceneSync()
        engine.setFocus(id: Page.map.rawValue)
        #expect(engine.activateFocus())
        #expect(model.page.value == .map)
        _ = engine.buildSceneSync()
        engine.setFocus(id: "speed5")
        #expect(engine.activateFocus())
        model.tick()
        #expect(model.day.value == 2.5)
        model.playing.value = false
        model.tick()
        #expect(model.day.value == 2.5)
        model.page.value = .explore
        model.playing.value = true
        model.tick()
        #expect(model.day.value == 2.5)
    }

    @Test func portraitsUseOpaqueUnlitGeometry() throws {
        let model = Observatory()
        let scene = model.makeEngine().buildSceneSync()
        #expect(scene.meshes3D.count == Planet.all.count + 1)
        for instance in scene.meshes3D {
            let mesh = instance.mesh
            try #require(!mesh.vertices.isEmpty)
            #expect(mesh.vertices.allSatisfy { $0.isUnlit && $0.emissive == 1 && $0.color.w == 1 })
            #expect(mesh.indices.allSatisfy { $0 < mesh.vertices.count })
        }
    }
}
