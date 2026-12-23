import SwiftalCore
import SwiftalDSL
import Testing

@MainActor @Suite("Multi-touch routing")
struct TouchTests {
    private func touch(_ id: UInt64, _ phase: PointerPhase, _ x: Float, _ y: Float = 10) -> TouchEvent {
        TouchEvent(id: id, phase: phase, location: .init(x: x, y: y), timestamp: 123.25)
    }

    @Test func sameNodeBatchesContactsAndRetainsIndependentCapture() async throws {
        let log = Log<[TouchEvent]>()
        let engine = makeEngine(block(100, 80).onTouches { log.append($0) })
        _ = await engine.buildScene()
        let passes = engine.layoutPassCount
        #expect(engine.handleTouches([touch(5, .began, 10), touch(9, .began, 75)]) == [5, 9])
        try #require(log.entries.count == 1)
        #expect(log.entries[0].map(\.id) == [5, 9])
        engine.handleTouches([touch(9, .changed, 130), touch(5, .changed, 17)])
        try #require(log.entries.count == 2 && log.entries[1].count == 2)
        #expect(log.entries[1].map(\.delta.x) == [55, 7])
        #expect(log.entries[1][0].localLocation == .init(x: 130, y: 10))
        #expect(log.entries[1][0].nodeSize == .init(width: 100, height: 80))
        #expect(log.entries[1][0].timestamp == 123.25)
        engine.handleTouches([touch(5, .ended, 18)])
        #expect(engine.handleTouches([touch(5, .changed, 19), touch(9, .cancelled, 132)]) == [9])
        #expect(log.entries.last?.map(\.phase) == [.cancelled])
        #expect(engine.handleTouches([touch(9, .ended, 20)]).isEmpty)
        #expect(engine.layoutPassCount == passes)
    }

