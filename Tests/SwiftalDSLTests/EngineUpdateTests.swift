import Foundation
import SwiftalCore
import SwiftalDSL
import Testing

/// Shows two signals. The gate holds each pass after the snapshot was taken and before the first read.
private struct Deck: SwiftalView {
    let value: Signal<Int>
    let deck: Signal<Int>
    var gate: Gate?

    var body: some SwiftalView {
        gate?.pass()
        return Text("v\(value.value) d\(deck.value)")
    }
}

/// Runs `onBegin` once, in the middle of a publish.
private final class Interrupter: SwiftalSceneConsumer {
    var onBegin: (() -> Void)?

    func beginUpdate() {
        let action = onBegin
        onBegin = nil
        action?()
    }
    func submit(scene: RenderScene) {}
    func registerStream(_ stream: GPURingStream) {}
}

@MainActor
private extension MockConsumer {
    var texts: [String?] { scenes.map { $0.textRuns.first?.text } }
    var widths: [Float] { scenes.map(\.viewport.width) }
}

@MainActor @Suite("update(viewport:_:apply:)", .timeLimit(.minutes(1)))
struct EngineUpdateTests {
    let small = Size2D(width: 100, height: 50)
    let large = Size2D(width: 760, height: 1520)

    /// A pass runs when the update starts, and a signal is written in every phase. The scene and the size stay
    /// hidden until `commit`.
    @Test func nothingIsPublishedBeforeCommit() async {
        let value = Signal(0), deck = Signal(0), gate = Gate(), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: value, deck: deck, gate: gate), consumer: consumer, viewport: small)
        gate.open()
        await engine.buildScene()
        await gate.arrival()

        value.value = 1
        await gate.arrival()
        let update = Task.immediate {
            await engine.update(viewport: large) {
                deck.value = 9
            } apply: { commit in
                #expect(consumer.texts == ["v0 d0"])
                #expect(engine.latestScene?.viewport == small)
                #expect(engine.viewport == small)
                value.value = 4
                let scene = commit()
                #expect(scene.viewport == large && scene.textRuns.first?.text == "v2 d9")
                #expect(engine.latestScene?.revision == scene.revision)
                #expect(engine.viewport == large)
                #expect(commit().revision == scene.revision)
                #expect(consumer.texts == ["v0 d0", "v2 d9"])
            }
        }
        #expect(deck.peek() == 9)
        value.value = 2
        gate.open()  // ends the pass that ran before the update
        await gate.arrival()
        value.value = 3
        #expect(consumer.scenes.count == 1 && engine.viewport == small)
        gate.open(2)  // the pass of the update, and one for the writes 3 and 4
        await update.value
        await engine.waitUntilIdle()

        #expect(consumer.texts == ["v0 d0", "v2 d9", "v4 d9"])
        #expect(consumer.widths == [100, 760, 760])
        #expect(engine.layoutPassCount == 4)
    }

    /// The same promise when the writes come at any time.
    @Test(arguments: 0..<4) func racingWritesNeverShowAnEarlyScene(yields: Int) async {
        for _ in 0..<50 {
            let value = Signal(0), deck = Signal(0), consumer = MockConsumer()
            let engine = makeEngine(Deck(value: value, deck: deck), consumer: consumer, viewport: small)
            await engine.buildScene()
            value.value = 1
            for _ in 0..<yields { await Task.yield() }
            let writer = Task {
                for next in 2...6 {
                    value.value = next
                    await Task.yield()
                }
            }
            await engine.update(viewport: large) { deck.value = 9 } apply: { commit in
                #expect(consumer.scenes.allSatisfy { $0.viewport == small && $0.textRuns[0].text.hasSuffix("d0") })
                let count = consumer.scenes.count
                let scene = commit()
                #expect(scene.viewport == large && scene.textRuns[0].text.hasSuffix("d9"))
                #expect(consumer.scenes.count == count + 1)
            }
            await writer.value
            await engine.waitUntilIdle()
            #expect(consumer.texts.last == "v6 d9")
            #expect(consumer.widths.last == 760)
        }
    }

    @Test func anUpdateWithoutCommitKeepsTheConfiguration() async {
        let value = Signal(0), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: value, deck: Signal(0)), consumer: consumer, viewport: small)
        let scene = await engine.buildScene()

        await engine.update(viewport: large, scale: 3, clearColor: .white) {
            value.value = 5
        } apply: { _ in }
        #expect(consumer.scenes.count == 1)
        #expect(engine.latestScene?.revision == scene.revision && engine.viewport == small)

        // The signal keeps its new value, so the engine refreshes with the old configuration.
        await engine.waitUntilIdle()
        #expect(consumer.texts == ["v0 d0", "v5 d0"])
        #expect(engine.viewport == small)
        #expect(engine.latestScene?.viewport == small)
        #expect(engine.latestScene?.scale == scene.scale && engine.latestScene?.clearColor == scene.clearColor)

        // Without a change there is nothing to refresh.
        let passes = engine.layoutPassCount
        await engine.update(viewport: large) { _ in }
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == passes + 1)
        #expect(consumer.scenes.count == 2)
    }

    /// The published scene does not read `late`, so nothing but the pass itself can notice this write.
    @Test func aWriteInApplyReachesASignalThatIsNewInTheScene() async {
        let shown = Signal(false), late = Signal(0), consumer = MockConsumer()
        let engine = SwiftalEngine(consumer: consumer, measurer: FixedMeasurer()) {
            Text(shown.value ? "v\(late.value)" : "hidden")
        }
        await engine.buildScene()
        await engine.update { shown.value = true } apply: { commit in
            late.value = 1
            _ = commit()
        }
        await engine.waitUntilIdle()
        #expect(consumer.texts == ["hidden", "v0", "v1"])
    }

    @Test func overlappingUpdatesRunInOrder() async {
        let value = Signal(0), gate = Gate(), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: value, deck: Signal(0), gate: gate), consumer: consumer, viewport: small)
        var events = [String]()
        let updates = (1...3).map { index in
            Task.immediate {
                await engine.update(viewport: Size2D(width: Float(index), height: 9)) {
                    events.append("changes \(index)")
                    value.value = index
                } apply: { commit in
                    events.append("apply \(index)")
                    _ = commit()
                }
            }
        }
        // Later updates wait: their changes must not reach the scene of the first one.
        await gate.arrival()
        #expect(events == ["changes 1"])
        gate.open(3)
        for update in updates { await update.value }
        await engine.waitUntilIdle()
        #expect(events == ["changes 1", "apply 1", "changes 2", "apply 2", "changes 3", "apply 3"])
        #expect(consumer.texts == ["v1 d0", "v2 d0", "v3 d0"])
        #expect(consumer.widths == [1, 2, 3])
        #expect(engine.layoutPassCount == 3)
    }

    @Test func overlappingBuildSceneCallsReturnTheirOwnScene() async {
        let engine = makeEngine(Text("a"), viewport: small)
        async let first = engine.buildScene(viewport: Size2D(width: 1, height: 1))
        async let second = engine.buildScene(viewport: Size2D(width: 2, height: 1))
        let scenes = await [first, second]
        #expect(scenes.map(\.viewport.width) == [1, 2])
    }

    @Test func aViewportSetDuringTheUpdateWins() async {
        let gate = Gate(), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: Signal(0), deck: Signal(0), gate: gate), consumer: consumer, viewport: small)
        let update = Task.immediate { _ = await engine.buildScene(viewport: large) }
        await gate.arrival()
        engine.setViewport(Size2D(width: 77, height: 9))
        gate.open(2)
        await update.value
        await engine.waitUntilIdle()
        #expect(engine.viewport.width == 77)
        #expect(consumer.widths == [760, 77])
    }

    /// Such a change is newer than the arguments too, although the engine has the same settings as before the update.
    @Test func settingsThatReturnToTheirOldValuesDuringTheUpdateWin() async {
        let gate = Gate(), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: Signal(0), deck: Signal(0), gate: gate), consumer: consumer, viewport: small)
        let update = Task.immediate { _ = await engine.buildScene(viewport: large, scale: 3, clearColor: .white) }
        await gate.arrival()
        engine.setViewport(Size2D(width: 77, height: 9), scale: 1)
        engine.setClearColor(.magenta)
        engine.setViewport(small, scale: 2)
        engine.setClearColor(.ground)
        gate.open(2)
        await update.value
        await engine.waitUntilIdle()
        #expect(engine.viewport == small)
        #expect(consumer.widths == [760, 100])
        #expect(consumer.scenes.last?.scale == 2 && consumer.scenes.last?.clearColor == .ground)
    }

    @Test func aCommitInsideACommitPublishesOnce() async {
        let value = Signal(0), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: value, deck: Signal(0)), consumer: consumer, viewport: small)
        await engine.buildScene()
        var revisions: [UInt64] = []
        await engine.update(viewport: large) { commit in
            withoutActuallyEscaping(commit) { commit in
                engine.onScenePublished = { _ in
                    engine.onScenePublished = nil
                    revisions.append(commit().revision)
                }
                revisions.append(commit().revision)
            }
        }
        #expect(revisions.count == 2 && revisions.first == revisions.last)
        #expect(consumer.widths == [100, 760])
        value.value = 1
        await engine.waitUntilIdle()
        #expect(consumer.texts.last == "v1 d0")
    }

    @Test func aConsumerAttachedDuringAPublishGetsTheStreams() async {
        let stream = GPURingStream(), old = Interrupter(), new = MockConsumer()
        let engine = makeEngine(Sparkline(stream: stream), consumer: old)
        old.onBegin = { engine.attach(consumer: new) }
        await engine.buildScene()
        await engine.waitUntilIdle()
        #expect(new.streamIDs == [stream.id])
        #expect(new.scenes.count == 1)
    }

    /// The usual host resizes its layer in `apply` and reports the new size back.
    @Test func aHostResizeInApplyCostsNoSecondPass() async {
        let consumer = MockConsumer()
        let engine = makeEngine(Text("a"), consumer: consumer, viewport: small)
        await engine.update(viewport: large) { commit in
            engine.setViewport(large)
            _ = commit()
        }
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 1)
        #expect(consumer.widths == [760])
    }

    /// The second update waits for the first. No pass runs between them, but the engine is not idle there.
    @Test func waitUntilIdleCoversRunningAndQueuedUpdates() async {
        let gate = Gate()
        let engine = makeEngine(Deck(value: Signal(0), deck: Signal(0), gate: gate), viewport: small)
        var events = [String]()
        let updates = ["first", "second"].map { name in
            Task.immediate {
                await engine.update { commit in
                    _ = commit()
                    events.append(name)
                }
            }
        }
        let idle = Task.immediate {
            await engine.waitUntilIdle()
            events.append("idle")
        }
        await gate.arrival()
        #expect(events.isEmpty)
        gate.open(2)
        for update in updates { await update.value }
        await idle.value
        #expect(events == ["first", "second", "idle"])
    }
}

