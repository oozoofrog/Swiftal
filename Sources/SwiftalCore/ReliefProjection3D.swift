/// Perspective behind a relief surface, with orthographic artwork on the surface.
/// The optical axis passes through the origin and positive Z faces the viewer.
public struct ReliefProjection3D: Sendable, Equatable {
    private let planeZ: Float
    private let focalLength: Float
    private let transitionDepth: Float

    /// A nonfinite plane defaults to zero. An invalid focal length defaults to one
    /// model unit. Nonpositive or nonfinite transition depths produce a hard edge.
    public init(planeZ: Float, focalLength: Float, transitionDepth: Float) {
        self.planeZ = planeZ.isFinite ? planeZ : 0
        self.focalLength = focalLength.isFinite && focalLength > 0 ? focalLength : 1
        self.transitionDepth = transitionDepth.isFinite && transitionDepth > 0 ? transitionDepth : 0
    }

    /// Blend surface shading with flatness. Positions behind the surface retain
    /// their original Z. Nonfinite coordinates fall back to the surface origin per axis.
    public func project(_ point: SIMD3<Float>) -> (position: SIMD3<Float>, scale: Float, flatness: Float) {
        let x = point.x.isFinite ? point.x : 0
        let y = point.y.isFinite ? point.y : 0
        guard point.z.isFinite, point.z < planeZ else {
            return (SIMD3(x, y, planeZ), 1, 1)
        }
        // Widen before subtraction so even opposite finite Float extremes stay finite.
        let depth = Double(planeZ) - Double(point.z)
        let focal = Double(focalLength)
        let scale = Float(focal / (focal + depth))
        let t = transitionDepth > 0 ? max(0, 1 - depth / Double(transitionDepth)) : 0
        return (SIMD3(x * scale, y * scale, point.z), scale, Float(t * t * (3 - 2 * t)))
    }
}
