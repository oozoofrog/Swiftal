import Foundation
#if canImport(os)
import os
#endif
import SwiftalCore
import SwiftalDSL

// On Windows the main dispatch queue can run on a worker thread in swift-testing.
#if os(Windows)
private final class MainQueueProbe: @unchecked Sendable {
    static let shared = MainQueueProbe()
    let key = DispatchSpecificKey<Bool>()
    private init() { DispatchQueue.main.setSpecific(key: key, value: true) }
}
#endif

func isMainExecutionContext() -> Bool {
    #if os(Windows)
    DispatchQueue.getSpecific(key: MainQueueProbe.shared.key) == true
    #else
    pthread_main_np() != 0
    #endif
}

/// Deterministic measurer: 8 pt per character, 16 pt line height, wraps on `maxWidth`.
struct FixedMeasurer: TextMeasurer {
    func measure(_ text: String, font: FontSpec, maxWidth: Float?) -> Size2D {
        let width = Float(text.count) * 8
        if let maxWidth, maxWidth > 0, width > maxWidth {
            return Size2D(width: maxWidth, height: 16 * (width / maxWidth).rounded(.up))
        }
        return Size2D(width: width, height: 16)
    }
}

/// Records submitted scenes / registered streams and the threads they arrived on.
final class MockConsumer: SwiftalSceneConsumer {
    struct State: Sendable {
        var scenes: [RenderScene] = []
        var streamIDs: [UInt32] = []
        var submittedOnMain: [Bool] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func submit(scene: RenderScene) {
        let onMain = isMainExecutionContext()
        state.withLock {
            $0.scenes.append(scene)
            $0.submittedOnMain.append(onMain)
        }
    }

    func registerStream(_ stream: GPURingStream) {
        state.withLock { $0.streamIDs.append(stream.id) }
    }

    var snapshot: State { state.withLock { $0 } }
}

/// Thread-safe append-only log for tap / hover / thread probes.
final class Log<Element: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [Element]())

    func append(_ element: Element) {
        storage.withLock { $0.append(element) }
    }

    var entries: [Element] { storage.withLock { $0 } }
}

func makeEngine<V: SwiftalView>(
    _ view: V,
    consumer: (any SwiftalSceneConsumer)? = nil,
    viewport: Size2D = Size2D(width: 800, height: 600)
) -> SwiftalEngine {
    SwiftalEngine(root: view, consumer: consumer, measurer: FixedMeasurer(), viewport: viewport)
}

func render<V: SwiftalView>(_ view: V, viewport: Size2D = Size2D(width: 800, height: 600)) -> RenderScene {
    makeEngine(view, viewport: viewport).buildSceneSync()
}

func rect(_ x: Float, _ y: Float, _ width: Float, _ height: Float) -> Rect2D {
    Rect2D(x: x, y: y, width: width, height: height)
}

/// Fixed-size filled block used throughout the layout tests.
func block(_ width: Float, _ height: Float, _ fill: ColorRGBA = .white) -> some SwiftalView {
    RoundedRect(cornerRadius: 0, fill: fill).frame(width: width, height: height)
}