    @Test func separateTargetsKeepOwnershipWhenFingersCross() async {
        let left = Log<[TouchEvent]>(), right = Log<[TouchEvent]>()
        let engine = makeEngine(HStack(spacing: 0) {
            block(100, 80).onTouches { left.append($0) }
            block(100, 80).onTouches { right.append($0) }
        })
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 50), touch(2, .began, 170)])
        engine.handleTouches([touch(1, .changed, 160), touch(2, .changed, 30)])
        #expect(left.entries.last?.first?.localLocation.x == 160)
        #expect(right.entries.last?.first?.localLocation.x == -70)
        engine.cancelTouches()
        engine.cancelTouches()
        #expect(left.entries.flatMap { $0 }.map(\.phase) == [.began, .changed, .cancelled])
        #expect(right.entries.last?.first?.id == 2)
        #expect(engine.handleTouches([touch(1, .began, 150)]) == [1])
        #expect(right.entries.last?.first?.delta == .zero)
    }

    @Test func controlsAboveATextureRetainPointerAndTap() async {
        let log = Log<String>()
        let engine = makeEngine(ZStack(alignment: .topLeading) {
            Canvas(size: .init(width: 180, height: 100)) { frame, out in
                out.image(rect: frame, textureKey: "surface")
            }.onTouches { _ in log.append("touch") }
            block(50, 50).onTap { log.append("tap") }.zIndex(1)
            block(100, 50).onPointer { _ in log.append("pointer") }
        })
        _ = await engine.buildScene()
        #expect(engine.handleTouches([touch(1, .began, 10), touch(2, .began, 80), touch(3, .began, 130)]) == [3])
        #expect(engine.handleTap(at: .init(x: 10, y: 10)))
        #expect(engine.handlePointer(.init(phase: .began, location: .init(x: 80, y: 10))))
        engine.handleTouches([touch(3, .ended, 10)])
        #expect(engine.handlePointer(.init(phase: .ended, location: .init(x: 180, y: 10))))
        #expect(log.entries == ["touch", "tap", "pointer", "touch", "pointer"])
    }

    @Test func modifiersComposeAndPreserveTheOriginalPointerPath() async {
        let log = Log<String>()
        let engine = makeEngine(block(80, 60)
            .onTouches { _ in log.append("inner") }
            .onPointer { _ in log.append("pointer") }
            .onTouches { _ in log.append("outer") })
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 5)])
        #expect(log.entries == ["inner", "outer"])
        engine.handlePointer(.init(phase: .began, location: .init(x: 5, y: 10)))
        #expect(log.entries == ["inner", "outer", "pointer"])
    }

    @Test func scrollUpdatesLocalCoordinatesWithoutRecapturing() async {
        let log = Log<[TouchEvent]>()
        let engine = makeEngine(ScrollView(.vertical, id: "list") {
            block(100, 300).onTouches { log.append($0) }
        }.frame(width: 100, height: 100))
        _ = await engine.buildScene()
        engine.setScrollOffset(.init(x: 0, y: 30), forRegion: "list")
        engine.handleTouches([touch(1, .began, 10)])
        engine.setScrollOffset(.init(x: 0, y: 60), forRegion: "list")
        engine.handleTouches([touch(1, .changed, 10)])
        #expect(log.entries.flatMap { $0 }.map(\.localLocation.y) == [40, 70])
        #expect(log.entries.last?.first?.delta == .zero)
    }

    @Test func disappearingSurfaceCancelsOnceWithoutAffectingOtherNodes() async {
        let hidden = Signal(false)
        let log = Log<TouchEvent>()
        let engine = SwiftalEngine(viewport: .init(width: 200, height: 80)) {
            HStack(spacing: 0) {
                block(100, 80).onTouches { for event in $0 { log.append(event) } }.inert(hidden.value)
                block(100, 80).onTouches { for event in $0 { log.append(event) } }
            }
        }
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 50), touch(2, .began, 170)])
        hidden.value = true
        _ = await engine.buildScene()
        engine.cancelTouches(detachedOnly: true)
        #expect(engine.handleTouches([touch(1, .ended, 130), touch(2, .changed, 10)]) == [2])
        #expect(log.entries.filter { $0.id == 1 }.map(\.phase) == [.began, .cancelled])
        #expect(log.entries.last?.localLocation.x == -90)
    }

    @Test func currentTransformAndClipAreAppliedToEachContact() async {
        let log = Log<[TouchEvent]>()
        let engine = makeEngine(TransformGroup(id: "zoom", offset: .init(x: 10, y: 0), scale: 2) {
            block(100, 80).onTouches { log.append($0) }
        }, viewport: .init(width: 100, height: 80))
        _ = await engine.buildScene()
        #expect(engine.handleTouches([touch(1, .began, 50), touch(2, .began, 120)]) == [1])
        #expect(log.entries.first?.first?.localLocation == .init(x: 20, y: 5))
        engine.setTransform(.init(offset: .zero, scale: 1), forGroup: "zoom")
        engine.handleTouches([touch(1, .changed, 55)])
        #expect(log.entries.last?.first?.localLocation == .init(x: 55, y: 10))
        #expect(log.entries.last?.first?.delta == .init(x: 5, y: 0))
    }
}

