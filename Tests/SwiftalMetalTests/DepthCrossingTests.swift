import SwiftalCore
import Testing

struct DepthCrossingTests {
    private let original = ParticleAttraction.PrismTransition(extent: 80, contacts: .zero)

    @Test func crossingIsOptInAndPreservesTheWakeSetting() {
        var transition = original
        #expect(transition.depthCrossing == nil)
        #expect(transition.validatedDepthCrossing == nil)
        transition.contactWake = true
        let wakeOnly = transition
        let crossing = SIMD4<Float>(0.3, 0.8, -12, 6)
        transition.depthCrossing = crossing
        #expect(transition != wakeOnly)
        #expect(transition.validatedDepthCrossing == crossing)
        #expect(transition.contactWake)
        transition.depthCrossing = nil
        #expect(transition == wakeOnly)
        #expect(transition.validatedDepthCrossing == nil)
    }

    @Test func acceptsInclusiveTimeBoundsAndOrderedDepthsOnEitherSide() {
        var transition = original
        let valid: [SIMD4<Float>] = [[0, 1, -10, 10], [0, 0.5, -9, -2], [0.5, 1, 2, 9]]
        for crossing in valid {
            transition.depthCrossing = crossing
            #expect(transition.validatedDepthCrossing == crossing)
        }
    }

    @Test func rejectsInvalidIntervalsWithoutClampingOrReordering() {
        var transition = original
        transition.contactWake = true
        let invalid: [SIMD4<Float>] = [
            [-0.1, 1, -1, 1], [0, Float(1).nextUp, -1, 1],
            [0.5, 0.5, -1, 1], [0.8, 0.2, -1, 1],
            [0, 1, 2, 2], [0, 1, 2, -2]
        ]
        for crossing in invalid {
            transition.depthCrossing = crossing
            #expect(transition.validatedDepthCrossing == nil)
            #expect(transition.depthCrossing == crossing)
            #expect(transition.contactWake)
        }
    }

    @Test func rejectsNonfiniteValuesInEveryComponent() {
        var transition = original
        let valid = SIMD4<Float>(0, 1, -1, 1)
        for i in valid.indices {
            for invalid in [Float.nan, Float.infinity, -Float.infinity] {
                var crossing = valid
                crossing[i] = invalid
                transition.depthCrossing = crossing
                #expect(transition.validatedDepthCrossing == nil)
            }
        }
    }
}
