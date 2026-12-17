import SwiftalCore
import Testing

struct OrbitLightTests {
    private let light = ParticleAttraction.OrbitLight(
        ambient: ColorRGBA(r: 0.2, g: 0.4, b: 0.8, a: 0.37),
        emission: ColorRGBA(r: 1, g: 0.6, b: 0.1, a: 0.5)
    )

    @Test func interpolatesSquaredChannelsAndPreservesAmbientAlpha() {
        // A 3-4-5 ray and a non-unit normal give cosine 4/5.
        // The blend fraction is 0.5 × 0.25 × 0.5 × 0.8 × 0.75² = 0.028125.
        let color = light.diffuseColor(at: [7, -4, 1], normal: [0, 2, 0], source: [10, 0, 1],
                                       radius: 10, strength: 0.5, mask: 0.25)
        #expect(abs(color.r - Float(0.067).squareRoot()) < 1e-6)
        #expect(abs(color.g - Float(0.165625).squareRoot()) < 1e-6)
        #expect(abs(color.b - Float(0.62228125).squareRoot()) < 1e-6)
        #expect(color.a == light.ambient.a)
    }

    @Test func clampsEachControlBeforeMultiplication() {
        var lamp = ParticleAttraction.OrbitLight(ambient: .black, emission: .white)
        func sample(_ strength: Float, _ mask: Float = 1) -> ColorRGBA {
            lamp.diffuseColor(at: .zero, normal: [0, 0, 2], source: [0, 0, 1],
                              radius: 2, strength: strength, mask: mask)
        }
        #expect(sample(1).r == 0.75)
        #expect(sample(2, 0.25).r == 0.375)
        #expect(sample(0.25, 2).r == 0.375)
        lamp.emission.a = 2
        #expect(sample(0.25).r == 0.375)
        lamp.emission.a = -1
        #expect(sample(1) == lamp.ambient)
    }

    @Test func unlitAndDegenerateInputsReturnTheOriginalAmbient() {
        let base = light.ambient
        func sample(position: SIMD3<Float> = .zero, normal: SIMD3<Float> = [0, 0, 1],
                    source: SIMD3<Float> = [0, 0, 1], radius: Float = 2,
                    strength: Float = 1, mask: Float = 1) -> ColorRGBA {
            light.diffuseColor(at: position, normal: normal, source: source,
                               radius: radius, strength: strength, mask: mask)
        }
        #expect(sample(normal: .zero) == base)
        #expect(sample(normal: [0, 0, -1]) == base)
        #expect(sample(normal: [1, 0, 0]) == base)
        #expect(sample(position: [0, 0, 1]) == base)
        #expect(sample(radius: 1) == base)
        #expect(sample(radius: 0.5) == base)
        for value: Float in [0, -1, .infinity, -.infinity, .nan] {
            #expect(sample(radius: value) == base)
            #expect(sample(strength: value) == base)
            #expect(sample(mask: value) == base)
        }
        for value: Float in [.infinity, -.infinity, .nan] {
            #expect(sample(position: [value, 0, 0]) == base)
            #expect(sample(normal: [0, value, 1]) == base)
            #expect(sample(source: [0, 0, value]) == base)
            var invalid = light
            invalid.emission.a = value
            #expect(invalid.diffuseColor(at: .zero, normal: [0, 0, 1], source: [0, 0, 1],
                                         radius: 2, strength: 1) == base)
            invalid = light
            invalid.emission.b = value
            #expect(invalid.diffuseColor(at: .zero, normal: [0, 0, 1], source: [0, 0, 1],
                                         radius: 2, strength: 1) == base)
        }
    }

    @Test func extremeFiniteInputsPreserveTheLightRatio() {
        let large = Float.greatestFiniteMagnitude
        let lamp = ParticleAttraction.OrbitLight(ambient: .black,
                                                emission: ColorRGBA(r: 1, g: large, b: 0))
        for scale in [large, Float.leastNormalMagnitude * 8] {
            let color = lamp.diffuseColor(at: .zero, normal: [scale, scale, 0],
                                          source: [scale / 4, scale / 4, 0], radius: scale, strength: 1)
            #expect(abs(color.r - 0.875) < 1e-6)
            #expect(color.g.isFinite && abs(color.g / large - 0.875) < 1e-6)
            #expect(color.b == 0)
        }
        let distant = lamp.diffuseColor(at: [-large, 0, 0], normal: [1, 0, 0],
                                        source: [large, 0, 0], radius: large, strength: 1)
        #expect(distant == lamp.ambient)
    }
}
