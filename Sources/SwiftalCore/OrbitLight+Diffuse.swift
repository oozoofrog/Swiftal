#if canImport(simd)
import simd
#endif

extension ParticleAttraction.OrbitLight {
    /// Bake a diffuse point light into a vertex color. Supply the vertex,
    /// surface normal and light source in the same coordinate space.
    /// Emission alpha scales the light. The result keeps ambient alpha.
    public func diffuseColor(at position: SIMD3<Float>, normal: SIMD3<Float>, source: SIMD3<Float>,
                             radius: Float, strength: Float, mask: Float = 1) -> ColorRGBA {
        guard radius.isFinite, radius > 0, strength.isFinite, mask.isFinite,
              ambient.r.isFinite, ambient.g.isFinite, ambient.b.isFinite, ambient.a.isFinite,
              emission.r.isFinite, emission.g.isFinite, emission.b.isFinite, emission.a.isFinite
        else { return ambient }

        func unit(_ value: Float) -> Double { Double(min(1, max(0, value))) }
        let power = unit(strength) * unit(mask) * unit(emission.a)
        guard power > 0 else { return ambient }

        // Widen before subtracting or squaring. Even the product of two
        // squared Float vector lengths fits in Double.
        let ray = SIMD3<Double>(source) - SIMD3<Double>(position)
        let n = SIMD3<Double>(normal)
        let d2 = simd_dot(ray, ray)
        let n2 = simd_dot(n, n)
        let r2 = Double(radius) * Double(radius)
        guard d2 > 0, d2 < r2, n2.isFinite, n2 > 0 else { return ambient }

        let facing = simd_dot(n, ray)
        guard facing > 0 else { return ambient }
        let cosine = min(1, facing / (n2 * d2).squareRoot())
        let falloff = 1 - d2 / r2
        let f = power * cosine * falloff * falloff
        guard f > 0 else { return ambient }

        func channel(_ base: Float, _ light: Float) -> Float {
            let a = Double(base), b = Double(light)
            return Float(((1 - f) * a * a + f * b * b).squareRoot())
        }
        return ColorRGBA(r: channel(ambient.r, emission.r), g: channel(ambient.g, emission.g),
                         b: channel(ambient.b, emission.b), a: ambient.a)
    }
}
