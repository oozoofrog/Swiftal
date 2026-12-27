import Foundation
import QuartzCore

// The only file of Swiftal that uses a thread and a run loop. Each view needs one: work on the shared pool stops when
// other tasks fill it, and then no frame comes. No lock and no Dispatch here.

/// Runs the jobs of one `RenderCore` on one thread. The display link of the view attaches to the same run loop.
final class RunLoopExecutor: NSObject, SerialExecutor {
    private final class Box<Value>: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
    /// Foundation documents `perform(_:on:with:waitUntilDone:)` and `cancel()` for calls from other threads.
    private struct Handle: @unchecked Sendable { let thread: Thread }
    private let handle: Handle
    /// Core Foundation documents that any thread can call `CFRunLoop` functions.
    private struct Loop: @unchecked Sendable { let ref: CFRunLoop }

    init(name: String) {
        // The thread does not hold the executor, so the last reference to the executor ends the thread.
        let thread = Thread {
            // Keeps `run(mode:before:)` blocked while no display link is attached.
            RunLoop.current.add(Port(), forMode: .default)
            while !Thread.current.isCancelled {
                autoreleasepool { _ = RunLoop.current.run(mode: .default, before: .distantFuture) }
            }
        }
        thread.name = name
        thread.qualityOfService = .userInteractive
        handle = Handle(thread: thread)
        super.init()
        thread.start()
    }

    /// Every waiting job retains the executor, so no job can come after this.
    deinit {
        handle.thread.cancel()
        // `run(mode:before:)` returns only after an input source fires.
        Box(()).perform(#selector(NSObject.isProxy), on: handle.thread, with: nil, waitUntilDone: false)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        perform(#selector(runJob(_:)), on: handle.thread, with: Box(UnownedJob(job)), waitUntilDone: false)
    }

    @objc private func runJob(_ box: NSObject) {
        (box as! Box<UnownedJob>).value.runSynchronously(on: asUnownedSerialExecutor())
    }

    /// Calls `body` on the thread after everything that was sent before.
    func post(_ body: @escaping @Sendable () -> Void) {
        perform(#selector(call(_:)), on: handle.thread, with: Box(body), waitUntilDone: false)
    }

    /// For values that nobody waits for. Any thread can call the result: the thread of the view runs the body when it works
    /// again, but does not wake for it, because a wake costs ten times as much. Call this on the thread itself.
    func makeQuietPost() -> @Sendable (_ body: @escaping @Sendable () -> Void) -> Void {
        checkIsolated()
        let loop = Loop(ref: CFRunLoopGetCurrent())
        return { CFRunLoopPerformBlock(loop.ref, CFRunLoopMode.defaultMode.rawValue, $0) }
    }

    @objc private func call(_ box: NSObject) { (box as! Box<@Sendable () -> Void>).value() }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { UnownedSerialExecutor(ordinary: self) }
    func checkIsolated() { precondition(Thread.current === handle.thread, "Not on the render thread") }
}

/// Keeps the nonisolated parts of a task on the thread of the view too. `AsyncStream.next()` is such a part: without
/// this it resumes on the shared pool, and a view shows no frame while other tasks fill the pool.
final class RenderTaskExecutor: TaskExecutor {
    private let thread: RunLoopExecutor
    init(_ thread: RunLoopExecutor) { self.thread = thread }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        thread.post { [self] in job.runSynchronously(on: asUnownedTaskExecutor()) }
    }
}

/// The layer and the display link of one window. The main actor creates both and then hands them to the render thread:
/// `RenderCore` alone attaches, changes and invalidates the link and takes drawables from the layer.
struct RenderSurface: Equatable, @unchecked Sendable {
    let layer: CAMetalLayer
    let link: CADisplayLink

    @MainActor
    init(view: SwiftalMetalView, layer: CAMetalLayer, core: RenderCore) {
        self.layer = layer
        let target = LinkTarget(core)
        #if os(macOS)
        link = view.displayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
        #else
        link = CADisplayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
        #endif
    }

    func attach() {
        link.isPaused = true
        link.add(to: .current, forMode: .default)
    }
}

/// The link retains it until `invalidate()`.
private final class LinkTarget: NSObject {
    private let core: RenderCore
    init(_ core: RenderCore) { self.core = core }

    @objc func tick(_ link: CADisplayLink) {
        let due = link.timestamp, target = link.targetTimestamp
        core.assumeIsolated { $0.tick(due: due, target: target) }
    }
}
