extension TaskPriority {
    /// Layout passes and the consumers of their events run at `userInteractive`. `Task {}`, `.high` and
    /// `.userInitiated` reach 25 at most, so client work at those levels cannot take the shared threads first.
    package static let interactive = TaskPriority(rawValue: 33)
}

/// Identity of a signal. Every snapshot retains the key, so a new signal never takes the identity of a dead one.
package final class SignalKey: Hashable, Sendable {
    package init() {}
    package static func == (a: SignalKey, b: SignalKey) -> Bool { a === b }
    package func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// Holds one value of a signal, and never changes.
package typealias SignalCell = AnyObject & Sendable

/// Everything a layout pass mutates. Each engine owns one domain, so its passes never touch the main thread.
package actor LayoutDomain {
    package let text = TextCaches()
    /// Every written signal at the start of the running pass. Empty between passes, because a retained
    /// snapshot keeps dead values alive and makes the next write copy the table.
    package var signals: [SignalKey: any SignalCell] = [:]
    package var reads: Set<SignalKey> = []
    package var revision: UInt64 = 0
    /// Element counts of the previous pass. The next one is likely to need the same room.
    package var lastCounts = (primitives: 0, textRuns: 0, reads: 0)
    package var isRunning = false
    /// The results that the engine still holds, by revision. The release of a result takes time in proportion to the
    /// tree. The domain is always the last owner, so the main thread does it only if it releases the engine itself.
    package var results: [UInt64: any Sendable] = [:]

    package init() {}

    /// Tracked read in the running pass. Returns nil for a signal that was not written before the pass.
    package func read(_ key: SignalKey) -> (any SignalCell)? {
        reads.insert(key)
        return signals[key]
    }

    /// A class, because every read copies the task local value.
    private final class Pass: Sendable {
        /// Only the task of the pass uses it, and the domain outlives the pass. A task that `body` started can hold this
        /// value much longer, and must not keep the last scene alive.
        unowned let domain: LayoutDomain
        let identity: Int?
        /// The identity comes from the task's address. This handle keeps the address from being used again
        /// while a task that `body` started still holds a copy of this value.
        let task: any Sendable

        init(domain: LayoutDomain, identity: Int?, task: any Sendable) {
            self.domain = domain
            self.identity = identity
            self.task = task
        }
    }

    @TaskLocal private static var pass: Pass?

    /// The domain whose pass is running the caller, or nil. A task that `body` starts inherits the task local
    /// value, but it runs outside the pass, so the task has to match too.
    package static var current: LayoutDomain? {
        guard let pass, pass.identity == currentTask else { return nil }
        return pass.domain
    }

    private static var currentTask: Int? { withUnsafeCurrentTask { $0?.hashValue } }

    /// Runs `operation` as the pass of this domain. `task` is the handle of the calling task.
    package func withPass<Output: Sendable>(in task: some Sendable, _ operation: () async -> Output) async -> Output {
        let pass = Pass(domain: self, identity: Self.currentTask, task: task)
        return await Self.$pass.withValue(pass) { await operation() }
    }
}
