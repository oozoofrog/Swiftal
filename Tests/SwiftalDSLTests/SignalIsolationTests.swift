import Foundation
import SwiftalCore
import SwiftalDSL
import Testing

@MainActor @Suite("Signals and passes", .timeLimit(.minutes(1)))
struct SignalIsolationTests {
    /// The first pass reads a signal that the engine does not observe yet. A write that lands during this pass, before or
    /// after the read, must still reach the scene.
    @Test(arguments: [false, true]) func aWriteDuringTheFirstPassIsNotLost(readsBeforeWrite: Bool) async {
        for _ in 0..<100 {
            let late = Signal(0), gate = Gate()
            let engine = SwiftalEngine(measurer: FixedMeasurer()) {
                let early = readsBeforeWrite ? late.value : 0
                let _ = gate.pass()
                Text("v\(late.value) \(early)")
            }
            engine.invalidate()
            await gate.arrival()
            late.value = 1
            gate.open(2)
            await engine.waitUntilIdle()
            #expect(engine.latestScene?.textRuns.first?.text == "v1 \(readsBeforeWrite ? 1 : 0)")
            #expect(engine.layoutPassCount == 2)
        }
    }

    /// Nothing holds the pass here, so the write lands at any point around the first read.
    @Test func aWriteThatRacesTheFirstReadIsNotLost() async {
        for _ in 0..<300 {
            let late = Signal(0)
            let (began, start) = AsyncStream.makeStream(of: Void.self)
            let engine = SwiftalEngine(measurer: FixedMeasurer()) {
                let _ = start.yield()
                Text("v\(late.value)")
            }
            engine.invalidate()
            for await _ in began { break }
            late.value = 1
            await engine.waitUntilIdle()
            #expect(engine.latestScene?.textRuns.first?.text == "v1")
        }
    }

    @Test func aPassSeesOneMoment() async {
        let left = Signal(0), right = Signal(0), gate = Gate()
        let engine = SwiftalEngine(measurer: FixedMeasurer()) {
            let first = left.value
            let _ = gate.pass()
            Text("\(first) \(right.value) \(left.peek())")
        }
        var seen = [String?]()
        engine.onScenePublished = { seen.append($0.textRuns.first?.text) }
        engine.invalidate()
        await gate.arrival()
        left.value = 1
        right.value = 1
        gate.open(2)
        await engine.waitUntilIdle()
        #expect(seen == ["0 0 0", "1 1 1"])
    }

    @Test func aTaskStartedInBodyRunsOutsideThePass() async {
        let value = Signal(0), gate = Gate()
        let (done, finish) = AsyncStream.makeStream(of: Int.self)
        let engine = SwiftalEngine(measurer: FixedMeasurer()) {
            let current = value.value
            let _ = current == 0 ? start() : ()
            let _ = gate.pass()
            Text("v\(current)")
        }
        // The task inherits the task-local values of the pass and runs while that pass is still in `body`.
        @Sendable func start() {
            Task { @MainActor in
                let before = value.value
                value.value = 7
                finish.yield(before)
            }
        }
        engine.invalidate()
        for await before in done {
            #expect(before == 0)
            break
        }
        #expect(value.peek() == 7)
        gate.open(2)
        await engine.waitUntilIdle()
        #expect(engine.latestScene?.textRuns.first?.text == "v7")
        #expect(engine.layoutPassCount == 2)
    }

    @Test func aSignalOutlivesItsEngine() async {
        let value = Signal(0)
        weak var released: SwiftalEngine?
        do {
            let engine = makeEngine(Probe { _ = value.value })
            await engine.buildScene()
            released = engine
        }
        #expect(released == nil)
        value.value = 1
        let next = SwiftalEngine(measurer: FixedMeasurer()) { Text("v\(value.value)") }
        #expect(await next.buildScene().textRuns.first?.text == "v1")
    }

