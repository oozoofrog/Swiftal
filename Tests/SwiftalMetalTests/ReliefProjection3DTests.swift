import SwiftalCore
import Testing

struct ReliefProjection3DTests {
    @Test func projectsBehindAndFlattensAtThePlane() {
        let projection = ReliefProjection3D(planeZ: 3, focalLength: 8, transitionDepth: 4)
        let far = projection.project([10, -6, -5])
        #expect(far.position == [5, -3, -5])
        #expect(far.scale == 0.5)
        #expect(far.flatness == 0)
        for z: Float in [3, Float(3).nextUp, 100] {
            let surface = projection.project([10, -6, z])
            #expect(surface.position == [10, -6, 3])
            #expect(surface.scale == 1)
            #expect(surface.flatness == 1)
        }
    }

    @Test func smoothstepOnlyBlendsWithinTransitionDepth() {
        let projection = ReliefProjection3D(planeZ: 0, focalLength: 4, transitionDepth: 4)
        let expected: [Float] = [0, 0, 0.15625, 0.5, 0.84375, 1, 1]
        for (i, z) in (-5...1).enumerated() {
            let value = projection.project([0, 0, Float(z)])
            #expect(value.flatness == expected[i])
            #expect(value.position.z == Float(min(z, 0)))
        }
    }

    @Test func degenerateAndExtremeInputsStayFinite() {
        for bad: Float in [0, -1, .nan, .infinity, -.infinity] {
            let projection = ReliefProjection3D(planeZ: .nan, focalLength: bad, transitionDepth: bad)
            let behind = projection.project([2, 4, -1])
            #expect(behind.position == [1, 2, -1])
            #expect(behind.flatness == 0)
            let surface = projection.project([.infinity, .nan, -.infinity])
            #expect(surface.position == .zero)
            #expect(surface.flatness == 1)
        }
        let limit = Float.greatestFiniteMagnitude
        let projection = ReliefProjection3D(planeZ: limit, focalLength: limit, transitionDepth: limit)
        let result = projection.project([3, 6, -limit])
        #expect(result.position == [1, 2, -limit])
        #expect(result.scale == 1 / Float(3))
        #expect(result.flatness == 0)
    }
}
