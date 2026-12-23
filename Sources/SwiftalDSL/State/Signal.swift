import SwiftalCore

/// Main-actor reactive value.
///
/// Reads performed while `SwiftalEngine` evaluates a view tree are tracked automatically; mutating the
/// signal afterwards schedules a coalesced background rebuild of every engine that read it.
///
/// - In `body`, a `ViewBuilder` closure or a `Canvas`, `value` is the value from the start of the running pass.
///   All signals come from the same moment, so a pass never mixes old and new state.
/// - On the main actor, `value` reads and writes the current value.
/// - Anywhere else, and for a write in `body`, `value` stops the process. This includes other threads and tasks
///   that `body` starts. To write from there, hop first: `Task { @MainActor in count.value += 1 }`.
///
/// Usable directly (`let count = Signal(0); count.value += 1`) or as a property wrapper on a long-lived
/// model / root view (`@Signal var count = 0`, `$count` is the signal itself).
@propertyWrapper
public final class Signal<Value: Sendable>: Sendable {
    package let key = SignalKey()
    /// A pass cannot ask the main actor, so it reads the value of a signal without a write here. The first write
    /// releases this value. Passes that run at that time still need it, so `SignalStore` keeps it for them.
    private unowned let initial: ValueCell<Value>
    @MainActor private var initialOwner: ValueCell<Value>?
    /// The current value after the first write.
    @MainActor private var written: Value?
    /// Number of writes so far.
    @MainActor public private(set) var version: UInt64 = 0
    /// `SignalStore` collects the current value at the next snapshot.
    @MainActor private var isPending = false
    @MainActor private var nextToken: UInt32 = 0
    @MainActor private var observers: [UInt32: @MainActor @Sendable (Value) -> Void] = [:]

    public init(_ initialValue: Value) {
        let cell = ValueCell(initialValue)
        initial = cell
        initialOwner = cell
    }

    public convenience init(wrappedValue: Value) {
        self.init(wrappedValue)
    }

    @MainActor deinit {
        if version > 0 { SignalStore.forget(key) }
    }

    /// Tracked read / notifying write.
    public var value: Value {
        get {
            guard let domain = LayoutDomain.current else { return current }
            return value(in: domain.assumeIsolated { [key] in $0.read(key) })
        }
        set {
            MainActor.assumeIsolated {
                var value = newValue
                write { swap(&$0, &value) }
                // The release of the old value can read or write this signal.
                withExtendedLifetime(value) {}
            }
        }
    }

    public var wrappedValue: Value {
        get { value }
        set { value = newValue }
    }

    public var projectedValue: Signal<Value> { self }

    /// Untracked read (does not subscribe the current engine pass).
    public func peek() -> Value {
        guard let domain = LayoutDomain.current else { return current }
        return value(in: domain.assumeIsolated { [key] in $0.signals[key] })
    }

    private var current: Value {
        MainActor.assumeIsolated { written ?? initial.value }
    }

    private func value(in cell: (any SignalCell)?) -> Value {
        guard let cell else { return initial.value }
        // Only this signal has the key of the cell, so the type always matches.
        return unsafeDowncast(cell, to: ValueCell<Value>.self).value
    }

    /// Read-modify-write; observers are notified once, after the change.
    ///
    /// Changes the value in place, without a copy, unless a pass runs or the client holds another reference to it.
    @MainActor
    public func update(_ mutate: (inout Value) -> Void) {
        // The compiler only warns about a call from a Dispatch closure.
        MainActor.preconditionIsolated("Write a Signal on the main actor")
        write(mutate)
    }

    @MainActor
    private func write(_ change: (inout Value) -> Void) {
        if let cell = initialOwner {
            SignalStore.keepForRunningPasses(cell)
            written = cell.value
            initialOwner = nil
        }
        if !isPending {
            isPending = true
            SignalStore.collect(self)
        }
        change(&written!)
        version &+= 1
        let newValue = written!
        for observer in observers.values { observer(newValue) }
    }

    /// Calls `handler` after every write until the subscription is cancelled.
    @MainActor @discardableResult
    public func subscribe(_ handler: @escaping @MainActor @Sendable (Value) -> Void) -> SignalSubscription {
        MainActor.preconditionIsolated("Subscribe to a Signal on the main actor")
        let token = nextToken
        nextToken &+= 1
        observers[token] = handler
        return SignalSubscription { [weak self] in
            // The handler can own an object that cancels another subscription when it is released.
            let handler = self?.observers.removeValue(forKey: token)
            withExtendedLifetime(handler) {}
        }
    }
}

/// Handle returned by `Signal.subscribe(_:)`. Not cancelled on deinit — call `cancel()` explicitly.
@MainActor
public final class SignalSubscription {
    private var onCancel: (@MainActor @Sendable () -> Void)?

    init(_ onCancel: @escaping @MainActor @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        MainActor.preconditionIsolated("Cancel a SignalSubscription on the main actor")
        onCancel?()
        onCancel = nil
    }
}

