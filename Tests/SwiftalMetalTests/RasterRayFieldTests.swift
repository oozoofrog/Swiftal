import SwiftalCore
import Testing

struct RasterRayFieldTests {
    private let field = RasterRayField(tilePixels: 4, firstArrival: 0.25, lastArrival: 0.875,
                                       flightDuration: 0.125, spread: 0.3, intensity: 0.8,
                                       tail: 0.5, seed: .max)

    @Test func fieldIsOptionalAndIndependentOfDrawing() {
        var transition = ParticleAttraction.PrismTransition(extent: 80, contacts: .zero)
        #expect(transition.rayField == nil)
        #expect(transition.drawing == nil)
        #expect(field.front == SIMD4<Float>(repeating: 0.5))
        #expect(field.edges == [0, 3, 6, 9])
        #expect(field.validated == field)

        transition.drawing = .scan
        let original = transition
        transition.rayField = field
        #expect(transition != original)
        #expect(transition.drawing == .scan)
        transition.rayField = nil
        #expect(transition == original)
    }

    @Test func gridCountsPhysicalPixelsAndPartialEdges() {
        // The same 101 × 59 point viewport at 1× and 2×.
        #expect(field.grid(width: 101, height: 59) == [26, 15])
        #expect(field.grid(width: 202, height: 118) == [51, 30])
        #expect(field.grid(width: 100, height: 60) == [25, 15])
        #expect(field.grid(width: 1, height: 0) == [1, 0])
        #expect(field.grid(width: .min, height: 5) == [0, 2])
        #expect(field.grid(width: .max, height: -1) == [Int.max / 4 + 1, 0])
    }

    @Test func tileSizeBoundsAndExtremeDimensions() {
        var value = field
        value.tilePixels = 1
        #expect(value.validated == value)
        #expect(value.grid(width: .max, height: 1) == [Int.max, 1])
        value.tilePixels = 256
        #expect(value.validated == value)
        #expect(value.grid(width: 256, height: .max) == [1, Int.max / 256 + 1])
        for size in [Int.min, -1, 0, 257, Int.max] {
            value.tilePixels = size
            #expect(value.validated == nil)
            if size <= 0 { #expect(value.grid(width: .max, height: .min) == .zero) }
        }
    }

    @Test func flightCanStartAtZeroAndLastArrivalCanMeetTheDeadline() {
        var value = field
        value.flightDuration = value.firstArrival
        value.lastArrival = 1
        #expect(value.validated == value)
        for duration: Float in [-1, 0, value.firstArrival.nextUp] {
            value.flightDuration = duration
            #expect(value.validated == nil)
        }
        value = field
        for end: Float in [value.firstArrival.nextDown, value.firstArrival, Float(1).nextUp] {
            value.lastArrival = end
            #expect(value.validated == nil)
        }
    }

    @Test func nonfiniteParametersAreRejectedBeforeClamping() {
        let controls: [WritableKeyPath<RasterRayField, Float>] = [
            \.firstArrival, \.lastArrival, \.flightDuration, \.spread, \.intensity, \.tail
        ]
        for bad in [Float.nan, Float.infinity, -Float.infinity] {
            for control in controls {
                var value = field
                value[keyPath: control] = bad
                #expect(value.validated == nil)
            }
            for lane in field.front.indices {
                var value = field
                value.front[lane] = bad
                #expect(value.validated == nil)
            }
        }
    }

    @Test func validationNormalizesACopyAndPreservesTheSeed() throws {
        var value = field
        value.spread = -2
        value.intensity = 3
        value.tail = 2
        value.front = [-1, 0.75, 0.25, 2]
        value.edges = [11, 12, 25, .max]
        let result = try #require(value.validated)
        #expect(result.spread == 0 && result.intensity == 1 && result.tail == 1)
        #expect(result.front == [0, 0.75, 0.25, 1])
        #expect(result.edges == [11, 0, 1, 3])
        #expect(result.seed == UInt32.max)
        #expect(result.validated == result)
        #expect(value.front.x == -1 && value.edges.y == 12)
    }
}
