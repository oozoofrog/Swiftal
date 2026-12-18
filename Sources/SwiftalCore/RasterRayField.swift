/// Describes a tiled reveal in physical pixels. All times are fractions of the burst duration.
public struct RasterRayField: Equatable, Sendable {
    /// Side length of a square tile in backing pixels, from 1 through 256.
    public var tilePixels: Int
    /// Time when the first tile arrives.
    public var firstArrival: Float
    /// Time when the last tile arrives.
    public var lastArrival: Float
    /// Time each ray spends in flight, at most the first arrival time.
    public var flightDuration: Float
    /// Normalized spread of the rays.
    public var spread: Float
    /// Normalized brightness of the rays.
    public var intensity: Float
    /// Normalized length of each ray's tail.
    public var tail: Float
    /// Seed for the distribution of rays.
    public var seed: UInt32
    /// Cubic Bézier controls for the first long-axis position at each short-axis coordinate.
    public var front: SIMD4<Float> = .init(repeating: 0.5)
    /// Four emitting prism edge indices, each reduced modulo 12.
    public var edges: SIMD4<UInt32> = [0, 3, 6, 9]

    public init(tilePixels: Int, firstArrival: Float, lastArrival: Float, flightDuration: Float,
                spread: Float, intensity: Float, tail: Float, seed: UInt32) {
        self.tilePixels = tilePixels
        self.firstArrival = firstArrival
        self.lastArrival = lastArrival
        self.flightDuration = flightDuration
        self.spread = spread
        self.intensity = intensity
        self.tail = tail
        self.seed = seed
    }

    /// Returns columns and rows, including partially covered edge tiles.
    /// A nonpositive dimension contributes zero. A nonpositive tile size yields an empty grid.
    public func grid(width: Int, height: Int) -> SIMD2<Int> {
        guard tilePixels > 0 else { return .zero }
        func count(_ pixels: Int) -> Int {
            pixels > 0 ? 1 + (pixels - 1) / tilePixels : 0
        }
        return [count(width), count(height)]
    }

    /// Validate at use time so edits made after initialization are checked too.
    package var validated: RasterRayField? {
        guard (1...256).contains(tilePixels),
              flightDuration.isFinite, firstArrival.isFinite, lastArrival.isFinite,
              0 < flightDuration, flightDuration <= firstArrival,
              firstArrival < lastArrival, lastArrival <= 1,
              spread.isFinite, intensity.isFinite, tail.isFinite else { return nil }
        func unit(_ value: Float) -> Float { min(1, max(0, value)) }
        var result = self
        result.spread = unit(spread)
        result.intensity = unit(intensity)
        result.tail = unit(tail)
        for i in front.indices {
            guard front[i].isFinite else { return nil }
            result.front[i] = unit(front[i])
            result.edges[i] = edges[i] % 12
        }
        return result
    }
}
