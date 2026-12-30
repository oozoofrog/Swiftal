import Foundation
#if canImport(os)
import os
#endif

/// Thread-safe, zero-layout-invalidation ring buffer feeding live scalar series directly
/// into SwiftalMetal's GPU storage buffers (sparklines, waveforms, real-time telemetry).
public final class GPURingStream: @unchecked Sendable {
    private static let nextID = OSAllocatedUnfairLock(initialState: UInt32(1))

    public let id: UInt32
    public let capacity: Int
    private let lock = NSLock()
    private var values: ContiguousArray<Float>
    private var head: Int = 0
    private var count: Int = 0
    private var _generation: UInt64 = 0
    private var minValue: Float
    private var maxValue: Float
    private var onUpdate: (@Sendable (UInt32, UInt64) -> Void)?

    private var observers = [UUID: @Sendable (UInt32, UInt64) -> Void]()

    /// Independent subscriptions coexist with the legacy setObserver callback.
    public func addObserver(_ observer: @escaping @Sendable (UInt32, UInt64) -> Void) -> UUID {
        let token = UUID()
        lock.withLock { observers[token] = observer }
        return token
    }

    public func removeObserver(_ token: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: token) }
    }

    public init(capacity: Int = 120, minValue: Float = 0, maxValue: Float = 1) {
        let cap = max(2, capacity)
        self.capacity = cap
        self.id = Self.nextID.withLock { value in
            let assigned = value
            value &+= 1
            if value == 0 { value = 1 }
            return assigned
        }
        self.values = ContiguousArray<Float>(repeating: 0, count: cap)
        self.minValue = minValue
        self.maxValue = maxValue
    }

    public var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }

    public func setObserver(_ observer: (@Sendable (UInt32, UInt64) -> Void)?) {
        lock.lock()
        onUpdate = observer
        lock.unlock()
    }

    public func push(_ sample: Float) {
        lock.lock()
        values[head] = sample
        head = (head + 1) % capacity
        if count < capacity { count += 1 }
        _generation &+= 1
        let gen = _generation
        let callbacks = observers.values
        let observer = onUpdate
        lock.unlock()
        observer?(id, gen)
        for callback in callbacks { callback(id, gen) }
    }

    public func push<S: Sequence>(contentsOf samples: S) where S.Element == Float {
        write(samples, replacing: false)
    }

    /// Atomically replace a history (including with an empty series), notifying the renderer once.
    public func replace<S: Sequence>(with samples: S) where S.Element == Float {
        write(samples, replacing: true)
    }

    private func write<S: Sequence>(_ samples: S, replacing: Bool) where S.Element == Float {
        lock.lock()
        if replacing {
            head = 0
            count = 0
        }
        for sample in samples {
            values[head] = sample
            head = (head + 1) % capacity
            if count < capacity { count += 1 }
        }
        _generation &+= 1
        let gen = _generation
        let callbacks = observers.values
        let observer = onUpdate
        lock.unlock()
        observer?(id, gen)
        for callback in callbacks { callback(id, gen) }
    }

    /// Copies normalized [0, 1] chronological samples into `destination` without extra allocation.
    @discardableResult
    public func copyNormalized(into destination: inout [Float]) -> (count: Int, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let n = count
        if destination.count < n {
            destination = Array(repeating: 0, count: n)
        }
        let written = destination.withUnsafeMutableBufferPointer { copyLocked(into: $0) }
        return (written, _generation)
    }

    /// Writes the oldest samples first, up to the destination's capacity.
    @discardableResult
    public func copyNormalized(into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return copyLocked(into: destination)
    }

    /// Compare and copy under one lock so a concurrent push cannot mark stale samples current.
    public func copyNormalized(into destination: UnsafeMutableBufferPointer<Float>,
                               unlessGeneration generation: UInt64?) -> (count: Int, generation: UInt64)? {
        lock.withLock {
            guard generation != _generation else { return nil }
            return (copyLocked(into: destination), _generation)
        }
    }

    private func copyLocked(into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        let n = min(count, destination.count)
        let span = max(1e-6, maxValue - minValue)
        let start = (head - count + capacity) % capacity
        for i in 0..<n {
            let raw = values[(start + i) % capacity]
            let norm = (raw - minValue) / span
            destination[i] = min(1, max(0, norm))
        }
        return n
    }

    public func snapshotNormalized() -> (values: [Float], generation: UInt64) {
        var out: [Float] = []
        let (n, gen) = copyNormalized(into: &out)
        if out.count > n { out.removeLast(out.count - n) }
        return (out, gen)
    }
}

