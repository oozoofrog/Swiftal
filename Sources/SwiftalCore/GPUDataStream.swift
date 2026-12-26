import Foundation
import Synchronization

// The one file with atomics. Any thread writes a stream and the thread of a view reads it, also while the main thread is
// busy or the shared thread pool is full. No actor can take a write without a wait, and one write through an `AsyncStream`
// costs over a hundred times as much. Each type below keeps these rules:
// - A writer takes a number first. Its content carries that number, so a reader sees which places belong together, and a
//   writer that was held up never replaces newer content.
// - Nobody waits for a writer. A reader leaves out content that is not complete yet.
// - A writer counts its change after the content. A reader reads the count before the content.

/// Places for 32 bits each, with the number of the write that filled them.
private final class NumberedPlaces: @unchecked Sendable {
    enum Content { case missing, sample(UInt32, isStart: Bool) }

    private let places: UnsafeMutablePointer<Atomic<UInt64>>
    let count: Int

    init(count: Int) {
        self.count = count
        places = .allocate(capacity: count)
        // One lap behind the first writes: older than all of them, also when the labels start again at 0.
        for i in 0..<count { (places + i).initialize(to: Atomic(UInt64(Self.label(UInt64(i) &- UInt64(count))) << 32)) }
    }

    deinit {
        places.deinitialize(count: count)
        places.deallocate()
    }

    /// The upper half of a place: 31 bits of the number and a free bit for the start of a new history.
    private static func label(_ number: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: (number &+ 1) << 1) }

    func store(_ bits: UInt32, at place: Int, number: UInt64, isStart: Bool = false) {
        let label = Self.label(number)
        let new = UInt64(label | (isStart ? 1 : 0)) << 32 | UInt64(bits)
        var old = places[place].load(ordering: .relaxed)
        while Int32(bitPattern: label &- UInt32(truncatingIfNeeded: old >> 32) & ~1) > 0 {
            let result = places[place].weakCompareExchange(expected: old, desired: new, successOrdering: .releasing,
                                                           failureOrdering: .relaxed)
            if result.exchanged { return }
            old = result.original
        }
    }

    func load(_ place: Int, number: UInt64) -> Content {
        let value = places[place].load(ordering: .acquiring), found = UInt32(truncatingIfNeeded: value >> 32)
        guard found & ~1 == Self.label(number) else { return .missing }
        return .sample(UInt32(truncatingIfNeeded: value), isStart: found & 1 == 1)
    }
}

