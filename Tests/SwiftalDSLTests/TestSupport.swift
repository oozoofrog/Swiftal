import Foundation
import SwiftalCore
import SwiftalDSL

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

/// Records what the engine sends, in order, and the threads it arrived on.
final class MockConsumer: SwiftalSceneConsumer {
    enum Call: Equatable {
        case begin, end
        case submit(revision: UInt64)
        case camera(String)
    }

    private(set) var scenes: [RenderScene] = []
    private(set) var streamIDs: [UInt32] = []
    private(set) var submittedOnMain: [Bool] = []
    private(set) var calls: [Call] = []

    func beginUpdate() { calls.append(.begin) }
    func endUpdate() { calls.append(.end) }

    func submit(scene: RenderScene) {
        scenes.append(scene)
        submittedOnMain.append(pthread_main_np() != 0)
        calls.append(.submit(revision: scene.revision))
    }

    func registerStream(_ stream: GPURingStream) { streamIDs.append(stream.id) }

    func setCamera3D(_ camera: Camera3D, forViewport id: String) { calls.append(.camera(id)) }
}

/// Append-only log for handlers and callbacks.
@MainActor
final class Log<Element: Sendable> {
    private(set) var entries: [Element] = []

    nonisolated init() {}

    func append(_ element: Element) { entries.append(element) }
}

/// Append-only log for `body`, which runs off the main actor.
final class BodyLog<Element: Sendable>: Sendable {
    private let (stream, continuation) = AsyncStream.makeStream(of: Element.self)

    func append(_ element: Element) { continuation.yield(element) }

    /// Ends the log and returns its entries. Read it once, when no pass runs.
    func finish() async -> [Element] {
        continuation.finish()
        return await stream.reduce(into: []) { $0.append($1) }
    }
}

/// Holds passes at a known point, so a test decides what happens while a pass runs.
final class Gate: Sendable {
    private let pipe = Pipe()
    private let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)

    /// Call it in `body`: reports the arrival and blocks the pass until `open`.
    func pass() {
        arrived.yield()
        _ = try? pipe.fileHandleForReading.read(upToCount: 1)
    }

    /// Lets `passes` passes through, also ones that arrive later.
    func open(_ passes: Int = 1) {
        try? pipe.fileHandleForWriting.write(contentsOf: Data(count: passes))
    }

    /// Waits until the next pass has reached the gate.
    func arrival() async {
        for await _ in arrivals { return }
    }
}

@MainActor
func makeEngine<V: SwiftalView>(
    _ view: V,
    consumer: (any SwiftalSceneConsumer)? = nil,
    viewport: Size2D = Size2D(width: 800, height: 600)
) -> SwiftalEngine {
    SwiftalEngine(root: view, consumer: consumer, measurer: FixedMeasurer(), viewport: viewport)
}

@MainActor
func render<V: SwiftalView>(_ view: V, viewport: Size2D = Size2D(width: 800, height: 600)) async -> RenderScene {
    await makeEngine(view, viewport: viewport).buildScene()
}

func rect(_ x: Float, _ y: Float, _ width: Float, _ height: Float) -> Rect2D {
    Rect2D(x: x, y: y, width: width, height: height)
}

/// Fixed-size filled block used throughout the layout tests.
func block(_ width: Float, _ height: Float, _ fill: ColorRGBA = .white) -> some SwiftalView {
    RoundedRect(cornerRadius: 0, fill: fill).frame(width: width, height: height)
}
