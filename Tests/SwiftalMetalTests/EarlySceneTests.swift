import AppKit
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import Testing

// The layout sends its scene to the render thread itself, and the main actor submits it later.
extension SwiftalMetalTests {
    private static func earlyScene(_ width: Float, contentHeight: Float = 40) -> RenderScene {
        RenderScene(viewport: Size2D(width: 40, height: 40), scale: 1,
                    primitives: [RenderPrimitive(frame: Rect2D(x: 0, y: 0, width: width, height: 10), kind: .roundedRect, fill: .white)],
                    revision: 1, scrollViewport: Rect2D(x: 0, y: 0, width: 40, height: 40),
                    scrollContentHeight: contentHeight)
    }

    /// Records an issue when it never happens.
    private static func input(of core: RenderCore, when isDone: @escaping @Sendable (RenderInput) -> Bool) async throws -> RenderInput {
        for _ in 0..<1000 {
            let input = await core.input
            if isDone(input) { return input }
            try await Task.sleep(for: .milliseconds(2))
        }
        return try #require(nil as RenderInput?, "the render thread did not get the expected state")
    }

    /// The state after the render thread took everything that was sent before the call.
    private static func settledInput(of core: RenderCore) async -> RenderInput {
        for _ in 0..<10 { _ = await core.input }
        return await core.input
    }

    @MainActor @Test func anEarlySceneKeepsWhatMainChanges() async throws {
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let stream = GPURingStream(capacity: 8)
        renderer.submit(scene: Self.earlyScene(10, contentHeight: 100))
        renderer.setScrollOffsetY(50)
        let place = renderer.reservePlace()
        let prepared = place.prepare(Self.earlyScene(20, contentHeight: 80), [stream], [], true)
        var input = try await Self.input(of: core) { $0.serial == place.serial && $0.presentation.offset == 40 }
        #expect(input.streams[stream.id] === stream)

        // Main still has the first scene. Its scroll must not bring that scene back.
        renderer.setScrollOffsetY(30)
        input = try await Self.input(of: core) { $0.presentation.offset == 30 }
        #expect(input.serial == place.serial)
        #expect(input.scene?.scrollContentHeight == 80)
        #expect(input.streams[stream.id] === stream)

        renderer.beginUpdate()
        renderer.registerStream(stream)
        renderer.submit(prepared, at: place)
        renderer.endUpdate()
        let revision = renderer.sentRevision
        input = try await Self.input(of: core) { $0.revision == revision }
        #expect(input.serial == place.serial && renderer.submittedSerial == place.serial)
        #expect(input.streams.count == 1 && input.presentation.offset == 30)
    }

    @MainActor @Test func anEarlySceneNeverReplacesALaterOne() async throws {
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let place = renderer.reservePlace()
        renderer.submit(scene: Self.earlyScene(30))
        let later = renderer.submittedSerial
        #expect(later > place.serial)
        _ = try await Self.input(of: core) { $0.serial == later }
        let prepared = place.prepare(Self.earlyScene(20), [], [], true)
        #expect(await Self.settledInput(of: core).serial == later)
        // The pass ends after the other scene, and the last submitted scene stays.
        renderer.submit(prepared, at: place)
        #expect(renderer.submittedSerial > later)
    }

    /// A held scene, and one whose pass started in an open group, wait for main.
    @MainActor @Test func aSceneCanWaitForMain() async throws {
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        var place = renderer.reservePlace()
        renderer.holdScene(at: place)
        let prepared = place.prepare(Self.earlyScene(20), [], [], true)
        #expect(await Self.settledInput(of: core).scene == nil)
        renderer.submit(prepared, at: place)
        #expect(try await Self.input(of: core) { $0.scene != nil }.serial == place.serial)

        let shown = place.serial
        renderer.beginUpdate()
        place = renderer.reservePlace()
        _ = place.prepare(Self.earlyScene(30), [], [], true)
        #expect(await Self.settledInput(of: core).serial == shown)
        renderer.endUpdate()
        // The hold is only for the scene of its place.
        place = renderer.reservePlace()
        _ = place.prepare(Self.earlyScene(40), [], [], true)
        #expect(try await Self.input(of: core) { $0.serial > shown }.serial == place.serial)
        // It stays when it is held too late, because a person can have seen it.
        renderer.holdScene(at: place)
        #expect(await Self.settledInput(of: core).serial == place.serial)
        renderer.setCRTEnvelope(.init(scaleY: 0.5))
        let changed = renderer.sentRevision
        #expect(try await Self.input(of: core) { $0.revision == changed }.serial == place.serial)
    }

