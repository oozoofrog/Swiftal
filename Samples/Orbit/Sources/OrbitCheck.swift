#if targetEnvironment(simulator)
import Foundation
import Swiftal

/// The smoke run checks completed Metal work and Swiftal hit testing. Platform
/// gestures are tested separately, with the same UI and no launch argument.
@MainActor
enum OrbitCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func run(_ host: SwiftalHostView, platform: String, id: UUID) async {
        let renderer = host.metalView.renderer
        let engine = host.engine
        let result: String
        do {
            try await wait("initial scene") {
                let m = await renderer.metrics
                return m.frameCounter > 0 && m.glyphCount > 0
                    && engine.latestScene?.accessibilityNodes.first?.label == "Tidal"
            }
            // Allow an explicit Play action when Reduce Motion starts the sample paused.
            if !renderer.isAnimating { try tap("orbit.motion", in: engine) }
            let baseline = await renderer.metrics.gpuOnlyFrames
            try await wait("GPU rotation") { await renderer.metrics.gpuOnlyFrames >= baseline + 3 }
            let revision = await renderer.metrics.layoutDrivenFrames
            try tap("orbit.next", in: engine)
            try await wait("new palette") {
                let drawn = await renderer.metrics.layoutDrivenFrames
                return drawn > revision && engine.latestScene?.accessibilityNodes.first?.label == "Solar"
            }
            try tap("orbit.motion", in: engine)
            try await wait("pause") {
                !renderer.isAnimating && engine.latestScene?.accessibilityNodes.first?.value == "Paused"
            }
            try tap("orbit.motion", in: engine)
            let resume = await renderer.metrics.gpuOnlyFrames
            try await wait("resume") {
                let drawn = await renderer.metrics.gpuOnlyFrames
                return drawn > resume && renderer.isAnimating
            }
            try tap("orbit.particles", in: engine)
            try await wait("particle region") { engine.latestScene?.particleAttraction?.region != nil }
            let frame = await renderer.metrics.gpuOnlyFrames
            try tap("particles.speed", in: engine)
            try await wait("double speed") {
                let drawn = await renderer.metrics.gpuOnlyFrames
                return drawn > frame && engine.latestScene?.particleAttraction?.timing.speed == 2
            }
            try tap("particles.next", in: engine)
            try await wait("ripple") { engine.latestScene?.particleAttraction?.animation.waveAmplitude == 32 }
            let start = engine.latestScene?.particleAttraction?.pulseStart
            try tap("particles.replay", in: engine)
            try await wait("replay") { engine.latestScene?.particleAttraction?.pulseStart != start }
            try tap("particles.back", in: engine)
            try await wait("return to orbit") {
                engine.latestScene?.particleAttraction == nil && engine.latestScene?.accessibilityNodes.first?.label == "Solar"
            }
            let m = await renderer.metrics
            result = "PASS \(platform) frames=\(m.frameCounter) gpuOnly=\(m.gpuOnlyFrames) glyphs=\(m.glyphCount)"
        } catch {
            result = "FAIL \(platform) \(error)"
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        do { try result.write(to: file, atomically: true, encoding: .utf8) }
        catch { print("Failed to write Orbit result", error) }
    }

    private static func tap(_ id: String, in engine: SwiftalEngine) throws {
        guard let node = engine.latestScene?.accessibilityNodes.first(where: { $0.identifier == id }),
              engine.handleTap(at: .init(x: node.frame.midX, y: node.frame.midY)) else {
            throw Failure("Missing hit target \(id)")
        }
    }

    private static func wait(_ stage: String, until ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while await !ready() {
            guard ContinuousClock.now < deadline else { throw Failure("Timed out at \(stage)") }
            try await Task.sleep(for: .milliseconds(60))
        }
    }
}
#endif