@MainActor @Suite("Publishing", .timeLimit(.minutes(1)))
struct PublishingTests {
    /// Scenes come from signals, `buildScene` and `update`. Each one is reported once, in publish order.
    @Test func eachSceneIsReportedOnceInOrder() async {
        let value = Signal(0), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: value, deck: Signal(0)), consumer: consumer)
        var reported = [UInt64](), isReporting = false
        engine.onScenePublished = { scene in
            #expect(!isReporting)
            isReporting = true
            reported.append(scene.revision)
            isReporting = false
        }
        for index in 1...200 {
            value.value = index
            switch index % 4 {
            case 0: await engine.buildScene()
            case 1: await engine.waitUntilIdle()
            case 2: await engine.update { commit in if index % 3 == 0 { _ = commit() } }
            default: await Task.yield()
            }
        }
        await engine.waitUntilIdle()
        #expect(reported == consumer.scenes.map(\.revision))
        #expect(zip(reported, reported.dropFirst()).allSatisfy(<))
        #expect(reported.count > 100)
        #expect(engine.latestScene?.textRuns.first?.text == "v200 d0")
    }

    /// Camera flights that a client starts in `onScenePublished` belong to the scene. Other calls go out alone and at once.
    @Test func aSceneAndItsCallbackReachTheConsumerAsOneGroup() async {
        let value = Signal(0), consumer = MockConsumer()
        let engine = makeEngine(Deck(value: value, deck: Signal(0)), consumer: consumer)
        engine.onScenePublished = { [unowned engine] scene in
            engine.setCamera3D(.standard2D(viewport: scene.viewport), forViewport: "scene \(scene.revision)")
        }
        await engine.buildScene()
        #expect(consumer.calls == [.begin, .submit(revision: 1), .camera("scene 1"), .end])
        engine.setCamera3D(.standard2D(viewport: engine.viewport), forViewport: "alone")
        #expect(consumer.calls.dropFirst(4) == [.camera("alone")])
        value.value = 1
        await engine.waitUntilIdle()
        // A new pass sends the retained cameras again before the callback.
        let group = consumer.calls.dropFirst(5)
        #expect(group.first == .begin && group.dropFirst().first == .submit(revision: 2))
        #expect(group.suffix(2) == [.camera("scene 2"), .end])
        #expect(group.count { $0 == .begin } == 1 && group.count { $0 == .end } == 1)
    }

    /// `NSAlert.runModal()` and menu tracking run a nested loop inside an event callback.
    @Test func aNestedRunLoopKeepsPublishing() async {
        let value = Signal(0)
        let engine = makeEngine(Deck(value: value, deck: Signal(0)))
        await engine.buildScene()
        let text: String? = await withCheckedContinuation { done in
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    value.value = 1
                    let limit = Date(timeIntervalSinceNow: 30)
                    while engine.latestScene?.textRuns.first?.text != "v1 d0", Date.now < limit {
                        RunLoop.main.run(mode: .default, before: limit)
                    }
                    done.resume(returning: engine.latestScene?.textRuns.first?.text)
                }
            }
        }
        #expect(text == "v1 d0")
    }

    /// A NaN is not equal to itself, but the scene that shows it is still up to date.
    @Test func aNaNInTheConfigurationCostsOnePass() async {
        let nan = Size2D(width: .nan, height: 10), valid = Size2D(width: 40, height: 30)
        let color = ColorRGBA(r: .nan, g: 0, b: 0, a: 1)
        let consumer = MockConsumer()
        let engine = makeEngine(Text("a"), consumer: consumer)
        // Ends an endless run, so that it fails the test and does not block it.
        engine.onScenePublished = { [unowned engine] _ in
            guard engine.layoutPassCount > 20 else { return }
            engine.setViewport(valid, scale: 1)
            engine.setClearColor(.white)
        }
        engine.setViewport(nan)
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 1)
        engine.setViewport(nan, scale: .nan)
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 2)
        engine.setClearColor(color)
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 3)
        await engine.buildScene(viewport: nan, scale: .nan, clearColor: color)
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 4)

        await engine.buildScene(viewport: valid, scale: 1, clearColor: .white)
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 5)
        #expect(engine.viewport == valid)
        let scene = consumer.scenes.last
        #expect(scene?.viewport == valid && scene?.scale == 1 && scene?.clearColor == .white)
    }

    /// This release takes time in proportion to the tree.
    @Test func aReplacedOrUnusedSceneIsReleasedOffTheMainThread() async {
        final class Token: Sendable {
            let released: AsyncStream<Bool>.Continuation
            init(_ released: AsyncStream<Bool>.Continuation) { self.released = released }
            deinit { released.yield(pthread_main_np() != 0) }
        }
        let (threads, released) = AsyncStream.makeStream(of: Bool.self)
        let engine = SwiftalEngine(measurer: FixedMeasurer()) {
            let token = Token(released)
            Button(action: { withExtendedLifetime(token) {} }) { Text("a") }
        }
        await engine.buildScene()
        for _ in 0..<20 {
            await engine.buildScene()
            await engine.update { _ in }
        }
        var onMain = 0
        for await isMain in threads.prefix(40) where isMain { onMain += 1 }
        #expect(onMain == 0)
    }

    @Test func streamSamplesAndIdleTimeCauseNoPass() async {
        let stream = GPURingStream(capacity: 16), consumer = MockConsumer()
        let engine = makeEngine(Sparkline(stream: stream), consumer: consumer)
        await engine.buildScene()
        let calls = consumer.calls
        for sample in 0..<500 { stream.push(Float(sample)) }
        for _ in 0..<100 { await Task.yield() }
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 1)
        #expect(consumer.calls == calls)
    }
}

