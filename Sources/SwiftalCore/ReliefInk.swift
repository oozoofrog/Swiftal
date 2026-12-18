/// A world-space ink pattern on mesh triangles. Vertex emissive values supply
/// the local weight. Use prelit vertices to keep lighting independent of that weight.
public struct ReliefInk: Equatable, Sendable {
    public enum Pattern: Int, CaseIterable, Sendable {
        case descending = 1
        case ascending = 2
        case counterflow = 3
    }

    /// Motion of screen-space glyphs when `glyphOverlay` is enabled.
    public enum GlyphMotion: Equatable, Sendable {
        /// Move glyphs in the direction specified by `pattern`.
        case stream
        /// Keep symbols, gaps and alpha fixed. A fraction of cells (`activity`)
        /// brighten independently and intermittently by the selected `intensity`.
        /// Both values are clamped to 0...1 at render time. Nonfinite values become zero.
        case anchored(activity: Float = 0.5, intensity: Float = 0.7)
        /// A fraction of marks move independently within their own cell.
        /// No brightness or symbol modulation. Maximum travel is less than one stroke.
        case tremor(activity: Float = 0.15, intensity: Float = 0.7)
    }

    public var pattern: Pattern
    public var center: SIMD2<Float>
    /// Positive pattern scale in world units.
    public var unit: Float
    /// Pattern intensity, clamped to 0...1 at render time.
    public var amount: Float
    public var animated: Bool
    /// Only the moving marks write color and depth. Vertex alpha thins out
    /// the marks, preserving the scene behind the gaps.
    public var particlesOnly: Bool = false

    /// Paint monospaced hexadecimal and Hangul jamo marks in screen space.
    /// The frontmost surface supplies occupancy (emissive × alpha × amount)
    /// and RGB. The cell width is in points. This overlay paints at the mesh's
    /// declaration, independently of earlier scene depth. Gaps preserve the scene.
    public var glyphOverlay: Bool = false

    /// Optional translucent support for glyphs on the frontmost triangles.
    /// When set, emissive controls glyph occupancy on its own. Vertex alpha
    /// masks the surface between glyphs. Zero keeps the same marks without
    /// the surface. Nil retains the original emissive × alpha occupancy.
    public var glyphSurfaceOpacity: Float? = nil

    package var surfaceOpacity: Float? {
        guard glyphOverlay, let opacity = glyphSurfaceOpacity, opacity.isFinite else { return nil }
        return min(1, max(0, opacity))
    }

    /// Only affects `glyphOverlay`. Anchored glyphs ignore `pattern` and retain
    /// their base color when animation is disabled or Reduce Motion is enabled.
    public var glyphMotion: GlyphMotion = .stream

    /// A zero pair still selects anchored geometry, with no color changes.
    package var anchoredParameters: SIMD2<Float>? {
        guard glyphOverlay else { return nil }
        func normalized(_ value: Float) -> Float { value.isFinite ? min(1, max(0, value)) : 0 }
        switch glyphMotion {
        case .stream: return nil
        case let .anchored(activity, intensity), let .tremor(activity, intensity):
            return [normalized(activity), normalized(intensity)]
        }
    }

    public init(pattern: Pattern, center: SIMD2<Float>, unit: Float, amount: Float, animated: Bool) {
        self.pattern = pattern
        self.center = center
        self.unit = unit
        self.amount = amount
        self.animated = animated
    }

    /// Fixed screen-space glyphs with transparent gaps and independent highlights.
    /// Supply the grid center and cell width in points. `amount` controls occupancy,
    /// `activity` selects eligible cells and `intensity` scales their highlights.
    public static func anchoredGlyphs(center: SIMD2<Float>, unit: Float, amount: Float = 1,
                                      animated: Bool = true, activity: Float = 0.5,
                                      intensity: Float = 0.7) -> Self {
        var ink = Self(pattern: .counterflow, center: center, unit: unit, amount: amount, animated: animated)
        ink.particlesOnly = true
        ink.glyphOverlay = true
        ink.glyphMotion = .anchored(activity: activity, intensity: intensity)
        return ink
    }

    package var isEnabled: Bool {
        unit.isFinite && unit > 0 && amount.isFinite && amount > 0 && center.x.isFinite && center.y.isFinite
    }
}