extension TouchTests {
    @Test func liftingOneFingerThenAddingAnotherPreservesTheSurvivor() async {
        let log = Log<[TouchEvent]>()
        let engine = makeEngine(block(100, 80).onTouches { log.append($0) })
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 10), touch(2, .began, 80)])
        engine.handleTouches([touch(1, .ended, 15)])
        #expect(engine.handleTouches([touch(1, .changed, 17), touch(2, .changed, 120)]) == [2])
        #expect(log.entries.last?.map(\.delta.x) == [40])
        engine.handleTouches([touch(3, .began, 25)])
        engine.handleTouches([touch(2, .changed, 90), touch(3, .changed, 30)])
        #expect(log.entries.last?.map(\.delta.x) == [-30, 5])
        engine.handleTouches([touch(2, .cancelled, 90)])
        #expect(engine.handleTouches([touch(2, .ended, 80), touch(3, .changed, 32)]) == [3])
        #expect(log.entries.last?.map(\.delta.x) == [2])
        engine.handleTouches([touch(2, .began, 45)])
        #expect(log.entries.last?.first?.delta == .zero)
        engine.cancelTouches()
        engine.cancelTouches()
        let events = log.entries.flatMap { $0 }
        #expect(events.filter { $0.id == 2 }.map(\.phase) == [.began, .changed, .changed, .cancelled, .began, .cancelled])
        #expect(events.filter { $0.id == 3 }.map(\.phase) == [.began, .changed, .changed, .cancelled])
    }

    @Test func replacingANodeCancelsAllItsContactsBeforeTheNextBegin() async {
        let key = Signal(1)
        let log = Log<String>()
        let engine = SwiftalEngine {
            let owner = key.value
            block(100, 80).onTouches { events in
                for e in events { log.append("\(owner) \(e.id) \(e.phase)") }
            }.id(owner)
        }
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 10), touch(2, .began, 20)])
        key.value = 2
        _ = await engine.buildScene()
        #expect(engine.handleTouches([touch(3, .began, 20)]) == [3])
        #expect(Set(log.entries.dropFirst(2).prefix(2)) == ["1 1 cancelled", "1 2 cancelled"])
        #expect(log.entries.last == "2 3 began")
        #expect(engine.handleTouches([touch(1, .ended, 10), touch(2, .changed, 40)]).isEmpty)
        engine.handleTouches([touch(3, .ended, 40)])
        #expect(log.entries.last == "2 3 ended")
        #expect(log.entries.count == 6)
    }

    @Test func remountBeforeHostCleanupDoesNotReviveOldTouches() async {
        let hidden = Signal(false)
        let log = Log<TouchEvent>()
        let engine = SwiftalEngine {
            block(100, 80).onTouches { for event in $0 { log.append(event) } }.inert(hidden.value)
        }
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 10)])
        engine.handleTouches([touch(1, .changed, 30)])
        hidden.value = true
        _ = await engine.buildScene()
        hidden.value = false
        _ = await engine.buildScene()
        engine.cancelTouches(detachedOnly: true)
        #expect(engine.handleTouches([touch(1, .changed, 40), touch(2, .began, 50)]) == [2])
        #expect(log.entries.map(\.phase) == [.began, .changed, .cancelled, .began])
        let cancellation = log.entries.first { $0.phase == .cancelled }
        #expect(cancellation?.id == 1)
        #expect(cancellation?.localLocation == .init(x: 30, y: 10))
        #expect(cancellation?.delta == .zero)
        #expect(engine.handleTouches([touch(1, .ended, 60)]).isEmpty)
    }

    @Test func reusingAnIDAfterReplacementFinishesCancellationBeforeRecapture() async {
        let key = Signal(1)
        let log = Log<TouchEvent>()
        let current = Signal<SwiftalEngine?>(nil)
        let engine = SwiftalEngine {
            block(100, 80).onTouches { events in
                for event in events {
                    log.append(event)
                    if event.phase == .cancelled { current.value?.cancelTouches() }
                }
            }.id(key.value)
        }
        current.value = engine
        defer { current.value = nil }
        _ = await engine.buildScene()
        engine.handleTouches([touch(4, .began, 10)])
        key.value = 2
        _ = await engine.buildScene()
        #expect(engine.handleTouches([touch(4, .began, 70)]) == [4])
        #expect(engine.handleTouches([touch(4, .ended, 78)]) == [4])
        #expect(log.entries.map(\.phase) == [.began, .cancelled, .began, .ended])
        #expect(log.entries.map(\.delta.x) == [0, 0, 0, 8])
    }

    @Test func relayoutKeepsTheGestureOwnerAndUsesCurrentGeometry() async {
        let revision = Signal(0)
        let log = Log<String>()
        let engine = SwiftalEngine {
            let generation = revision.value
            HStack(spacing: 0) {
                if generation > 0 { block(40, 80).onTouches { _ in log.append("other") } }
                block(100, 80).onTouches { events in
                    for event in events { log.append("\(generation) \(event.id) \(Int(event.localLocation.x))") }
                }
            }
        }
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .began, 10)])
        revision.value = 1
        _ = await engine.buildScene()
        engine.handleTouches([touch(1, .changed, 30)])
        engine.handleTouches([touch(2, .began, 70)])
        engine.handleTouches([touch(1, .ended, 50), touch(2, .ended, 90)])
        engine.handleTouches([touch(3, .began, 80)])
        #expect(log.entries == ["0 1 10", "0 1 -10", "0 2 30", "0 1 10", "0 2 50", "1 3 40"])
    }
}