/// Tells what the pass prepares before the engine publishes it.
private final class EarlyConsumer: EarlySceneConsumer {
    struct Prepared: Sendable {
        let text: String?, serial: UInt64, isEarly: Bool, time: SuspendingClock.Instant
    }
    let log = BodyLog<Prepared>()
    private(set) var submitted: [UInt64?] = []
    private(set) var held: [UInt64] = []
    private var serial: UInt64 = 0

    func reservePlace() -> ScenePlace {
        serial += 1
        return ScenePlace(serial: serial) { [log, serial] scene, _, _, isEarly in
            let prepared = Prepared(text: scene.textRuns.first?.text, serial: serial, isEarly: isEarly, time: .now)
            log.append(prepared)
            return prepared
        }
    }
    func submit(_ prepared: any Sendable, at place: ScenePlace) {
        #expect((prepared as? Prepared)?.serial == place.serial)
        submitted.append(place.serial)
    }
    func submit(scene: RenderScene) { submitted.append(nil) }
    func holdScene(at place: ScenePlace) { held.append(place.serial) }
    func registerStream(_ stream: GPURingStream) {}
    /// Texts that a frame can show before main publishes them.
    func early() async -> [String?] { await log.finish().filter(\.isEarly).map(\.text) }
}

private struct Map: SwiftalView {
    let value: Signal<Int>
    var body: some SwiftalView { TransformGroup(id: "map") { Text("v\(value.value)") } }
}

