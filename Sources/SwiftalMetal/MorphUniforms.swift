import SwiftalCore

struct MorphUniforms {
    let frame, clip, phase, split, motion, gather, color, accent, geometry, options: SIMD4<Float>

    init(_ effect: ParticleMorph, _ marker: RenderPrimitive, _ time: Double, reduced: Bool) {
        func finite(_ value: Float, _ range: ClosedRange<Float>, _ fallback: Float) -> Float {
            value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
        }
        frame = marker.frame.vector
        clip = marker.clipRect.vector
        phase = reduced ? .zero : effect.phase(at: time)
        let weights = effect.weights(at: time)
        split = weights.split
        motion = weights.motion
        gather = weights.gather
        color = effect.color.simd
        accent = effect.accent.simd
        let scale = min(frame.z * 0.39 / effect.extent.x, frame.w * 0.28 / effect.extent.y)
        let radius = finite(effect.radius, 0...100, 0)
        geometry = [scale, radius > 0 ? radius : min(4, max(0.6, scale * 0.57)), marker.opacity, Float(marker.scrollGroup)]
        options = [finite(effect.turns, -12...12, 1), finite(effect.spread, 0...2, 1),
                   finite(effect.stagger, 0...0.95, 0.58), finite(effect.elasticity, 0...2, 1)]
    }
}