    #if os(macOS)
    /// A running pass keeps every written value of the process, so a pass of another test could delay the release here.
    @Test func enginesSignalsAndValuesAreReleased() async {
        await #expect(processExitsWith: .success) { @MainActor in
            final class Payload: Sendable {}
            weak var engine: SwiftalEngine?
            weak var signal: Signal<Payload>?
            weak var first: Payload?
            weak var second: Payload?
            do {
                let value = Signal(Payload())
                let owner = SwiftalEngine(root: Probe { _ = value.value })
                await owner.buildScene()
                value.value = Payload()
                first = value.value
                await owner.waitUntilIdle()
                value.value = Payload()
                second = value.value
                await owner.waitUntilIdle()
                (engine, signal) = (owner, value)
                #expect(engine != nil && signal != nil && second != nil)
                #expect(first == nil)
            }
            #expect(engine == nil)
            #expect(signal == nil)
            #expect(second == nil)
        }
    }

    /// The task inherits the task-local values of the pass for as long as it runs.
    @Test func aTaskStartedInBodyDoesNotKeepTheSceneAlive() async {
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
                await engine.buildScene()
                await engine.waitUntilIdle()
                #expect(shown != nil)
            }
            #expect(shown == nil)
            continuation.finish()
        }
    }

    /// A closed panel sets its images to nil. No engine has to run for that.
    @Test func aReplacedValueIsReleasedWithTheWrite() async {
        await #expect(processExitsWith: .success) { @MainActor in
            final class Payload: Sendable {}
            weak var old: Payload?
            func track(_ payload: Payload) -> Payload {
                old = payload
                return payload
            }
            let value = Signal<Payload?>(track(Payload())), tick = Signal(0), gate = Gate()
            let engine = SwiftalEngine(root: Probe {
                _ = tick.value
                gate.pass()
            })
            #expect(old != nil)
            value.value = track(Payload())
            #expect(old != nil)
            value.value = nil
            #expect(old == nil)

            value.value = track(Payload())
            gate.open()
            await engine.buildScene()
            await gate.arrival()
            #expect(old != nil)
            value.value = nil
            #expect(old == nil)

            // A running pass can still read the values from its start. They go with it.
            let unwritten = Signal<Payload?>(track(Payload()))
            tick.value += 1
            await gate.arrival()
            unwritten.value = nil
            #expect(old != nil)
            gate.open()
            await engine.waitUntilIdle()
            #expect(old == nil)

            value.value = track(Payload())
            tick.value += 1
            await gate.arrival()
            value.value = nil
            #expect(old != nil)
            gate.open()
            await engine.waitUntilIdle()
            #expect(old == nil)
            withExtendedLifetime((value, unwritten)) {}
        }
    }

    @Test func theFirstValueIsReleasedWithTheFirstWrite() async {
        await #expect(processExitsWith: .success) { @MainActor in
            final class Payload: Sendable {}
            var payload: Payload? = Payload()
            weak let first = payload
            let value = Signal(payload)
            payload = nil
            #expect(first != nil)
            value.value = Payload()
            #expect(first == nil)
            withExtendedLifetime(value) {}
        }
    }

    /// The pass reads both signals only after the writes, and `untouched` for the first time.
    @Test func aRunningPassKeepsTheValuesFromItsStart() async {
        let written = Signal([0]), untouched = Signal([0]), gate = Gate()
        written.value = [1]
        let engine = SwiftalEngine(measurer: FixedMeasurer()) {
            let _ = gate.pass()
            Text("\(written.value) \(untouched.value) \(untouched.peek())")
        }
        var seen = [String?]()
        engine.onScenePublished = { seen.append($0.textRuns.first?.text) }
        engine.invalidate()
        await gate.arrival()
        for signal in [written, untouched] {
            signal.update { $0[0] = 7 }
            signal.value = [8]
            signal.update { $0[0] += 1 }
        }
        gate.open(2)
        await engine.waitUntilIdle()
        #expect(seen == ["[1] [0] [0]", "[9] [9] [9]"])
    }

    @Test func updateChangesALargeValueInPlace() async {
        await #expect(processExitsWith: .success) { @MainActor in
            let value = Signal([Int](repeating: 0, count: 1_000))
            func address() -> Int { value.peek().withUnsafeBufferPointer { Int(bitPattern: $0.baseAddress) } }
            let engine = SwiftalEngine(root: Probe { _ = value.value.count })
            await engine.buildScene()
            let start = address()
            for index in 0..<5 {
                value.update { $0[index] = 1 }
                #expect(address() == start)
                await engine.waitUntilIdle()
            }
            #expect(value.value.prefix(6) == [1, 1, 1, 1, 1, 0])
            #expect(engine.layoutPassCount == 6)
        }
    }

    @Test func aReplacedValueCanWriteItsSignal() async {
        await #expect(processExitsWith: .success) { @MainActor in
            final class Payload: Sendable {
                let onRelease: @MainActor @Sendable () -> Void
                init(onRelease: @escaping @MainActor @Sendable () -> Void) { self.onRelease = onRelease }
                deinit { MainActor.assumeIsolated { onRelease() } }
            }
            let value = Signal<[Payload]>([])
            var releases = 0
            value.value = [Payload { [weak value] in
                releases += 1
                value?.update { $0.append(Payload {}) }
            }]
            value.value = []
            #expect(releases == 1)
            #expect(value.value.count == 1)
        }
    }

    /// Here the release of a value releases an engine and its signal, which leave the same store.
    @Test func aValueCanOwnTheLastEngine() async {
        await #expect(processExitsWith: .success) { @MainActor in
            let reader = Signal(0), gate = Gate()
            let observer = SwiftalEngine(root: Probe {
                _ = reader.value
                gate.pass()
            })
            weak var owned: SwiftalEngine?
            @MainActor func makeOwned() async -> SwiftalEngine {
                let inner = Signal(0)
                let engine = SwiftalEngine(root: Probe { _ = inner.value })
                inner.value = 1
                await engine.buildScene()
                owned = engine
                return engine
            }
            let owner = Signal<SwiftalEngine?>(await makeOwned())
            #expect(owned != nil)
            owner.value = nil
            #expect(owned == nil)

            // The value is replaced during a pass. It goes with this pass, or with the snapshot of the next one.
            for isStale in [false, true] {
                owner.value = await makeOwned()
                observer.invalidate()
                await gate.arrival()
                owner.value = nil
                if isStale { reader.value += 1 }
                #expect(owned != nil)
                gate.open(isStale ? 2 : 1)
                await observer.waitUntilIdle()
                #expect(owned == nil)
                if isStale { await gate.arrival() }
            }

            do {
                let dropped = Signal<SwiftalEngine?>(nil)
                dropped.value = await makeOwned()
                gate.open()
                await observer.buildScene()
                #expect(owned != nil)
            }
            #expect(owned == nil)
        }
    }

    @Test func aHandlerCanOwnAnotherSubscription() async {
        await #expect(processExitsWith: .success) { @MainActor in
            @MainActor final class Owner {
                var other: SignalSubscription?
                isolated deinit { other?.cancel() }
            }
            let value = Signal(0)
            var calls = 0
            var owner: Owner? = Owner()
            owner?.other = value.subscribe { _ in calls += 1 }
            let first = value.subscribe { [owner] _ in withExtendedLifetime(owner) {} }
            owner = nil
            value.value = 1
            #expect(calls == 1)
            first.cancel()
            value.value = 2
            #expect(calls == 1)
        }
    }

    // A wrong caller stops the process, so each case needs its own.
    @Test func anOffMainReadStopsTheProcess() async throws {
        try expectStop(#require(await #expect(processExitsWith: .signal(SIGTRAP), observing: [\.standardOutputContent]) {
            let value = Signal(0)
            await Task.detached { marked { _ = value.value } }.value
        }))
    }

    @Test func anOffMainPeekStopsTheProcess() async throws {
        try expectStop(#require(await #expect(processExitsWith: .signal(SIGTRAP), observing: [\.standardOutputContent]) {
            let value = Signal(0)
            await Task.detached { marked { _ = value.peek() } }.value
        }))
    }

    @Test func anOffMainWriteStopsTheProcess() async throws {
        try expectStop(#require(await #expect(processExitsWith: .signal(SIGTRAP), observing: [\.standardOutputContent]) {
            let value = Signal(0)
            await Task.detached { marked { value.value = 1 } }.value
        }))
    }

    @Test(arguments: mainCalls.keys.sorted()) func anOffMainCallStopsTheProcess(_ name: String) async throws {
        let result = await #expect(processExitsWith: .signal(SIGTRAP), observing: [\.standardOutputContent]) { @MainActor [name = name as String] in
            let target = Target()
            await target.engine.buildScene()
            // In a Dispatch closure this call compiles with only a warning.
            let call = unsafeBitCast(mainCalls[name]!, to: (@Sendable (Target) -> Void).self)
            await Task.detached { marked { call(target) } }.value
        }
        try expectStop(#require(result))
    }

    @Test func aWriteInBodyStopsTheProcess() async throws {
        try expectStop(#require(await #expect(processExitsWith: .signal(SIGTRAP), observing: [\.standardOutputContent]) {
            let value = Signal(0)
            await SwiftalEngine(root: Probe { marked { value.value = 1 } }).buildScene()
        }))
    }

    /// The gate keeps the pass in `body`, so the task runs while the pass that it inherited is still active.
    @Test func aReadInATaskStartedInBodyStopsTheProcess() async throws {
        try expectStop(#require(await #expect(processExitsWith: .signal(SIGTRAP), observing: [\.standardOutputContent]) {
            let value = Signal(0), gate = Gate()
            await SwiftalEngine(root: Probe {
                Task {
                    marked { _ = value.value }
                    gate.open()
                }
                gate.pass()
            }).buildScene()
        }))
    }

    private func expectStop(_ result: ExitTest.Result) {
        #expect(String(decoding: result.standardOutputContent, as: UTF8.self) == "before")
    }
    #endif
}

