import Foundation
import SwiftalCore
import SwiftalDSL
import Testing

/// Root view that records which thread evaluates its body and optionally waits at a gate after its first read.
private struct ProbeView: SwiftalView {
    let counter: Signal<Int>
    let bodyThreads: BodyLog<Bool>
    var gate: Gate?

    var body: some SwiftalView {
        bodyThreads.append(pthread_main_np() != 0)
        _ = counter.value
        gate?.pass()
        return VStack {
            Text("count \(counter.value)")
            HeatBar(fraction: Float(counter.value) / 100)
        }
    }
}

private final class Model: Sendable {
    let title = Signal("idle")
    let visible = Signal(true)
}

private struct ModelView: SwiftalView {
    let model: Model

    var body: some SwiftalView {
        VStack {
            if model.visible.value {
                Text(model.title.value)
            }
        }
    }
}

private struct SignalHolder: Sendable {
    @Signal var level = 1
}

private struct Grid: SwiftalView {
    let rows: Int
    let columns: Int

    var body: some SwiftalView {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(0..<rows) { _ in
                HStack(spacing: 1) {
                    ForEach(0..<columns) { _ in
                        RoundedRect(cornerRadius: 1, fill: .cyan).frame(width: 6, height: 6)
                    }
                }
            }
        }
    }
}

@MainActor @Suite("SwiftalEngine background pipeline", .timeLimit(.minutes(1)))
struct EngineTests {
    @Test func bodyAndLayoutRunOffTheMainThread() async {
        #expect(pthread_main_np() != 0, "test must start on the main thread to make the proof meaningful")
        let threads = BodyLog<Bool>()
        let consumer = MockConsumer()
        let counter = Signal(0)
        let engine = makeEngine(ProbeView(counter: counter, bodyThreads: threads), consumer: consumer)

        engine.invalidate()
        await engine.waitUntilIdle()
        counter.value = 7
        await engine.waitUntilIdle()
        let syncScene = await engine.buildScene()

        #expect(await threads.finish() == [false, false, false])
        #expect(consumer.submittedOnMain == [true, true, true])
        #expect(syncScene.textRuns.first?.text == "count 7")
        #expect(syncScene.revision == 3)
    }

    @Test func measureAndEmitRunOffTheMainThread() async {
        struct ProbeMeasurer: TextMeasurer {
            let threads: BodyLog<Bool>
            func measure(_ text: String, font: FontSpec, maxWidth: Float?) -> Size2D {
                threads.append(pthread_main_np() != 0)
                return Size2D(width: 8, height: 16)
            }
        }
        let measured = BodyLog<Bool>(), emitted = BodyLog<Bool>()
        let engine = SwiftalEngine(measurer: ProbeMeasurer(threads: measured)) {
            VStack {
                Text("measured")
                Canvas(size: Size2D(width: 8, height: 8)) { _, _ in emitted.append(pthread_main_np() != 0) }
            }
        }
        await engine.buildScene()
        #expect(await Set(measured.finish()) == [false])
        #expect(await emitted.finish() == [false])
    }

    /// `Task {}` and `.high` reach 25 at most, so client work at these levels cannot delay a pass.
    @Test func passesRunAboveClientTasks() async {
        let priorities = BodyLog<UInt8>()
        let engine = SwiftalEngine(measurer: FixedMeasurer()) {
            let _ = priorities.append(Task.currentPriority.rawValue)
            Text("a")
        }
        engine.invalidate()
        await engine.waitUntilIdle()
        #expect(await priorities.finish() == [33])
    }

    @Test func fiftyRapidMutationsCoalesce() async {
        let threads = BodyLog<Bool>()
        let consumer = MockConsumer()
        let counter = Signal(0)
        let engine = makeEngine(ProbeView(counter: counter, bodyThreads: threads), consumer: consumer)
        engine.invalidate()
        await engine.waitUntilIdle()
        let baseline = engine.layoutPassCount

        for value in 1...50 {
            counter.value = value
        }
        await engine.waitUntilIdle()

        #expect(engine.layoutPassCount == baseline + 1)
        #expect(engine.latestScene?.textRuns.first?.text == "count 50")
        #expect(consumer.scenes.last?.textRuns.first?.text == "count 50")
        #expect(await threads.finish() == [false, false])
    }

