import Foundation
import SwiftalCore
import SwiftalDSL
import Testing

/// Root view that records which thread evaluates its body and optionally stalls to widen the race window.
private struct ProbeView: SwiftalView {
    let counter: Signal<Int>
    let bodyThreads: Log<Bool>
    var stallMicroseconds: UInt32 = 0

    var body: some SwiftalView {
        bodyThreads.append(isMainExecutionContext())
        if stallMicroseconds > 0 { Thread.sleep(forTimeInterval: Double(stallMicroseconds) / 1_000_000) }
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

@Suite("SwiftalEngine background pipeline")
struct EngineTests {
    @Test @MainActor func bodyAndLayoutRunOffTheMainThread() async {
        #expect(isMainExecutionContext(), "test must start on the main thread to make the proof meaningful")
        let threads = Log<Bool>()
        let consumer = MockConsumer()
        let counter = Signal(0)
        let engine = makeEngine(ProbeView(counter: counter, bodyThreads: threads), consumer: consumer)

        engine.invalidate()
        await engine.waitUntilIdle()
        counter.value = 7
        await engine.waitUntilIdle()
        let syncScene = engine.buildSceneSync()

        #expect(threads.entries.count == 3)
        #expect(threads.entries.allSatisfy { $0 == false })
        #expect(consumer.snapshot.submittedOnMain == [false, false, false])
        #expect(syncScene.textRuns.first?.text == "count 7")
        #expect(syncScene.revision == 3)
    }

    @Test func fiftyRapidMutationsCoalesce() async {
        let threads = Log<Bool>()
        let consumer = MockConsumer()
        let counter = Signal(0)
        let engine = makeEngine(
            ProbeView(counter: counter, bodyThreads: threads, stallMicroseconds: 20_000),
            consumer: consumer
        )
        engine.invalidate()
        await engine.waitUntilIdle()
        let baseline = engine.layoutPassCount

        for value in 1...50 {
            counter.value = value
        }
        await engine.waitUntilIdle()

        let passes = engine.layoutPassCount - baseline
        print("[SwiftalDSLTests] 50 sequential Signal mutations → \(passes) background layout pass(es)")
        #expect(passes >= 1)
        #expect(passes <= 2)
        #expect(engine.latestScene?.textRuns.first?.text == "count 50")
        #expect(consumer.snapshot.scenes.last?.textRuns.first?.text == "count 50")
        #expect(threads.entries.allSatisfy { $0 == false })
    }

    @Test func concurrentMutationsFromManyThreadsCoalesce() async {
        let threads = Log<Bool>()
        let counter = Signal(0)
        let engine = makeEngine(ProbeView(counter: counter, bodyThreads: threads, stallMicroseconds: 20_000))
        engine.invalidate()
        await engine.waitUntilIdle()
        let baseline = engine.layoutPassCount

        DispatchQueue.concurrentPerform(iterations: 50) { _ in
            counter.update { $0 += 1 }
        }
        await engine.waitUntilIdle()

        let passes = engine.layoutPassCount - baseline
        print("[SwiftalDSLTests] 50 concurrent Signal mutations → \(passes) background layout pass(es)")
        #expect(counter.peek() == 50)
        #expect((1...3).contains(passes))
        #expect(engine.latestScene?.textRuns.first?.text == "count 50")
    }

    @Test func dependencyTrackingFollowsReadsAndPrunesStaleSignals() async {
        let model = Model()
        let engine = makeEngine(ModelView(model: model))
        _ = engine.buildSceneSync()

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
        let scene = consumer.snapshot.scenes.last
        #expect(scene?.viewport == Size2D(width: 320, height: 240))
        #expect(scene?.scale == 3)
        #expect(scene?.primitives.first?.frame == rect(0, 0, 320, 240))
        #expect(engine.viewport == Size2D(width: 320, height: 240))
    }

    @Test func tenThousandNodeStress() {
        let engine = makeEngine(Grid(rows: 100, columns: 100), viewport: Size2D(width: 1920, height: 1080))
        let cold = engine.buildSceneSync()
        let warm = engine.buildSceneSync()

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

    @Test func deeplyNestedViewTreeResolvesWithoutStackOverflow() async {
        struct Nested: SwiftalView {
            let depth: Int
            var body: AnySwiftalView {
                if depth <= 0 {
                    return AnySwiftalView(Text("deep leaf"))
                }
                return AnySwiftalView(VStack(spacing: 0) { Nested(depth: depth - 1) }.padding(0))
            }
        }
        let engine = makeEngine(Nested(depth: 120), viewport: Size2D(width: 400, height: 400))
        engine.invalidate()
        await engine.waitUntilIdle()
        let scene = engine.buildSceneSync()
        #expect(scene.textRuns.contains { $0.text == "deep leaf" })
    }
}
