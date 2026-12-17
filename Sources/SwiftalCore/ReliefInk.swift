/// A world-space ink pattern on mesh triangles. Vertex emissive values supply
/// the local weight. Use prelit vertices to keep lighting independent of that weight.
public struct ReliefInk: Equatable, Sendable {
    public enum Pattern: Int, CaseIterable, Sendable {
        case descending = 1
        case ascending = 2
        case counterflow = 3
    }

    public var pattern: Pattern
    public var center: SIMD2<Float>
    /// Positive pattern scale in world units.
    public var unit: Float
    /// Pattern intensity, clamped to 0...1 at render time.
    public var amount: Float
    public var animated: Bool

    public init(pattern: Pattern, center: SIMD2<Float>, unit: Float, amount: Float, animated: Bool) {
        self.pattern = pattern
        self.center = center
        self.unit = unit
        self.amount = amount
        self.animated = animated
    }

    package var isEnabled: Bool {
        unit.isFinite && unit > 0 && amount.isFinite && amount > 0 && center.x.isFinite && center.y.isFinite
    }
}