    @Test func mutationsDuringAPassCoalesceIntoOneMore() async {
        let gate = Gate()
        let counter = Signal(0)
        let engine = makeEngine(ProbeView(counter: counter, bodyThreads: BodyLog(), gate: gate))
        engine.invalidate()
        await gate.arrival()
        for value in 1...50 {
            counter.value = value
            await Task.yield()
        }
        #expect(engine.latestScene == nil)
        gate.open(2)
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == 2)
        #expect(engine.latestScene?.textRuns.first?.text == "count 50")
    }

    /// Each task writes in its own main-actor turn. The gate holds the first pass until the last write.
    @Test func concurrentMutationsFromManyTasksCoalesce() async {
        let gate = Gate()
        let counter = Signal(0)
        let engine = makeEngine(ProbeView(counter: counter, bodyThreads: BodyLog(), gate: gate))
        gate.open()
        engine.invalidate()
        await engine.waitUntilIdle()
        let baseline = engine.layoutPassCount

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask { await MainActor.run { counter.update { $0 += 1 } } }
            }
        }
        gate.open(2)
        await engine.waitUntilIdle()

        let passes = engine.layoutPassCount - baseline
        #expect(counter.peek() == 50)
        #expect((1...2).contains(passes))
        #expect(engine.latestScene?.textRuns.first?.text == "count 50")
    }

    @Test func dependencyTrackingFollowsReadsAndPrunesStaleSignals() async {
        let model = Model()
        let engine = makeEngine(ModelView(model: model))
        _ = await engine.buildScene()

        model.title.value = "armed"
        await engine.waitUntilIdle()
        #expect(engine.latestScene?.textRuns.map(\.text) == ["armed"])

        model.visible.value = false
        await engine.waitUntilIdle()
        #expect(engine.latestScene?.textRuns.isEmpty == true)

        // `title` is no longer read, so writing it must not schedule a pass.
        let before = engine.layoutPassCount
        model.title.value = "ignored"
        await engine.waitUntilIdle()
        #expect(engine.layoutPassCount == before)
    }

    @Test func signalSubscriptionsAndPropertyWrapper() {
        let holder = SignalHolder()
        let seen = Log<Int>()
        let subscription = holder.$level.subscribe { seen.append($0) }
        holder.level = 2
        holder.$level.update { $0 *= 10 }
        subscription.cancel()
        holder.level = 99
        #expect(seen.entries == [2, 20])
        #expect(holder.$level.version == 3)
    }

    @Test func setViewportSchedulesBackgroundPass() async {
        let consumer = MockConsumer()
        let engine = SwiftalEngine(consumer: consumer, measurer: FixedMeasurer()) {
            RoundedRect().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        engine.setViewport(Size2D(width: 320, height: 240), scale: 3)
        await engine.waitUntilIdle()
        let scene = consumer.scenes.last
        #expect(scene?.viewport == Size2D(width: 320, height: 240))
        #expect(scene?.scale == 3)
        #expect(scene?.primitives.first?.frame == rect(0, 0, 320, 240))
        #expect(engine.viewport == Size2D(width: 320, height: 240))
    }

    @Test func tenThousandNodeStress() async {
        let engine = makeEngine(Grid(rows: 100, columns: 100), viewport: Size2D(width: 1920, height: 1080))
        let cold = await engine.buildScene()
        let warm = await engine.buildScene()

        #expect(cold.primitives.count == 10_000)
        #expect(Set(cold.primitives.map(\.nodeID)).count == 10_000)
        #expect(cold.primitives.map(\.nodeID) == warm.primitives.map(\.nodeID))
        #expect(cold.primitives.last?.frame == rect(99 * 7, 99 * 7, 6, 6))
        print(String(
            format: "[SwiftalDSLTests] 10,000-node layout: cold %.2f ms, warm %.2f ms (layoutDurationUs %.0f / %.0f)",
            cold.layoutDurationUs / 1_000, warm.layoutDurationUs / 1_000, cold.layoutDurationUs, warm.layoutDurationUs
        ))
        #expect(warm.layoutDurationUs < 5_000_000)
    }

    /// A pass runs on a pool thread, whose stack is small.
    @Test(arguments: [120, 2_000]) func deeplyNestedViewTreeResolvesWithoutStackOverflow(depth: Int) async {
        struct Nested: SwiftalView {
            let depth: Int
            var body: AnySwiftalView {
                if depth <= 0 {
                    return AnySwiftalView(Text("deep leaf"))
                }
                return AnySwiftalView(VStack(spacing: 0) { Nested(depth: depth - 1) }.padding(0))
            }
        }
        let engine = makeEngine(Nested(depth: depth), viewport: Size2D(width: 400, height: 400))
        engine.invalidate()
        await engine.waitUntilIdle()
        let scene = await engine.buildScene()
        #expect(scene.textRuns.contains { $0.text == "deep leaf" })
    }

    /// Each node of the chain keeps a token. A pass that kept the nodes, or released them recursively, would fail here.
    @Test func aDeepNodeTreeIsReleasedByItsPass() async {
        final class Token: Sendable {
            let released: BodyLog<Void>
            init(_ released: BodyLog<Void>) { self.released = released }
            deinit { released.append(()) }
        }
        struct Nested: SwiftalView {
            let depth: Int
            let released: BodyLog<Void>
            var body: AnySwiftalView {
                guard depth > 0 else { return AnySwiftalView(EmptyView()) }
                let token = Token(released)
                return AnySwiftalView(ZStack {
                    Canvas(size: Size2D(width: 1, height: 1)) { _, _ in withExtendedLifetime(token) {} }
                    Nested(depth: depth - 1, released: released)
                })
            }
        }
        let released = BodyLog<Void>()
        let engine = makeEngine(Nested(depth: 2_000, released: released))
        await engine.buildScene()
        #expect(await released.finish().count == 2_000)
    }
}
