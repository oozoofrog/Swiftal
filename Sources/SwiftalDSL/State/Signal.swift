import Foundation
import SwiftalCore
#if canImport(os)
import os
#endif

/// Thread-safe reactive value.
///
/// Reads performed while `SwiftalEngine` evaluates a view tree are tracked automatically; mutating the
/// signal from **any** thread afterwards schedules a coalesced background rebuild of every engine that
/// read it — the main thread is never involved.
///
/// Usable directly (`let count = Signal(0); count.value += 1`) or as a property wrapper on a long-lived
/// model / root view (`@Signal var count = 0`, `$count` is the signal itself).
@propertyWrapper
public final class Signal<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var value: Value
        var version: UInt64 = 0
        var nextToken: UInt64 = 1
        var observers: [UInt64: @Sendable (Value) -> Void] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(_ initialValue: Value) {
        state = OSAllocatedUnfairLock(initialState: State(value: initialValue))
    }

    public convenience init(wrappedValue: Value) {
        self.init(wrappedValue)
    }

    /// Tracked read / notifying write.
    public var value: Value {
        get {
            DependencyTracking.recorder?.record(self)
            return state.withLock { $0.value }
        }
        set {
            let observers = state.withLock { state -> [@Sendable (Value) -> Void] in
                state.value = newValue
                state.version &+= 1
                return Array(state.observers.values)
            }
            for observer in observers { observer(newValue) }
        }
    }

    public var wrappedValue: Value {
        get { value }
        set { value = newValue }
    }

    public var projectedValue: Signal<Value> { self }

    /// Number of writes so far.
    public var version: UInt64 {
        state.withLock { $0.version }
    }

    /// Untracked read (does not subscribe the current engine pass).
    public func peek() -> Value {
        state.withLock { $0.value }
    }

    /// Atomic read-modify-write; observers are notified once, outside the lock.
    public func update(_ mutate: (inout Value) -> Void) {
        let (newValue, observers) = state.withLockUnchecked { state -> (Value, [@Sendable (Value) -> Void]) in
            mutate(&state.value)
            state.version &+= 1
            return (state.value, Array(state.observers.values))
        }
        for observer in observers { observer(newValue) }
    }

    /// Calls `handler` (on the mutating thread) after every write until the subscription is cancelled.
    @discardableResult
    public func subscribe(_ handler: @escaping @Sendable (Value) -> Void) -> SignalSubscription {
        let token = addObserver(handler)
        return SignalSubscription { [weak self] in self?.removeObserver(token) }
    }

    fileprivate func addObserver(_ handler: @escaping @Sendable (Value) -> Void) -> UInt64 {
        state.withLock { state in
            let token = state.nextToken
            state.nextToken &+= 1
            state.observers[token] = handler
            return token
        }
    }

    fileprivate func removeObserver(_ token: UInt64) {
        _ = state.withLock { $0.observers.removeValue(forKey: token) }
    }
}

/// Handle returned by `Signal.subscribe(_:)`. Not cancelled on deinit — call `cancel()` explicitly.
public final class SignalSubscription: Sendable {
    private let onCancel: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(_ onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = OSAllocatedUnfairLock(initialState: onCancel)
    }

    public func cancel() {
        let action = onCancel.withLock { state -> (@Sendable () -> Void)? in
            defer { state = nil }
            return state
        }
        action?()
    }
}

// MARK: - Dependency tracking

/// Type-erased invalidation hook used by the engine's automatic dependency tracking.
protocol InvalidationSource: AnyObject, Sendable {
    func addInvalidationObserver(_ handler: @escaping @Sendable () -> Void) -> UInt64
    func removeInvalidationObserver(_ token: UInt64)
}

extension Signal: InvalidationSource {
    func addInvalidationObserver(_ handler: @escaping @Sendable () -> Void) -> UInt64 {
        addObserver { _ in handler() }
    }

    func removeInvalidationObserver(_ token: UInt64) {
        removeObserver(token)
    }
}

/// Collects the signals read during one engine pass. Only touched on the engine's layout queue.
final class DependencyRecorder: @unchecked Sendable {
    private(set) var sources: [ObjectIdentifier: any InvalidationSource] = [:]
    private let onFirstRead: (any InvalidationSource) -> Void

    init(onFirstRead: @escaping (any InvalidationSource) -> Void) {
        self.onFirstRead = onFirstRead
    }

    func record(_ source: any InvalidationSource) {
        let key = ObjectIdentifier(source)
        guard sources[key] == nil else { return }
        sources[key] = source
        onFirstRead(source)
    }
}

enum DependencyTracking {
    @TaskLocal static var recorder: DependencyRecorder?
}
