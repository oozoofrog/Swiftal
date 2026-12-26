import SwiftalCore
import Testing

/// Any thread writes a stream while others read it, without a lock.
/// One after the other: with more than 64 bells, a test can ring the bells of another.
@Suite(.serialized) struct DataStreamTests {
    /// Whole numbers below this come back exactly from a normalized history.
    private static let range: Float = 1_048_576

    private func values(_ stream: GPURingStream) -> [Int] {
        stream.snapshotNormalized().values.map { Int($0 * Self.range) }
    }

    @Test(arguments: 2...9)
    func ringMatchesAnArray(capacity: Int) {
        let stream = GPURingStream(capacity: capacity, maxValue: Self.range)
        var expected = [Int](), generation: UInt64 = 0, next = 0
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let batch = (0..<Int.random(in: 0...(3 * capacity), using: &random)).map { next + $0 }
            next += batch.count + 1
            switch Int.random(in: 0..<4, using: &random) {
            case 0:
                stream.replace(with: batch.map { Float($0) })
                expected = batch
            case 1:
                stream.push(contentsOf: batch.map { Float($0) })
                expected += batch
            default:
                stream.push(Float(next))
                expected.append(next)
                next += 1
            }
            expected = expected.suffix(capacity)
            generation += 1
            #expect(values(stream) == expected)
            #expect(stream.generation == generation)
        }
    }

    @Test func writersKeepTheirOrder() async {
        let stream = GPURingStream(capacity: 64, maxValue: Self.range), writers = 4, count = 20_000
        /// Each writer counts up, so its samples must do that in every history.
        func isOrdered(_ history: [Int]) -> Bool {
            var last = Array(repeating: -1, count: writers)
            for value in history {
                guard value / count < writers, value > last[value / count] else { return false }
                last[value / count] = value
            }
            return history.count <= 64
        }
        await withTaskGroup(of: Bool.self) { group in
            for writer in 0..<writers {
                group.addTask {
                    for i in 0..<count { stream.push(Float(writer * count + i)) }
                    return true
                }
            }
            for _ in 0..<2 {
                group.addTask {
                    while stream.generation < UInt64(writers * count) {
                        guard isOrdered(values(stream)) else { return false }
                    }
                    return true
                }
            }
            for await result in group { #expect(result) }
        }
        #expect(stream.generation == UInt64(writers * count))
        #expect(values(stream).count == 64)
        #expect(isOrdered(values(stream)))
    }

    /// Short histories change most often between two steps of a reader.
    @Test(arguments: [(2, 400_000), (48, 20_000)])
    func readersNeverSeeAPartOfAReplacedHistory(capacity: Int, count: Int) async {
        let stream = GPURingStream(capacity: capacity, maxValue: Self.range)
        /// History number `i` has `i % capacity + 1` samples with the value `i`.
        func isWhole(_ history: [Int]) -> Bool {
            guard let first = history.first else { return false }
            return history.count == first % capacity + 1 && history.allSatisfy { $0 == first }
        }
        stream.replace(with: [0])
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for i in 1...count { stream.replace(with: Array(repeating: Float(i), count: i % capacity + 1)) }
                return true
            }
            for _ in 0..<2 {
                group.addTask {
                    var newest = 0
                    while newest < count {
                        let history = values(stream)
                        guard isWhole(history), history[0] >= newest else { return false }
                        newest = history[0]
                    }
                    return true
                }
            }
            for await result in group { #expect(result) }
        }
    }

    /// Nothing marks the end of an older history here.
    @Test func readersNeverSeeAPartOfTheFirstHistory() async {
        let new = Array(repeating: Float(1), count: 48)
        for i in 0..<3000 {
            let stream = GPURingStream(capacity: 48, maxValue: Self.range)
            if i % 2 == 1 { stream.replace(with: []) }
            async let write: Void = stream.replace(with: new)
            var count = 0
            while count == 0 { count = values(stream).count }
            #expect(count == 48)
            await write
        }
    }

    /// Histories count up from 1 to 8, pushes are 0. A history can only end in zeros, without a missing number before them.
    @Test func pushesDuringAReplacementNeverHideAGap() async {
        let stream = GPURingStream(capacity: 8, maxValue: Self.range), new = (1...8).map(Float.init), isDone = GPURingStream()
        stream.replace(with: new)
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for _ in 0..<40_000 { stream.replace(with: new) }
                isDone.push(0)
                return true
            }
            group.addTask {
                while isDone.generation == 0 { stream.push(0) }
                return true
            }
            func isWhole(_ history: [Int]) -> Bool {
                let kept = history.prefix { $0 != 0 }.count
                return history == Array((8 - kept + 1)..<9) + Array(repeating: 0, count: 8 - kept)
            }
            group.addTask {
                while isDone.generation == 0 {
                    guard isWhole(values(stream)) else { return false }
                }
                return true
            }
            group.addTask {   // The call of a frame, which never waits.
                var buffer = Array(repeating: Float(0), count: 8), known: UInt64?
                while isDone.generation == 0 {
                    guard let new = buffer.withUnsafeMutableBufferPointer({ stream.copyNormalized(into: $0, unlessGeneration: known) })
                    else { continue }
                    guard new.count == 0 && known == nil || isWhole(buffer.prefix(new.count).map { Int($0 * Self.range) })
                    else { return false }
                    known = new.generation
                }
                return true
            }
            for await result in group { #expect(result) }
        }
    }

    /// More writers than texts that the stream keeps.
    @Test func readersNeverSeeAPartOfAText() async {
        let stream = GPUNumericStream(initial: "00000000", color: ColorRGBA(r: 0, g: 0, b: 0, a: 0)), writers = 8, count = 10_000
        func isWhole(_ units: some Collection<UInt16>, _ color: ColorRGBA?) -> Bool {
            guard let first = units.first, let color else { return false }
            let digit = Float(first) - 48
            return units.count == 8 && units.allSatisfy { $0 == first } && [color.r, color.g, color.b, color.a].allSatisfy { $0 == digit }
        }
        await withTaskGroup(of: Bool.self) { group in
            for writer in 0..<writers {
                group.addTask {
                    for i in 0..<count {
                        let digit = (writer + i) % 10, part = Float(digit)
                        stream.set(String(repeating: "\(digit)", count: 8), color: ColorRGBA(r: part, g: part, b: part, a: part))
                    }
                    return true
                }
            }
            group.addTask {
                var units = Array(repeating: UInt16(0), count: 8), known: UInt64?
                for _ in 0..<count {
                    guard let new = units.withUnsafeMutableBufferPointer({ stream.copyUnits(into: $0, unlessGeneration: known) }),
                          new.count > 0 else { continue }
                    guard isWhole(units, new.colorOverride), new.generation >= known ?? 0 else { return false }
                    known = new.generation
                }
                return true
            }
            for await result in group { #expect(result) }
        }
        #expect(isWhole(Array(stream.currentText.utf16), stream.colorOverride))
        stream.set("1.5", color: nil)
        #expect(stream.currentText == "1.5" && stream.colorOverride == nil)
    }

    @Test func everyTextChangeCounts() {
        let stream = GPUNumericStream(initial: "A", maxSlots: 3)
        for (i, text) in ["B", "A", "B", "", "가나다", "B"].enumerated() {
            stream.set(text)
            stream.set(text)
            #expect(stream.currentText == text)
            #expect(stream.generation == UInt64(i + 1))
        }
    }

    /// A write at the moment when a view starts to rest must still wake it, also while another bell rests and rises all the time.
    @Test(.timeLimit(.minutes(1))) func noWriteIsMissedAtTheStartOfARest() async {
        let isDone = GPURingStream()
        let noise = Task.detached {
            await withTaskGroup(of: Void.self) { group in
                let stream = GPURingStream(), bell = ViewBell.take()
                stream.addViewer(bell)
                group.addTask { while isDone.generation == 0 { bell.rest() } }
                group.addTask { while isDone.generation == 0 { stream.push(0) } }
                await group.waitForAll()
                stream.removeViewer(bell)
                bell.giveBack()
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    let stream = GPUNumericStream(maxSlots: 8), bell = ViewBell.take(), count = 5_000
                    let (seen, sink) = AsyncStream<UInt64>.makeStream()
                    let view = Task.detached {
                        var shown: UInt64 = 0
                        while shown < count {
                            bell.rest()
                            stream.addViewer(bell)
                            if stream.generation == shown {
                                for await _ in bell.rings { break }
                            }
                            bell.rise()
                            // A ring for the write before this rest can come late. Then rest again.
                            guard stream.generation != shown else { continue }
                            shown = stream.generation
                            sink.yield(shown)
                        }
                        stream.removeViewer(bell)
                        bell.giveBack()
                    }
                    // The next write comes right after the view saw this one, while it starts to rest again.
                    var written: UInt64 = 1
                    stream.set("1")
                    for await shown in seen where shown == written {
                        if written == count { break }
                        written += 1
                        stream.set("\(written)")
                    }
                    await view.value
                }
            }
        }
        isDone.push(0)
        await noise.value
    }

    /// The first write after `rest()` rings, and only for the views of its stream.
    @Test func onlyViewsThatRestAreRung() {
        let stream = GPURingStream(), other = GPURingStream(), bell = ViewBell.take()
        defer { bell.giveBack() }
        stream.addViewer(bell)
        stream.push(1)
        // `rise()` tells if the bell still rests, so if nobody rang it.
        #expect(!bell.rise())
        bell.rest()
        other.push(1)
        #expect(bell.rise())
        bell.rest()
        stream.push(1)
        #expect(!bell.rise())
        #expect(!bell.takeFrameRequest())
        stream.removeViewer(bell)
        bell.rest()
        stream.push(1)
        #expect(bell.rise())
        bell.ring()
        #expect(bell.takeFrameRequest() && !bell.takeFrameRequest())
    }

    /// More than 64 views share places in a stream.
    @Test func aViewThatLeavesWakesTheOneWithTheSamePlace() {
        let stream = GPURingStream(), bells = (0..<130).map { _ in ViewBell.take() }
        defer { for bell in bells { bell.giveBack() } }
        #expect(Set(bells.map(ObjectIdentifier.init)).count == bells.count)
        for bell in bells {
            bell.rest()
            stream.addViewer(bell)
        }
        bells[0].rise()
        stream.removeViewer(bells[0])
        let woken = bells.dropFirst().filter { !$0.rise() }
        #expect(!woken.isEmpty && woken.count < 4)
    }
}