/// Wakes the thread of a view that rests until one of its streams changes. The process keeps every bell, so a writer can
/// ring one whose view just went away. That only costs its next view a look at its streams.
package final class ViewBell: Sendable {
    private static let first = ViewBell(bit: 1)
    /// Never less than the bells that rest. Most writes come while no view rests. Then they need only this.
    private static let resting = Atomic<Int>(0)

    package let rings: AsyncStream<Void>
    private let sink: AsyncStream<Void>.Continuation
    /// The place of this bell in `StreamViewers`. More than 64 views share places.
    fileprivate let bit: UInt64
    private let isTaken = Atomic<Bool>(false)
    /// Odd while the bell rests. Only the view starts a rest.
    private let rests = Atomic<UInt64>(0)
    private let wantsFrame = Atomic<Bool>(false)
    /// Set once. `AtomicLazyReference` does the same, but the thread sanitizer cannot check it.
    private let next = Atomic<Unmanaged<ViewBell>?>(nil)

    private init(bit: UInt64) {
        self.bit = bit
        (rings, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// A bell that no other view has. Give it back when nobody reads `rings` any more.
    package static func take() -> ViewBell {
        var bell = first
        while bell.isTaken.exchange(true, ordering: .acquiringAndReleasing) {
            bell = bell.following ?? bell.append()
        }
        return bell
    }

    private var following: ViewBell? { next.load(ordering: .acquiring)?.takeUnretainedValue() }

    private func append() -> ViewBell {
        let new = Unmanaged.passRetained(ViewBell(bit: bit << 1 | bit >> 63))
        guard let other = next.compareExchange(expected: nil, desired: new, ordering: .acquiringAndReleasing).original
        else { return new.takeUnretainedValue() }
        new.release()
        return other.takeUnretainedValue()
    }

    package func giveBack() {
        rise()
        _ = takeFrameRequest()
        isTaken.store(false, ordering: .releasing)
    }

    /// Asks the view for a frame.
    package func ring() {
        wantsFrame.store(true, ordering: .releasing)
        sink.yield()
    }

    /// True once after `ring()`. A ring of a stream alone does not ask for a frame.
    package func takeFrameRequest() -> Bool { wantsFrame.exchange(false, ordering: .acquiringAndReleasing) }

    /// From now on a write to a stream of this view rings. After this call, add the bell to the streams and then look at
    /// their changes once more: a write that this look misses finds the bell.
    package func rest() {
        let number = rests.load(ordering: .relaxed)
        guard number & 1 == 0 else { return }
        // Before the rest starts, so another bell that rises meanwhile does not hide this one.
        Self.resting.wrappingAdd(1, ordering: .sequentiallyConsistent)
        rests.store(number &+ 1, ordering: .sequentiallyConsistent)
    }

    /// Ends a rest. False if a write ended it before.
    @discardableResult
    package func rise() -> Bool { end(rest: rests.load(ordering: .sequentiallyConsistent)) }

    private func end(rest number: UInt64) -> Bool {
        guard number & 1 == 1, rests.compareExchange(expected: number, desired: number &+ 1,
                                                     ordering: .sequentiallyConsistent).exchanged else { return false }
        Self.resting.wrappingSubtract(1, ordering: .sequentiallyConsistent)
        return true
    }

    /// The first write of a rest rings and ends the rest.
    fileprivate static func ringResting(_ viewers: UInt64) {
        guard viewers != 0, resting.load(ordering: .sequentiallyConsistent) != 0 else { return }
        var bell: ViewBell? = first
        while let current = bell {
            let number = current.rests.load(ordering: .sequentiallyConsistent)
            if current.bit & viewers != 0, number & 1 == 1 {
                // The ring first: if this thread stops here, the next write rings too. The number keeps a late thread from
                // ending a newer rest.
                current.sink.yield()
                _ = current.end(rest: number)
            }
            bell = current.following
        }
    }
}

/// Counts the changes of one stream and knows its views.
private final class StreamChanges: Sendable {
    private let count = Atomic<UInt64>(0)
    private let viewers = Atomic<UInt64>(0)

    var current: UInt64 { count.load(ordering: .sequentiallyConsistent) }

    /// Call it after the content is in its places.
    func add() {
        count.wrappingAdd(1, ordering: .sequentiallyConsistent)
        ViewBell.ringResting(viewers.load(ordering: .sequentiallyConsistent))
    }

    func addViewer(_ bell: ViewBell) {
        guard viewers.load(ordering: .sequentiallyConsistent) & bell.bit == 0 else { return }
        viewers.bitwiseOr(bell.bit, ordering: .sequentiallyConsistent)
    }

    /// Another view with the same place loses it too. It wakes and adds itself again when it rests.
    func removeViewer(_ bell: ViewBell) {
        viewers.bitwiseAnd(~bell.bit, ordering: .sequentiallyConsistent)
        ViewBell.ringResting(bell.bit)
    }
}

/// Live values that a view shows without a layout pass.
package protocol LiveStream: AnyObject, Sendable {
    var generation: UInt64 { get }
    /// Repeat it after each `ViewBell.rest()`.
    func addViewer(_ bell: ViewBell)
    func removeViewer(_ bell: ViewBell)
}

/// Thread-safe, zero-layout-invalidation ring buffer feeding live scalar series directly
/// into SwiftalMetal's GPU storage buffers (sparklines, waveforms, real-time telemetry).
public final class GPURingStream: LiveStream {
    private static let nextID = Atomic<UInt32>(1)

    public let id: UInt32
    public let capacity: Int
    private let minValue, span: Float
    /// Two histories with their marks: while a new one comes in, the old one stays complete.
    private let samples: NumberedPlaces
    /// The next number, for a sample or for the mark before a new history.
    private let end = Atomic<UInt64>(1)
    /// The mark of the newest history that came in completely. All numbers up to it are out of date.
    private let start = Atomic<UInt64>(0)
    private let changes = StreamChanges()

    public init(capacity: Int = 120, minValue: Float = 0, maxValue: Float = 1) {
        self.capacity = max(2, capacity)
        var id: UInt32
        repeat { id = Self.nextID.wrappingAdd(1, ordering: .relaxed).oldValue } while id == 0
        self.id = id
        samples = NumberedPlaces(count: 2 * (self.capacity + 1))
        self.minValue = minValue
        span = max(1e-6, maxValue - minValue)
    }

    /// Increases by one with each call of `push` and `replace`.
    public var generation: UInt64 { changes.current }

    package func addViewer(_ bell: ViewBell) { changes.addViewer(bell) }
    package func removeViewer(_ bell: ViewBell) { changes.removeViewer(bell) }

    public func push(_ sample: Float) {
        store(sample, number: end.wrappingAdd(1, ordering: .relaxed).oldValue)
        changes.add()
    }

    /// Appends the samples next to each other, also while other threads write. A frame can already show a part of them.
    public func push<S: Sequence>(contentsOf samples: S) where S.Element == Float {
        let kept = Array(samples).suffix(capacity)
        store(kept, first: end.wrappingAdd(UInt64(kept.count), ordering: .relaxed).oldValue)
        changes.add()
    }

    /// Atomically replace a history (including with an empty series), notifying the renderer once.
    /// Samples that other threads push meanwhile can show up together with the new history.
    public func replace<S: Sequence>(with samples: S) where S.Element == Float {
        let kept = Array(samples).suffix(capacity)
        let mark = end.wrappingAdd(UInt64(kept.count) + 1, ordering: .relaxed).oldValue
        store(0, number: mark, isStart: true)
        store(kept, first: mark + 1)
        start.max(mark, ordering: .releasing)
        changes.add()
    }

    private func store(_ samples: ArraySlice<Float>, first: UInt64) {
        var number = first
        for sample in samples {
            store(sample, number: number)
            number += 1
        }
    }

    private func store(_ sample: Float, number: UInt64, isStart: Bool = false) {
        samples.store(sample.bitPattern, at: Int(number % UInt64(samples.count)), number: number, isStart: isStart)
    }

    /// Calls `body` with the newest complete history, oldest sample first. Nil if writers work on so many samples at the
    /// same moment that older ones had to go.
    private func withHistory<R>(_ body: (UnsafeBufferPointer<Float>) -> R) -> R? {
        withUnsafeTemporaryAllocation(of: Float.self, capacity: capacity) { history in
            let window = UInt64(samples.count)
            // Again when writers passed the reader meanwhile. The limit keeps a frame from waiting for them.
            search: for _ in 0..<100 {
                // The start first: the end is then never before it.
                let start = start.load(ordering: .acquiring)
                var number = end.load(ordering: .acquiring)
                let oldest = max(start + 1, number > window ? number - window : 0)
                // A missing sample can belong to a new history. Its mark is then at most one capacity before it.
                var lastMark = UInt64.max
                var filled = 0
                // From the newest sample back: whoever sees a sample of a new history also sees the mark before it.
                while number > oldest && (filled < capacity || number > lastMark) {
                    number -= 1
                    guard case .sample(let bits, let isStart) = samples.load(Int(number % window), number: number) else {
                        lastMark = number > UInt64(capacity) ? number - UInt64(capacity) : 0
                        continue
                    }
                    if isStart {
                        // This history is not complete yet, so the one before it still counts. Or it is complete since a moment.
                        if self.start.load(ordering: .acquiring) != start { continue search }
                        filled = 0
                        lastMark = .max
                    } else if filled < capacity {
                        filled += 1
                        history[capacity - filled] = Float(bitPattern: bits)
                    }
                }
                if number == start + 1 || filled == capacity && number <= lastMark, end.load(ordering: .acquiring) - number <= window {
                    return body(UnsafeBufferPointer(rebasing: history[(capacity - filled)...]))
                }
            }
            return nil
        }
    }

    /// Copies normalized [0, 1] chronological samples into `destination`.
    @discardableResult
    public func copyNormalized(into destination: inout [Float]) -> (count: Int, generation: UInt64) {
        let generation = generation
        while true {
            if let count = withHistory({ history in
                if destination.count < history.count { destination = Array(repeating: 0, count: history.count) }
                return destination.withUnsafeMutableBufferPointer { normalize(history, into: $0) }
            }) { return (count, generation) }
        }
    }

    /// Writes the oldest samples first, up to the destination's capacity.
    @discardableResult
    public func copyNormalized(into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        while true {
            if let count = withHistory({ normalize($0, into: destination) }) { return count }
        }
    }

    /// The samples are at least as new as the returned generation, so a concurrent push never marks stale samples current.
    public func copyNormalized(into destination: UnsafeMutableBufferPointer<Float>,
                               unlessGeneration known: UInt64?) -> (count: Int, generation: UInt64)? {
        let generation = generation
        guard known != generation else { return nil }
        if let count = withHistory({ normalize($0, into: destination) }) { return (count, generation) }
        // A frame does not wait. The first writer that finishes counts a change, so the caller comes again.
        return known == nil ? (0, generation) : nil
    }

    private func normalize(_ history: UnsafeBufferPointer<Float>, into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        let count = min(history.count, destination.count)
        for i in 0..<count { destination[i] = min(1, max(0, (history[i] - minValue) / span)) }
        return count
    }

    public func snapshotNormalized() -> (values: [Float], generation: UInt64) {
        var values = [Float]()
        let generation = copyNormalized(into: &values).generation
        return (values, generation)
    }
}

/// Thread-safe, zero-layout-invalidation fixed-slot text stream for high-frequency numeric telemetry.
///
/// Updates write UTF-16 code units into a fixed pre-allocated buffer and wake the Metal renderer directly
/// without invalidating `SwiftalEngine` layout or triggering CoreText line shaping.
public final class GPUNumericStream: LiveStream {
    private static let nextID = Atomic<UInt32>(1)

    /// Minimal numeric glyph set (`0-9`, signs, decimal, percent, degree, space).
    public static let digitsCharset = "0123456789.,-+−%° "

    /// Telemetry glyph set covering digits, punctuation, units, and ASCII letters.
    public static let telemetryCharset = "0123456789.,-+−%°/: —–·•~ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

    public let id: UInt32
    public let maxSlots: Int

    /// The newest texts. A reader finds a complete one as long as fewer threads than this write at the same moment.
    private static let texts = 4
    /// One text: length and color flag, four color parts, then two UTF-16 code units in each word.
    private let wordCount: Int
    private let words: NumberedPlaces
    private let end = Atomic<UInt64>(1)
    private let changes = StreamChanges()

    public init(initial: String = "", maxSlots: Int = 8, color: ColorRGBA? = nil) {
        self.maxSlots = max(1, maxSlots)
        var id: UInt32
        repeat { id = Self.nextID.wrappingAdd(1, ordering: .relaxed).oldValue } while id == 0
        self.id = id
        wordCount = 5 + (self.maxSlots + 1) / 2
        words = NumberedPlaces(count: Self.texts * wordCount)
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: wordCount) { content in
            encode(initial, color, into: content)
            store(content, number: 0)
        }
    }

    /// Increases by one with each `set` that changes the text or the color.
    public var generation: UInt64 { changes.current }

    package func addViewer(_ bell: ViewBell) { changes.addViewer(bell) }
    package func removeViewer(_ bell: ViewBell) { changes.removeViewer(bell) }

    public var currentText: String {
        while true {
            if let text = withNewest({ content in
                withUnsafeTemporaryAllocation(of: UInt16.self, capacity: maxSlots) { units in
                    String(decoding: units[..<Self.decode(content, into: units)], as: UTF16.self)
                }
            }) { return text }
        }
    }

    public var colorOverride: ColorRGBA? {
        while true {
            if let color = withNewest({ Self.color(of: $0) }) { return color }
        }
    }

    /// Replaces the displayed text (truncated to `maxSlots` UTF-16 code units) and optional color override.
    /// Does nothing if both the code units and color override are unchanged.
    public func set(_ text: String, color: ColorRGBA? = nil) {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: wordCount) { content in
            encode(text, color, into: content)
            if withNewest({ $0.elementsEqual(content) }) == true { return }
            store(content, number: end.wrappingAdd(1, ordering: .relaxed).oldValue)
            changes.add()
        }
    }

    /// The code units are at least as new as the returned generation, so a concurrent `set` never marks stale ones current.
    public func copyUnits(
        into destination: UnsafeMutableBufferPointer<UInt16>,
        unlessGeneration known: UInt64?
    ) -> (count: Int, colorOverride: ColorRGBA?, generation: UInt64)? {
        let generation = generation
        guard known != generation else { return nil }
        if let newest = withNewest({ (Self.decode($0, into: destination), Self.color(of: $0), generation) }) { return newest }
        // Writers work on every text. The first of them that finishes counts a change, so the caller comes again.
        return known == nil ? (0, nil, generation) : nil
    }

    private func encode(_ text: String, _ color: ColorRGBA?, into content: UnsafeMutableBufferPointer<UInt32>) {
        content.initialize(repeating: 0)
        var count = 0
        for unit in text.utf16.prefix(maxSlots) {
            content[5 + count / 2] |= UInt32(unit) << (count % 2 == 0 ? 0 : 16)
            count += 1
        }
        content[0] = UInt32(count) << 1 | (color == nil ? 0 : 1)
        guard let color else { return }
        (content[1], content[2]) = (color.r.bitPattern, color.g.bitPattern)
        (content[3], content[4]) = (color.b.bitPattern, color.a.bitPattern)
    }

    private static func decode(_ content: UnsafeMutableBufferPointer<UInt32>,
                               into units: UnsafeMutableBufferPointer<UInt16>) -> Int {
        let count = min(Int(content[0] >> 1), units.count)
        for i in 0..<count { units[i] = UInt16(truncatingIfNeeded: content[5 + i / 2] >> (i % 2 == 0 ? 0 : 16)) }
        return count
    }

    private static func color(of content: UnsafeMutableBufferPointer<UInt32>) -> ColorRGBA? {
        guard content[0] & 1 == 1 else { return nil }
        return ColorRGBA(r: Float(bitPattern: content[1]), g: Float(bitPattern: content[2]),
                         b: Float(bitPattern: content[3]), a: Float(bitPattern: content[4]))
    }

    private func store(_ content: UnsafeMutableBufferPointer<UInt32>, number: UInt64) {
        let first = Int(number % UInt64(Self.texts)) * wordCount
        for i in 0..<wordCount { words.store(content[i], at: first + i, number: number) }
    }

    /// Calls `body` with the newest text that is complete. Nil if writers work on all of them.
    private func withNewest<R>(_ body: (UnsafeMutableBufferPointer<UInt32>) -> R) -> R? {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: wordCount) { content in
            let end = end.load(ordering: .acquiring)
            for age in 1...min(end, UInt64(Self.texts)) where load(number: end - age, into: content) { return body(content) }
            return nil
        }
    }

    private func load(number: UInt64, into content: UnsafeMutableBufferPointer<UInt32>) -> Bool {
        let first = Int(number % UInt64(Self.texts)) * wordCount
        for i in 0..<wordCount {
            guard case .sample(let bits, _) = words.load(first + i, number: number) else { return false }
            content.initializeElement(at: i, to: bits)
        }
        return true
    }
}
