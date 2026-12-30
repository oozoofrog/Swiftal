#if os(Windows)
import Foundation
import Dispatch

package final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    package init(initialState: State) { state = initialState }

    package func withLock<T>(_ body: (inout State) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    package func withLockUnchecked<T>(_ body: (inout State) throws -> T) rethrows -> T {
        try withLock(body)
    }
}

func CACurrentMediaTime() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e9
}
#endif