/// Thread-safe, zero-layout-invalidation fixed-slot text stream for high-frequency numeric telemetry.
///
/// Updates write UTF-16 code units into a fixed pre-allocated buffer and wake the Metal renderer directly
/// without invalidating `SwiftalEngine` layout or triggering CoreText line shaping.
public final class GPUNumericStream: @unchecked Sendable {
    private static let nextID = OSAllocatedUnfairLock(initialState: UInt32(1))

    /// Minimal numeric glyph set (`0-9`, signs, decimal, percent, degree, space).
    public static let digitsCharset = "0123456789.,-+−%° "

    /// Telemetry glyph set covering digits, punctuation, units, and ASCII letters.
    public static let telemetryCharset = "0123456789.,-+−%°/: —–·•~ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

    public let id: UInt32
    public let maxSlots: Int
    private let lock = NSLock()
    private var units: ContiguousArray<UInt16>
    private var length: Int = 0
    private var _colorOverride: ColorRGBA?
    private var _generation: UInt64 = 0
    private var observers = [UUID: @Sendable (UInt32, UInt64) -> Void]()

    public init(initial: String = "", maxSlots: Int = 8, color: ColorRGBA? = nil) {
        let cap = max(1, maxSlots)
        self.maxSlots = cap
        self.id = Self.nextID.withLock { value in
            let assigned = value
            value &+= 1
            if value == 0 { value = 1 }
            return assigned
        }
        var storage = ContiguousArray<UInt16>(repeating: 0, count: cap)
        var n = 0
        for codeUnit in initial.utf16 {
            if n >= cap { break }
            storage[n] = codeUnit
            n += 1
        }
        self.units = storage
        self.length = n
        self._colorOverride = color
    }

    public var generation: UInt64 {
        lock.withLock { _generation }
    }

    public var currentText: String {
        lock.withLock {
            guard length > 0 else { return "" }
            return units.withUnsafeBufferPointer { buf in
                String(utf16CodeUnits: buf.baseAddress!, count: length)
            }
        }
    }

    public var colorOverride: ColorRGBA? {
        lock.withLock { _colorOverride }
    }

    public func addObserver(_ observer: @escaping @Sendable (UInt32, UInt64) -> Void) -> UUID {
        let token = UUID()
        lock.withLock { observers[token] = observer }
        return token
    }

    public func removeObserver(_ token: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: token) }
    }

    /// Replaces the displayed text (truncated to `maxSlots` UTF-16 code units) and optional color override.
    /// Does nothing if both the code units and color override are unchanged.
    public func set(_ text: String, color: ColorRGBA? = nil) {
        lock.lock()
        var n = 0
        var changed = (_colorOverride != color)
        for codeUnit in text.utf16 {
            if n >= maxSlots { break }
            if n >= length || units[n] != codeUnit {
                units[n] = codeUnit
                changed = true
            }
            n += 1
        }
        if n != length {
            length = n
            changed = true
        }
        guard changed else {
            lock.unlock()
            return
        }
        _colorOverride = color
        _generation &+= 1
        let gen = _generation
        let callbacks = Array(observers.values)
        lock.unlock()
        for callback in callbacks { callback(id, gen) }
    }

    /// Compare and copy under one lock so a concurrent `set` cannot mark stale code units current.
    public func copyUnits(
        into destination: UnsafeMutableBufferPointer<UInt16>,
        unlessGeneration generation: UInt64?
    ) -> (count: Int, colorOverride: ColorRGBA?, generation: UInt64)? {
        lock.withLock {
            guard generation != _generation else { return nil }
            let n = min(length, destination.count)
            for i in 0..<n {
                destination[i] = units[i]
            }
            return (n, _colorOverride, _generation)
        }
    }
}