#if os(macOS)
@MainActor
private final class Target {
    let signal = Signal(0)
    lazy var subscription = signal.subscribe { _ in }
    let engine = makeEngine(Text("a"))

    init() { _ = subscription }
}

/// The synchronous main-actor API of the engine and of signals.
private let mainCalls: [String: @MainActor @Sendable (Target) -> Void] = [
    "init": { _ in _ = makeEngine(Text("a")) },
    "latestScene": { _ = $0.engine.latestScene },
    "attach": { $0.engine.attach(consumer: nil) },
    "setViewport": { $0.engine.setViewport(.zero) },
    "setClearColor": { $0.engine.setClearColor(.white) },
    "updateClearColor": { $0.engine.updateClearColor(.white) },
    "withBatchedUpdates": { $0.engine.withBatchedUpdates {} },
    "invalidate": { $0.engine.invalidate() },
    "scrollOffset": { _ = $0.engine.scrollOffset(forRegion: "a") },
    "currentSpaces": { _ = $0.engine.currentSpaces() },
    "viewRect": { _ = $0.engine.viewRect(for: .zero, group: 0) },
    "playScrollTransition": { $0.engine.playScrollTransition(ScrollTransition(from: 0, to: 1, timeline: GPUTimeline(duration: 0))) },
    "scrollByY": { $0.engine.scrollBy(deltaY: 1) },
    "setScrollOffsetY": { $0.engine.setScrollOffsetY(1) },
    "setScrollOffset": { $0.engine.setScrollOffset(.zero, forRegion: "a") },
    "scrollBy": { $0.engine.scrollBy(deltaX: 1, forRegion: "a") },
    "transform": { _ = $0.engine.transform(forGroup: "a") },
    "setTransform": { $0.engine.setTransform(.identity, forGroup: "a") },
    "camera": { _ = $0.engine.camera(forViewport: "a") },
    "spatialTransform": { _ = $0.engine.spatialTransform(forLayer: "a") },
    "setCamera3D": { $0.engine.setCamera3D(.standard2D(viewport: .zero), forViewport: "a") },
    "playCameraTransition": {
        let camera = Camera3D.standard2D(viewport: .zero)
        $0.engine.playCameraTransition(CameraTransition(viewportID: "a", from: camera, to: camera, timeline: GPUTimeline(duration: 0)))
    },
    "setSpatialTransform": { $0.engine.setSpatialTransform(.identity, forLayer: "a") },
    "playSpatialTransition": {
        $0.engine.playSpatialTransition(SpatialTransition(id: "a", from: .identity, to: .identity, timeline: GPUTimeline(duration: 0)))
    },
    "setDebugDepthBuffer": { $0.engine.setDebugDepthBuffer(true, forViewport: "a") },
    "ray": { _ = $0.engine.ray(at: .zero, inViewport: "a") },
    "setFocus": { $0.engine.setFocus(id: nil) },
    "moveFocus": { $0.engine.moveFocus() },
    "activateFocus": { _ = $0.engine.activateFocus() },
    "adjustFocus": { _ = $0.engine.adjustFocus(1) },
    "hitRegion": { _ = $0.engine.hitRegion(at: .zero) },
    "handleTap": { $0.engine.handleTap(at: .zero) },
    "activate": { $0.engine.activate(nodeID: 0) },
    "handleHover": { $0.engine.handleHover(at: nil) },
    "handleTouches": { $0.engine.handleTouches([]) },
    "cancelTouches": { $0.engine.cancelTouches() },
    "handlePointer": { $0.engine.handlePointer(PointerEvent(phase: .cancelled, location: .zero)) },
    "handleRightClick": { $0.engine.handleRightClick(at: .zero) },
    "handleScroll": { $0.engine.handleScroll(ScrollEvent(location: .zero)) },
    "handleMagnify": { $0.engine.handleMagnify(MagnifyEvent(location: .zero, magnification: 0)) },
    "textInputRegion": { _ = $0.engine.textInputRegion(id: "a") },
    "beginTextEditing": { $0.engine.beginTextEditing(id: "a") },
    "updateTextInput": { $0.engine.updateTextInput(id: "a", text: "") },
    "commitTextInput": { $0.engine.commitTextInput(id: "a", text: "") },
    "endTextEditing": { $0.engine.endTextEditing() },
    "Signal.update": { $0.signal.update { $0 += 1 } },
    "Signal.subscribe": { $0.signal.subscribe { _ in } },
    "SignalSubscription.cancel": { $0.subscription.cancel() }
]
#endif

/// Shows which side of `access` the process reached. It bypasses the buffer of `print`, which a stopped process loses.
private func marked(_ access: () -> Void) {
    FileHandle.standardOutput.write(Data("before".utf8))
    access()
    FileHandle.standardOutput.write(Data("after".utf8))
}

/// Calls `action` in `body`.
private struct Probe: SwiftalView {
    let action: @Sendable () -> Void

    var body: some SwiftalView {
        action()
        return Text("probe")
    }
}