    /// Main can send a state just before the pass begins. The scene would meet an older one and never show the difference.
    @MainActor @Test func anEarlySceneWaitsForWhatMainSentBefore() async throws {
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        renderer.submit(scene: Self.earlyScene(10, contentHeight: 100))
        renderer.setScrollOffsetY(50)
        let first = renderer.sentRevision
        _ = try await Self.input(of: core) { $0.revision == first }
        let (scenes, sink) = AsyncStream<EarlyScene>.makeStream()
        Task.detached(executorPreference: core.taskExecutor) { await core.follow(scenes) }
        sink.yield(.show(ReadyScene(Self.earlyScene(20, contentHeight: 100), serial: 100, revision: first + 2)))
        #expect(await Self.settledInput(of: core).serial < 100)
        renderer.submit(scene: Self.earlyScene(15))
        _ = try await Self.input(of: core) { $0.revision == first + 1 }
        #expect(await Self.settledInput(of: core).serial < 100)
        renderer.setCRTEnvelope(.init(scaleY: 0.5))
        let input = try await Self.input(of: core) { $0.serial == 100 }
        #expect(input.revision == first + 2 && input.presentation.offset == 0)
        // A hold also reaches a scene that still waits.
        sink.yield(.show(ReadyScene(Self.earlyScene(30), serial: 200, revision: first + 3)))
        sink.yield(.hold(200))
        _ = await Self.settledInput(of: core)
        renderer.setCRTEnvelope(.init(scaleY: 0.6))
        #expect(try await Self.input(of: core) { $0.revision == first + 3 }.serial < 100)
        sink.finish()
    }

    /// The engine sends these again with every scene, also after a frame showed the scene early.
    @MainActor @Test func equalValuesNeedNoFrame() async throws {
        let renderer = try MetalBackgroundRenderer()
        var scene = Self.earlyScene(10, contentHeight: 100)
        scene.accessibilityNodes = [AccessibilityNode(id: 1, frame: Rect2D(width: 10, height: 10), focusID: "a")]
        renderer.submit(scene: scene)
        let region = try #require(scene.primaryScrollRegion)
        func send() {
            renderer.setFocus(id: "a")
            renderer.setScrollOffset(Point2D(x: 0, y: 20), forRegion: region.id)
            renderer.setScrollOffsetY(20)
            renderer.setTransform(GroupTransform(scale: 2), forGroup: "map")
        }
        let first = renderer.sentRevision
        send()
        #expect(renderer.sentRevision == first + 3)
        send()
        #expect(renderer.sentRevision == first + 3 && renderer.scrollOffsetY == 20)
        renderer.setScrollOffsetY(30)
        renderer.setScrollOffset(Point2D(x: 0, y: 20), forRegion: region.id)
        #expect(renderer.sentRevision == first + 5 && renderer.scrollOffsetY == 20)
    }

    /// The engine does not register a stream twice, also when the client took it away in between.
    @MainActor @Test func aSceneBringsItsStreamsBack() async throws {
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let stream = GPURingStream(capacity: 8)
        renderer.registerStream(stream)
        renderer.unregisterStream(stream)
        let revision = renderer.sentRevision
        let before = try await Self.input(of: core) { $0.revision == revision }
        let place = renderer.reservePlace()
        renderer.submit(place.prepare(Self.earlyScene(20), [stream], [], false), at: place)
        let after = try await Self.input(of: core) { $0.serial == place.serial }
        #expect(before.streams.isEmpty && after.streams[stream.id] === stream)
        #expect(after.streamRevision > before.streamRevision)
    }

    /// Main does not send a pointer that its own scene does not show. The early scene can show it.
    @MainActor @Test func anEarlyGlassSceneGetsThePointer() async throws {
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        renderer.submit(scene: Self.earlyScene(10))
        var scene = Self.earlyScene(20)
        scene.primitives[0].kind = .glassPanel
        scene.primitives[0].param2 = 1
        let place = renderer.reservePlace()
        let prepared = place.prepare(scene, [], [], true)
        let draws = try await Self.input(of: core) { $0.serial == place.serial }.drawRevision
        renderer.setGlassPointer(Point2D(x: 5, y: 5))
        renderer.submit(prepared, at: place)
        let revision = renderer.sentRevision
        let input = try await Self.input(of: core) { $0.revision == revision }
        #expect(input.presentation.glassPointer.x == 5)
        #expect(input.drawRevision > draws)
    }