@MainActor @Suite("Scenes that do not wait for the main actor", .timeLimit(.minutes(1)))
struct EarlySceneTests {
    private let value = Signal(0), deck = Signal(0), consumer = EarlyConsumer()

    private func engine(gate: Gate? = nil) async -> SwiftalEngine {
        let engine = makeEngine(Deck(value: value, deck: deck, gate: gate), consumer: consumer)
        gate?.open()
        engine.invalidate()
        await engine.waitUntilIdle()
        await gate?.arrival()
        return engine
    }

    @Test func aStartedPassEndsWhileMainIsBusy() async throws {
        let engine = await engine()
        value.value = 1
        engine.startLayout()
        engine.startLayout()
        usleep(300_000)
        let end = SuspendingClock.now
        value.value = 2  // too late for the pass that runs
        await engine.waitUntilIdle()

        #expect(engine.latestScene?.textRuns.first?.text == "v2 d0")
        #expect(engine.layoutPassCount == 3)
        #expect(consumer.submitted == [1, 2, 3] && consumer.held.isEmpty)
        let log = await consumer.log.finish()
        #expect(log.map(\.text) == ["v0 d0", "v1 d0", "v2 d0"])
        #expect(log.map(\.isEarly) == [true, true, true])
        try #require(log.count == 3)
        #expect(log[1].time < end && log[2].time > end)
    }