// MARK: - Dependency tracking

private final class ValueCell<Value: Sendable>: Sendable {
    let value: Value

    init(_ value: Value) { self.value = value }
}

@MainActor
private protocol PendingSignal: AnyObject {
    func takePending() -> any SignalCell
}

extension Signal: PendingSignal {
    fileprivate func takePending() -> any SignalCell {
        isPending = false
        return ValueCell(written!)
    }
}

/// Tells an engine when a signal that its scene shows changes. The signals do not know the engine, so a publish costs
/// the main actor the same for any number of signals.
@MainActor
final class SignalTracker {
    private var onChange: (@MainActor () -> Void)?
    /// The signals that the published scene read.
    private var dependencies: Set<SignalKey> = []
    /// From the snapshot of a pass until the engine has published or dropped its result.
    private var isPassRunning = false
    /// Signals written during that time. The reads of the pass show if they matter.
    private var writes: Set<SignalKey> = []
    /// Initial values replaced during that time. The pass can still read them.
    private var replaced: [any SignalCell] = []
    /// `onChange` was called after the last snapshot, so another pass comes and sees every write until then.
    private var isStale = false

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        SignalStore.trackers.append(self)
    }

    func stop() {
        SignalStore.trackers.removeAll { $0 === self }
    }

    /// Returns the values for a pass. Every call needs a call of `endPass`.
    func beginPass() -> [SignalKey: any SignalCell] {
        precondition(!isPassRunning, "An engine runs one pass at a time")
        isPassRunning = true
        SignalStore.runningPasses += 1
        isStale = false
        return SignalStore.snapshot()
    }

    /// `reads` are the signals that the pass read, or nil if the engine drops its result.
    func endPass(publishing reads: Set<SignalKey>?) {
        if let reads {
            dependencies = reads
            if !isStale, !writes.isDisjoint(with: reads) { reportChange() }
        }
        writes.removeAll(keepingCapacity: true)
        isPassRunning = false
        SignalStore.runningPasses -= 1
        let replaced = replaced
        self.replaced = []
        withExtendedLifetime(replaced) {}
        // The next pass of a stale engine starts at once and replaces the values itself.
        if !isStale { SignalStore.dropReplacedValues() }
    }

    fileprivate func signalChanged(_ key: SignalKey) {
        guard !isStale else { return }
        if dependencies.contains(key) {
            reportChange()
        } else if isPassRunning {
            writes.insert(key)
        }
    }

    fileprivate func keepForRunningPass(_ cell: any SignalCell) {
        if isPassRunning { replaced.append(cell) }
    }

    private func reportChange() {
        isStale = true
        onChange?()
    }
}

/// The value of every written signal. A pass can read a signal that no engine knows yet, so it takes them all.
///
/// A value can own an engine or a signal, whose release calls `forget`. Release values only after the change to `cells`.
@MainActor
enum SignalStore {
    private struct Pending {
        weak var signal: (any PendingSignal)?
    }

    private static var cells: [SignalKey: any SignalCell] = [:]
    /// Written since the last snapshot. Collecting them late keeps a write cheap.
    private static var pending: [SignalKey: Pending] = [:]
    fileprivate static var trackers: [SignalTracker] = []
    fileprivate static var runningPasses = 0

    /// Call it for the first write after a snapshot. Until the next one, further writes change nothing here.
    fileprivate static func collect<Value>(_ signal: Signal<Value>) {
        let key = signal.key
        pending[key] = Pending(signal: signal)
        // The signal becomes the only owner of its value. A running pass shares the table, so this would copy it.
        if runningPasses == 0 { cells[key] = nil }
        for tracker in trackers { tracker.signalChanged(key) }
    }

    fileprivate static func keepForRunningPasses(_ cell: any SignalCell) {
        for tracker in trackers { tracker.keepForRunningPass(cell) }
    }

    fileprivate static func forget(_ key: SignalKey) {
        let value = cells.removeValue(forKey: key)
        pending[key] = nil
        withExtendedLifetime(value) {}
    }

    /// Releases the values that were replaced while passes ran.
    fileprivate static func dropReplacedValues() {
        guard !pending.isEmpty, runningPasses == 0 else { return }
        let replaced = pending.keys.map { cells.removeValue(forKey: $0) }
        withExtendedLifetime(replaced) {}
    }

    fileprivate static func snapshot() -> [SignalKey: any SignalCell] {
        guard !pending.isEmpty else { return cells }
        var replaced: [(any PendingSignal, (any SignalCell)?)] = []
        replaced.reserveCapacity(pending.count)
        for (key, entry) in pending {
            guard let signal = entry.signal else { continue }
            replaced.append((signal, cells.updateValue(signal.takePending(), forKey: key)))
        }
        pending.removeAll(keepingCapacity: true)
        withExtendedLifetime(replaced) {}
        return cells
    }
}