    /// One frame shows the scene, and none follows when main submits it.
    @MainActor @Test func aSceneThatCameEarlyIsDrawnOnce() async throws {
        await startApplication()
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let rect = NSRect(x: 100, y: 100, width: 40, height: 40)
        let view = SwiftalMetalView(frame: rect, renderer: renderer)
        view.frameRatePolicy = .onDemand
        view.submit(scene: Self.earlyScene(10))
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        CATransaction.flush()
        let drawn = runMainLoop(until: core) { $0.geometryBufferBytes > 0 }
        let place = view.reservePlace()
        let rests = GPURingStream(capacity: 1), isShown = GPURingStream(capacity: 1)
        let watch = Task.detached(executorPreference: core.taskExecutor) {
            let before = try await core.frameCountAtRest()
            rests.push(1)
            for _ in 0..<400 {
                if await core.currentMetrics().frameCounter > before { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let early = await core.currentMetrics().frameCounter
            isShown.push(1)
            return (before, early, try await core.frameCountAtRest())
        }
        let isReady = sleep { rests.generation > 0 }
        let prepared = place.prepare(Self.earlyScene(20), [], [], true)
        let cameEarly = sleep { isShown.generation > 0 }
        view.submit(prepared, at: place)
        usleep(200_000)
        window.orderOut(nil)
        window.contentView = nil
        runMainLoop(for: 0.05)
        try #require(drawn && isReady && cameEarly)
        let (before, early, late) = try await watch.value
        #expect(early == before + 1)
        #expect(late == early)
    }

    /// Blocks the main thread until `isDone`, for at most four seconds.
    @MainActor private func sleep(until isDone: () -> Bool) -> Bool {
        for _ in 0..<800 where !isDone() { usleep(5_000) }
        return isDone()
    }

    /// Like `displayDriverSurvivesMainActorStall`: the main thread never suspends while the window is open.
    @MainActor @Test func aSceneIsDrawnWhileMainIsBusy() async throws {
        await startApplication()
        let renderer = try MetalBackgroundRenderer(), core = renderer.core
        let rect = NSRect(x: 100, y: 100, width: 100, height: 60)
        let view = SwiftalMetalView(frame: rect, renderer: renderer)
        view.frameRatePolicy = .onDemand
        let width = Signal<Float>(10)
        let engine = SwiftalEngine(consumer: view, viewport: Size2D(width: 100, height: 60), scale: 1) {
            RoundedRect(cornerRadius: 0, fill: .white).frame(width: width.value, height: 10)
        }
        engine.invalidate()
        await engine.waitUntilIdle()
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        CATransaction.flush()
        let drawn = runMainLoop(until: core) { $0.geometryBufferBytes > 0 }
        runMainLoop(for: 0.1)
        let before = Task.detached { await core.currentMetrics().layoutDrivenFrames }
        usleep(50_000)
        width.value = 20
        engine.startLayout()
        let during = Task.detached(executorPreference: core.taskExecutor) {
            try await Task.sleep(for: .milliseconds(200))
            return (await core.currentMetrics().layoutDrivenFrames, await core.input.scene?.primitives.first?.frame.width)
        }
        usleep(300_000)
        window.orderOut(nil)
        window.contentView = nil
        #expect(engine.latestScene?.primitives.first?.frame.width == 10)
        runMainLoop(for: 0.05)

        try #require(drawn)
        let old = await before.value
        let (frames, shown) = try await during.value
        #expect(frames == old + 1)
        #expect(shown == 20)
        await engine.waitUntilIdle()
        #expect(engine.latestScene?.primitives.first?.frame.width == 20)
    }
}

extension RenderCore {
    /// The number of frames after 150 ms without a new one, or after two seconds.
    fileprivate func frameCountAtRest() async throws -> UInt64 {
        var count = currentMetrics().frameCounter, waits = 0
        for _ in 0..<200 where waits < 15 {
            try await Task.sleep(for: .milliseconds(10))
            let now = currentMetrics().frameCounter
            waits = now == count ? waits + 1 : 0
            count = now
        }
        return count
    }
}