    @Test func onlyScenesThatStandAloneComeEarly() async {
        let engine = await engine()
        await engine.update { value.value = 1 } apply: { commit in _ = commit() }
        engine.onScenePublished = { _ in }
        value.value = 2
        await engine.waitUntilIdle()
        engine.onScenePublished = nil
        engine.hostFollowsScenes = true
        value.value = 3
        await engine.waitUntilIdle()
        engine.hostFollowsScenes = false
        engine.withBatchedUpdates {
            value.value = 4
            engine.startLayout()
        }
        await engine.waitUntilIdle()

        #expect(consumer.submitted == [1, 2, 3, 4, 5] && consumer.held.isEmpty)
        #expect(await consumer.early() == ["v0 d0", "v4 d0"])
        #expect(engine.layoutPassCount == 5)
    }

    /// The new consumer needs the pan of the old one, and only main can send it.
    @Test func aNewConsumerGetsItsStateFirst() async {
        let second = EarlyConsumer()
        let engine = makeEngine(Map(value: value), consumer: consumer)
        engine.invalidate()
        await engine.waitUntilIdle()
        engine.setTransform(GroupTransform(offset: Point2D(x: 5, y: 0)), forGroup: "map")
        engine.attach(consumer: second)
        await engine.waitUntilIdle()
        value.value = 1
        await engine.waitUntilIdle()

        #expect(second.submitted == [1, 2])
        #expect(await second.early() == ["v1"])
    }

    /// Something that belongs to main can also start while a pass runs.
    @Test func aRunningPassIsHeld() async {
        let gate = Gate(), second = EarlyConsumer()
        let engine = await engine(gate: gate)
        func pass(_ next: Int, _ change: () async -> Void) async {
            value.value = next
            await gate.arrival()
            await change()
            gate.open()
            await engine.waitUntilIdle()
        }
        await pass(1) { engine.onScenePublished = { _ in } }
        engine.onScenePublished = nil
        await pass(2) { engine.hostFollowsScenes = true }
        engine.hostFollowsScenes = false
        #expect(consumer.held == [2, 3] && consumer.submitted == [1, 2, 3])
        await pass(3) {
            engine.attach(consumer: second)
            gate.open()  // the pass for the new consumer
        }
        // The old consumer would never hear of the scene again.
        #expect(consumer.held == [2, 3, 4] && consumer.submitted == [1, 2, 3])
        #expect(second.submitted == [nil, 1] && second.held.isEmpty)
    }

    @Test func anUpdateDropsAStartedPass() async {
        let engine = await engine()
        value.value = 1
        engine.startLayout()
        await engine.update { deck.value = 1 } apply: { commit in
            #expect(engine.latestScene?.textRuns.first?.text == "v0 d0")
            #expect(commit().textRuns.first?.text == "v1 d1")
        }
        await engine.waitUntilIdle()
        #expect(consumer.held == [2] && consumer.submitted == [1, 3])
        #expect(engine.layoutPassCount == 3)
    }

    /// A value that a write replaced ends together with the pass, in the middle of the publish. Its end can start a pass.
    /// The passes of other engines also hold the values of all signals, so this needs a process without them.
    @Test func aReplacedValueCannotStartAPassDuringAPublish() async {
        await #expect(processExitsWith: .success) { @MainActor in
            final class Last: Sendable {
                let action: @MainActor @Sendable () -> Void
                init(_ action: @escaping @MainActor @Sendable () -> Void) { self.action = action }
                deinit { MainActor.assumeIsolated { action() } }
            }
            let scenes = EarlySceneTests(), gate = Gate(), engine = await scenes.engine(gate: gate)
            let value = scenes.value
            var ends = 0
            let last = Signal<Last?>(nil)
            last.value = Last {
                ends += 1
                value.value = 2
                engine.startLayout()
            }
            value.value = 1
            engine.startLayout()
            await gate.arrival()
            last.value = nil
            #expect(ends == 0)
            gate.open(2)
            await engine.waitUntilIdle()
            #expect(ends == 1 && scenes.consumer.submitted == [1, 2, 3])
            #expect(engine.latestScene?.textRuns.first?.text == "v2 d0")
        }
    }

    /// The same as `aTaskStartedInBodyDoesNotKeepTheSceneAlive`, for a pass that `startLayout()` started.
    @Test func aTaskOfAStartedPassDoesNotKeepTheSceneAlive() async {
        await #expect(processExitsWith: .success) { @MainActor in
            final class Payload: Sendable {}
            weak var shown: Payload?
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            do {
                let payload = Payload()
                shown = payload
                let engine = SwiftalEngine {
                    let _ = Task { for await _ in stream {} }
                    Text("a").onTap { _ = payload }
                }
                engine.invalidate()
                engine.startLayout()
                await engine.waitUntilIdle()
                #expect(shown != nil && engine.layoutPassCount == 1)
            }
            #expect(shown == nil)
            continuation.finish()
        }
    }
}
