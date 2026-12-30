import Foundation
#if canImport(simd)
import simd
#endif

// MARK: - World convention
//
// A `Viewport3D` world is measured in viewport points: `x` grows right, `y` grows down (as in every
// Swiftal 2D coordinate) and `z` grows toward the viewer. The plane `z == 0` under
// `Camera3D.standard2D` maps 1:1 onto the viewport's points, so a flat layout is its own rest pose.
// World coordinates are local to the viewport: `(0, 0, 0)` is the viewport's top-leading corner.

extension simd_float4x4 {
    @inline(__always)
    package static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(t.x, t.y, t.z, 1)))
    }

    @inline(__always)
    package static func scaling(_ s: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(diagonal: SIMD4(s.x, s.y, s.z, 1))
    }

    /// `Ry(yaw) * Rx(pitch) * Rz(roll)`: roll first, then pitch, then yaw.
    /// Positive pitch tilts the top edge (smaller `y`) away from the viewer; positive yaw sends the
    /// trailing edge (larger `x`) away from the viewer.
    package static func rotation(euler e: SIMD3<Float>) -> simd_float4x4 {
        let (sx, cx) = (sin(e.x), cos(e.x))
        let (sy, cy) = (sin(e.y), cos(e.y))
        let (sz, cz) = (sin(e.z), cos(e.z))
        let rx = simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, cx, sx, 0), SIMD4(0, -sx, cx, 0), SIMD4(0, 0, 0, 1)))
        let ry = simd_float4x4(columns: (SIMD4(cy, 0, -sy, 0), SIMD4(0, 1, 0, 0), SIMD4(sy, 0, cy, 0), SIMD4(0, 0, 0, 1)))
        let rz = simd_float4x4(columns: (SIMD4(cz, sz, 0, 0), SIMD4(-sz, cz, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
        return ry * rx * rz
    }
}

@inline(__always)
private func lerp<T: SIMD>(_ a: T, _ b: T, _ t: Float) -> T where T.Scalar == Float { a + (b - a) * t }

@inline(__always)
private func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

/// Placement of a 3D surface, mesh or scene in its viewport's world.
///
/// The model matrix pivots around `anchor`: `x` / `y` are normalized inside the frame (`0.5, 0.5` = center)
/// and `z` is a local depth offset in points. `translation.z > 0` lifts toward the viewer; negative recedes.
public struct Transform3D: Equatable, Hashable, Sendable, Codable {
    public var translation: SIMD3<Float>
    /// Pitch (X), yaw (Y) and roll (Z) in radians.
    public var rotationEuler: SIMD3<Float>
    public var scale: SIMD3<Float>
    public var anchor: SIMD3<Float>
    /// Multiplies every color the layer draws. `<= 0.001` collapses the layer's vertices (no fragments).
    public var opacity: Float
    /// False layers are skipped by hit-testing (and by `.onTap` / pointer routing).
    public var interactive: Bool
    /// Optical depth dimming `0...1`: multiplies the RGB (not the alpha) of everything the layer and its nested
    /// layers / meshes draw, so recessed strata darken without washing out. `1` = undimmed.
    public var depthBrightness: Float

    public init(translation: SIMD3<Float> = .zero, rotationEuler: SIMD3<Float> = .zero,
                scale: SIMD3<Float> = .one, anchor: SIMD3<Float> = SIMD3(0.5, 0.5, 0),
                opacity: Float = 1, interactive: Bool = true, depthBrightness: Float = 1) {
        self.translation = translation
        self.rotationEuler = rotationEuler
        self.scale = scale
        self.anchor = anchor
        self.opacity = opacity
        self.interactive = interactive
        self.depthBrightness = depthBrightness
    }

    private enum CodingKeys: String, CodingKey {
        case translation, rotationEuler, scale, anchor, opacity, interactive, depthBrightness
    }

    /// Decodes 0.8.0 payloads written before `depthBrightness` existed (defaults to `1`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(translation: try c.decode(SIMD3<Float>.self, forKey: .translation),
                  rotationEuler: try c.decode(SIMD3<Float>.self, forKey: .rotationEuler),
                  scale: try c.decode(SIMD3<Float>.self, forKey: .scale),
                  anchor: try c.decode(SIMD3<Float>.self, forKey: .anchor),
                  opacity: try c.decode(Float.self, forKey: .opacity),
                  interactive: try c.decode(Bool.self, forKey: .interactive),
                  depthBrightness: try c.decodeIfPresent(Float.self, forKey: .depthBrightness) ?? 1)
    }

    public static let identity = Transform3D()

    /// World pivot of `frame` (points, viewport-local).
    public func pivot(frame: Rect2D) -> SIMD3<Float> {
        SIMD3(frame.x + anchor.x * frame.width, frame.y + anchor.y * frame.height, anchor.z)
    }

    /// Maps a point of `frame`'s plane (`z == 0`) into the viewport world.
    public func modelMatrix(frame: Rect2D) -> simd_float4x4 {
        modelMatrix(pivot: pivot(frame: frame))
    }

    package func modelMatrix(pivot p: SIMD3<Float>) -> simd_float4x4 {
        if translation == .zero && rotationEuler == .zero && scale == .one { return matrix_identity_float4x4 }
        return .translation(p + translation) * .rotation(euler: rotationEuler) * .scaling(scale) * .translation(-p)
    }

    /// Component-wise interpolation. `interactive` switches to the destination value at `t >= 1`.
    public func interpolated(to other: Transform3D, t: Float) -> Transform3D {
        if t <= 0 { return self }
        if t >= 1 { return other }
        return Transform3D(translation: lerp(translation, other.translation, t),
                           rotationEuler: lerp(rotationEuler, other.rotationEuler, t),
                           scale: lerp(scale, other.scale, t),
                           anchor: lerp(anchor, other.anchor, t),
                           opacity: lerp(opacity, other.opacity, t),
                           interactive: interactive,
                           depthBrightness: lerp(depthBrightness, other.depthBrightness, t))
    }
}

/// Ray in a viewport's world (`direction` is normalized).
public struct Ray3D: Equatable, Sendable {
    public var origin: SIMD3<Float>
    public var direction: SIMD3<Float>

    public init(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        self.origin = origin
        self.direction = direction
    }

    public func point(at distance: Float) -> SIMD3<Float> { origin + direction * distance }

    /// Distance along the ray to the plane `z == planeZ` (nil when parallel or behind the origin).
    public func intersectPlane(z planeZ: Float) -> Float? {
        guard abs(direction.z) > 1e-6 else { return nil }
        let t = (planeZ - origin.z) / direction.z
        return t >= 0 ? t : nil
    }
}

/// Perspective (or orthographic) camera of one `Viewport3D`.
public struct Camera3D: Equatable, Hashable, Sendable, Codable {
    public var position: SIMD3<Float>
    public var target: SIMD3<Float>
    public var up: SIMD3<Float>
    /// Vertical field of view in degrees. Orthographic cameras size their view volume so the
    /// target plane matches the perspective framing.
    public var fovDegrees: Float
    public var near: Float
    public var far: Float
    public var orthographic: Bool
    /// Off-axis "hologram window" head shift in viewport points (`x` right, `y` down), parallel to the screen.
    ///
    /// The eye moves by this offset while the frustum is sheared by the exact opposite amount on the focal plane
    /// (the plane through `target` facing the camera, `z == 0` for `standard2D`). Focal-plane points therefore
    /// stay pixel-locked, and a point `d` behind it moves by `offset * d / (distance + d)` — real perspective
    /// parallax that reveals the inner walls of recessed cavities and the side walls of raised geometry.
    public var parallaxOffset: SIMD2<Float>

    public init(position: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float> = SIMD3(0, -1, 0),
                fovDegrees: Float = 38, near: Float = 1, far: Float = 10_000, orthographic: Bool = false,
                parallaxOffset: SIMD2<Float> = .zero) {
        self.position = position
        self.target = target
        self.up = up
        self.fovDegrees = fovDegrees
        self.near = near
        self.far = far
        self.orthographic = orthographic
        self.parallaxOffset = parallaxOffset
    }

    private enum CodingKeys: String, CodingKey {
        case position, target, up, fovDegrees, near, far, orthographic, parallaxOffset
    }

    /// Decodes 0.8.0 payloads written before `parallaxOffset` existed (defaults to `.zero`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(position: try c.decode(SIMD3<Float>.self, forKey: .position),
                  target: try c.decode(SIMD3<Float>.self, forKey: .target),
                  up: try c.decode(SIMD3<Float>.self, forKey: .up),
                  fovDegrees: try c.decode(Float.self, forKey: .fovDegrees),
                  near: try c.decode(Float.self, forKey: .near),
                  far: try c.decode(Float.self, forKey: .far),
                  orthographic: try c.decode(Bool.self, forKey: .orthographic),
                  parallaxOffset: try c.decodeIfPresent(SIMD2<Float>.self, forKey: .parallaxOffset) ?? .zero)
    }

    /// The same camera with its off-axis head shift set to `offset` (viewport points, Y down).
    public func withParallax(_ offset: SIMD2<Float>) -> Camera3D {
        var copy = self
        copy.parallaxOffset = offset
        return copy
    }

    /// Head shift in view space (`x` right, `y` screen-up).
    private var viewShift: SIMD2<Float> { SIMD2(parallaxOffset.x, -parallaxOffset.y) }

    /// Actual eye position in the world: `position` shifted by `parallaxOffset` parallel to the screen.
    public var eyePosition: SIMD3<Float> {
        guard parallaxOffset != .zero else { return position }
        let (r, u, _) = basis
        return position + r * viewShift.x + u * viewShift.y
    }

    /// Camera on `+Z` whose `z == 0` plane maps 1:1 onto viewport points (`x: 0...width`, `y: 0...height`,
    /// Y down). Identity transforms under this camera reproduce the flat 2D layout.
    public static func standard2D(viewport: Size2D, fovDegrees: Float = 38) -> Camera3D {
        let width = max(viewport.width, 1), height = max(viewport.height, 1)
        let fov = min(max(fovDegrees, 1), 170)
        let distance = height * 0.5 / tan(fov * .pi / 360)
        return Camera3D(position: SIMD3(width * 0.5, height * 0.5, distance),
                        target: SIMD3(width * 0.5, height * 0.5, 0),
                        up: SIMD3(0, -1, 0), fovDegrees: fov,
                        near: distance * 0.05, far: distance * 20)
    }

    /// Distance from `position` to `target`.
    public var distance: Float { simd_length(target - position) }

    /// Orbits `position` around `target` by `yaw` (around the camera's up axis) and `pitch`
    /// (around its right axis), keeping the distance.
    public func orbited(yaw: Float, pitch: Float) -> Camera3D {
        var copy = self
        let offset = position - target
        let upAxis = simd_normalize(up)
        let yawed = simd_act(simd_quatf(angle: yaw, axis: upAxis), offset)
        let forward = simd_normalize(-yawed)
        let right = simd_normalize(simd_cross(upAxis, forward))
        let pitched = simd_act(simd_quatf(angle: pitch, axis: right), yawed)
        copy.position = target + pitched
        return copy
    }

    /// Camera basis (right, true up, forward). Forward points from `position` toward `target`.
    private var basis: (right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>) {
        var forward = target - position
        if simd_length_squared(forward) < 1e-12 { forward = SIMD3(0, 0, -1) }
        forward = simd_normalize(forward)
        var right = simd_cross(up, forward)
        if simd_length_squared(right) < 1e-12 { right = simd_cross(SIMD3(0, 0, 1), forward) }
        right = simd_normalize(right)
        return (right, simd_cross(forward, right), forward)
    }

    /// World → view (`x` right, `y` screen-up, `z` depth in front of the camera), seen from `eyePosition`.
    /// The optical axis keeps its direction when the eye shifts (off-axis, not a re-aim).
    public func viewMatrix() -> simd_float4x4 {
        let (r, u, f) = basis
        let position = eyePosition
        return simd_float4x4(columns: (SIMD4(r.x, u.x, f.x, 0), SIMD4(r.y, u.y, f.y, 0), SIMD4(r.z, u.z, f.z, 0),
                                       SIMD4(-simd_dot(r, position), -simd_dot(u, position), -simd_dot(f, position), 1)))
    }

    /// View → Metal clip space (NDC depth `0...1`).
    ///
    /// With a `parallaxOffset`, the frustum is sheared asymmetrically so the focal plane (view depth
    /// `distance`) maps exactly where it did without the head shift: `x' = x + shift.x * z / distance`.
    public func projectionMatrix(viewport: Size2D) -> simd_float4x4 {
        let aspect = max(viewport.width, 1) / max(viewport.height, 1)
        let n = max(near, 1e-4), f = max(far, n + 1e-3)
        let tangent = tan(min(max(fovDegrees, 1), 170) * .pi / 360)
        let focal = max(distance, 1e-3)
        let shear = viewShift / focal
        if orthographic {
            let halfHeight = focal * tangent, halfWidth = halfHeight * aspect
            // Oblique projection: the same shear about the focal plane (`x' = x + shift * (z / d - 1)` after the
            // eye shift keeps the focal plane fixed and slides deeper planes).
            return simd_float4x4(columns: (SIMD4(1 / halfWidth, 0, 0, 0), SIMD4(0, 1 / halfHeight, 0, 0),
                                           SIMD4(shear.x / halfWidth, shear.y / halfHeight, 1 / (f - n), 0),
                                           SIMD4(0, 0, -n / (f - n), 1)))
        }
        let ys = 1 / tangent, xs = ys / aspect, zs = f / (f - n)
        return simd_float4x4(columns: (SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0),
                                       SIMD4(xs * shear.x, ys * shear.y, zs, 1), SIMD4(0, 0, -n * zs, 0)))
    }

    public func viewProjection(viewport: Size2D) -> simd_float4x4 {
        projectionMatrix(viewport: viewport) * viewMatrix()
    }

    /// Projects a world point: `x` / `y` in viewport points, `z` NDC depth (`0...1` inside the frustum),
    /// `w` clip-space w (`<= 0` behind the camera).
    public func project(_ world: SIMD3<Float>, viewport: Size2D) -> SIMD4<Float> {
        let clip = viewProjection(viewport: viewport) * SIMD4(world, 1)
        let w = abs(clip.w) < 1e-12 ? 1e-12 : clip.w
        let ndc = SIMD3(clip.x, clip.y, clip.z) / w
        return SIMD4((ndc.x + 1) * 0.5 * viewport.width, (1 - ndc.y) * 0.5 * viewport.height, ndc.z, clip.w)
    }

    /// World-space ray through a viewport point.
    public func unprojectRay(screenPoint: Point2D, viewport: Size2D) -> Ray3D {
        let ndc = SIMD2(2 * screenPoint.x / max(viewport.width, 1) - 1, 1 - 2 * screenPoint.y / max(viewport.height, 1))
        let inverse = viewProjection(viewport: viewport).inverse
        func world(_ z: Float) -> SIMD3<Float> {
            let p = inverse * SIMD4(ndc.x, ndc.y, z, 1)
            return SIMD3(p.x, p.y, p.z) / p.w
        }
        let a = world(0), b = world(1)
        return Ray3D(origin: a, direction: simd_normalize(b - a))
    }

    /// Component-wise interpolation of every field (`orthographic` switches at `t >= 1`).
    public func interpolated(to other: Camera3D, t: Float) -> Camera3D {
        if t <= 0 { return self }
        if t >= 1 { return other }
        return Camera3D(position: lerp(position, other.position, t), target: lerp(target, other.target, t),
                        up: lerp(up, other.up, t), fovDegrees: lerp(fovDegrees, other.fovDegrees, t),
                        near: lerp(near, other.near, t), far: lerp(far, other.far, t), orthographic: orthographic,
                        parallaxOffset: lerp(parallaxOffset, other.parallaxOffset, t))
    }
}

/// Depth attachment policy of a `Viewport3D`.
public enum DepthBufferMode: UInt8, Equatable, Hashable, Sendable, Codable {
    /// `depth32Float` memoryless (0 bytes of RAM) on Apple GPUs, private elsewhere.
    case automatic
    /// Always a private `depth32Float` texture (counted in `MetalResourceSnapshot.depthTextureBytes`).
    case enabled
    /// No depth attachment: meshes, lines and surfaces composite in paint order.
    case off
}

// MARK: - Geometry

/// Mesh vertex, 48 bytes. Matches `Vertex3D` in SwiftalShaders.metal.
public struct Vertex3D: Equatable, Sendable {
    /// `xyz` position, `w` emissive (0 = lit, 1 = fully self-illuminated).
    public var positionEmissive: SIMD4<Float>
    /// Normal xyz. The last lane encodes lighting and prism reception without changing the vertex stride.
    public var normalPad: SIMD4<Float>
    public var color: SIMD4<Float>

    public init(position: SIMD3<Float>, normal: SIMD3<Float>, color: ColorRGBA, emissive: Float = 0) {
        positionEmissive = SIMD4(position, emissive)
        normalPad = SIMD4(normal, 0)
        self.color = color.simd
    }

    public var position: SIMD3<Float> {
        get { SIMD3(positionEmissive.x, positionEmissive.y, positionEmissive.z) }
        set { positionEmissive = SIMD4(newValue, positionEmissive.w) }
    }

    public var normal: SIMD3<Float> {
        get { SIMD3(normalPad.x, normalPad.y, normalPad.z) }
        set { normalPad = SIMD4(newValue, normalPad.w) }
    }

    /// Use vertex RGB as supplied, with no additional scene lighting or reflections.
    public var isUnlit: Bool {
        get { normalPad.w > 0 }
        set { normalPad.w = receivesPrismLight ? (newValue ? 1 : 0) : (newValue ? 2 : -1) }
    }

    /// Disable reflected prism patterns on selected glyph surfaces. This does
    /// not change their color, glyph coverage, self-illumination or depth.
    public var receivesPrismLight: Bool {
        get { normalPad.w == 0 || normalPad.w == 1 }
        set { normalPad.w = isUnlit ? (newValue ? 1 : 2) : (newValue ? 0 : -1) }
    }

    public var emissive: Float {
        get { positionEmissive.w }
        set { positionEmissive.w = newValue }
    }
}

/// Two displacements added to a vertex's final position at the start of assembly.
/// Each falls independently to zero over its approach window. GPU stride is 32 bytes.
public struct ApproachOffsets: Sendable, Equatable {
    public var primary: SIMD3<Float>
    public var secondary: SIMD3<Float>

    public init(primary: SIMD3<Float>, secondary: SIMD3<Float> = .zero) {
        self.primary = primary
        self.secondary = secondary
    }
}

/// Endpoint of a 3D line segment, 32 bytes. Matches `Line3DVertex` in SwiftalShaders.metal.
public struct Line3DVertex: Equatable, Sendable {
    /// `xyz` position, `w` stroke width in points (0 = 1.5 pt).
    public var positionWidth: SIMD4<Float>
    public var color: SIMD4<Float>

    public init(position: SIMD3<Float>, color: ColorRGBA, width: Float = 0) {
        positionWidth = SIMD4(position, width)
        self.color = color.simd
    }

    public var position: SIMD3<Float> {
        get { SIMD3(positionWidth.x, positionWidth.y, positionWidth.z) }
        set { positionWidth = SIMD4(newValue, positionWidth.w) }
    }

    public var width: Float {
        get { positionWidth.w }
        set { positionWidth.w = newValue }
    }
}

/// Opaque triangles (Pass 1, depth write) plus glowing line segments (Pass 2, depth-tested, no write).
/// `lines` holds segment endpoint pairs: `lines[2k]` → `lines[2k + 1]`.
public struct Mesh3D: Sendable, Equatable {
    public var vertices: [Vertex3D]
    /// Offsets for a prefix of `vertices`. Missing entries are zero, extra entries are ignored.
    /// Line endpoints do not consume entries.
    public var approachOffsets: [ApproachOffsets] = []
    public var indices: [UInt32]
    public var lines: [Line3DVertex]
    /// One optional material per mesh draw. Assign after combining geometry
    /// or place meshes with different materials in separate Scene3D instances.
    public var reliefInk: ReliefInk? = nil

    public init(vertices: [Vertex3D] = [], indices: [UInt32] = [], lines: [Line3DVertex] = []) {
        self.vertices = vertices
        self.indices = indices
        self.lines = lines.count.isMultiple(of: 2) ? lines : Array(lines.dropLast())
    }

    public static let empty = Mesh3D()

    public var isEmpty: Bool { indices.isEmpty && lines.isEmpty }
    public var triangleCount: Int { indices.count / 3 }
    public var segmentCount: Int { lines.count / 2 }

    public static func custom(vertices: [Vertex3D], indices: [UInt32], lines: [Line3DVertex] = []) -> Mesh3D {
        Mesh3D(vertices: vertices, indices: indices, lines: lines)
    }

    public mutating func append(_ other: Mesh3D) {
        if isEmpty && reliefInk == nil { reliefInk = other.reliefInk }
        let base = UInt32(vertices.count)
        // Discard overflow before it can bind to new vertices. Only materialize
        // an implicit zero suffix when another offset prefix follows it.
        if approachOffsets.count > vertices.count {
            approachOffsets.removeSubrange(vertices.count...)
        }
        let incoming = other.approachOffsets.prefix(other.vertices.count)
        if !incoming.isEmpty {
            let gap = vertices.count - approachOffsets.count
            approachOffsets.append(contentsOf: repeatElement(ApproachOffsets(primary: .zero), count: gap))
            approachOffsets.append(contentsOf: incoming)
        }
        vertices += other.vertices
        indices += other.indices.map { $0 + base }
        lines += other.lines
    }

    public static func + (a: Mesh3D, b: Mesh3D) -> Mesh3D {
        var copy = a
        copy.append(b)
        return copy
    }

    public static func combine(_ meshes: [Mesh3D]) -> Mesh3D {
        meshes.reduce(into: Mesh3D()) { $0.append($1) }
    }

    /// Axis-aligned bounds of every triangle vertex and line endpoint (zero when empty).
    public var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for v in vertices { lo = simd_min(lo, v.position); hi = simd_max(hi, v.position) }
        for l in lines { lo = simd_min(lo, l.position); hi = simd_max(hi, l.position) }
        return lo.x > hi.x ? (.zero, .zero) : (lo, hi)
    }

    // MARK: Builders

    /// Axis-aligned box (rotated about its center by `rotationEuler`). `topColor` paints the `-Y` face.
    public static func box(center: SIMD3<Float>, size: SIMD3<Float>, color: ColorRGBA, topColor: ColorRGBA? = nil,
                           emissive: Float = 0, rotationEuler: SIMD3<Float> = .zero) -> Mesh3D {
        let h = size * 0.5
        let rotation = simd_float4x4.rotation(euler: rotationEuler)
        func rotate(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let r = rotation * SIMD4(v, 0)
            return SIMD3(r.x, r.y, r.z)
        }
        // (normal, tangent u, tangent v) per face.
        let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)),
            (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
            (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)),
            (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
            (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
            (SIMD3(0, 1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)),
        ]
        var mesh = Mesh3D()
        for (n, u, v) in faces {
            let faceColor = n.y < 0 ? (topColor ?? color) : color
            let base = UInt32(mesh.vertices.count)
            for (a, b) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                let local = (n + u * a + v * b) * h
                mesh.vertices.append(Vertex3D(position: center + rotate(local), normal: rotate(n),
                                              color: faceColor, emissive: emissive))
            }
            mesh.indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        return mesh
    }

    /// Top-view cavity cut into a plate at `topZ`: shaded inner side walls from `topZ` down to `topZ - depth`
    /// and a recessed floor (`circular` inscribes an ellipse in `rect`). Walls face inward and darken toward
    /// the floor, so under `Camera3D.parallaxOffset` the wall opposite the head motion emerges from behind the
    /// rim. `lip > 0` adds the plate around the opening (`rect` grown by `lip`, `lipColor`), which hides the
    /// outer faces of the walls when they project past the opening.
    public static func recessedWell(rect: Rect2D, topZ: Float, depth: Float, wallColor: ColorRGBA,
                                    floorColor: ColorRGBA, circular: Bool = false, segments: Int = 28,
                                    lip: Float = 0, lipColor: ColorRGBA? = nil) -> Mesh3D {
        let bottomZ = topZ - max(depth, 0)
        let center = SIMD2(rect.midX, rect.midY), radius = SIMD2(rect.width, rect.height) * 0.5
        // Unit outline directions: an ellipse (multiple of 8 so the plate corners land on sample angles) or the
        // rectangle's corners.
        let ring: [SIMD2<Float>]
        if circular {
            let count = max(8, (segments + 7) / 8 * 8)
            ring = (0..<count).map { k in
                let a = Float(k) / Float(count) * 2 * .pi
                return SIMD2(cos(a), sin(a))
            }
        } else {
            ring = [SIMD2(-1, -1), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, 1)]
        }
        let shadow = ColorRGBA(r: wallColor.r * 0.42, g: wallColor.g * 0.42, b: wallColor.b * 0.42, a: wallColor.a)
        var mesh = Mesh3D()
        for k in ring.indices {
            let a2 = center + ring[k] * radius, b2 = center + ring[(k + 1) % ring.count] * radius
            let edge = b2 - a2
            // Inward normal: perpendicular to the edge, pointing at the cavity center.
            var n2 = SIMD2(-edge.y, edge.x)
            if simd_dot(n2, center - (a2 + b2) * 0.5) < 0 { n2 = -n2 }
            let n = simd_length_squared(n2) > 0 ? SIMD3(simd_normalize(n2), 0) : SIMD3(0, 0, 1)
            let base = UInt32(mesh.vertices.count)
            mesh.vertices += [
                Vertex3D(position: SIMD3(a2, topZ), normal: n, color: wallColor),
                Vertex3D(position: SIMD3(b2, topZ), normal: n, color: wallColor),
                Vertex3D(position: SIMD3(b2, bottomZ), normal: n, color: shadow),
                Vertex3D(position: SIMD3(a2, bottomZ), normal: n, color: shadow),
            ]
            mesh.indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        // Floor: a fan around the center.
        let up = SIMD3<Float>(0, 0, 1)
        let hub = UInt32(mesh.vertices.count)
        mesh.vertices.append(Vertex3D(position: SIMD3(center, bottomZ), normal: up, color: floorColor))
        for d in ring { mesh.vertices.append(Vertex3D(position: SIMD3(center + d * radius, bottomZ), normal: up, color: floorColor)) }
        for k in ring.indices {
            mesh.indices += [hub, hub + 1 + UInt32(k), hub + 1 + UInt32((k + 1) % ring.count)]
        }
        guard lip > 0 else { return mesh }
        // Plate between the opening and the grown rect: each opening sample pairs with the point where its
        // direction meets the outer rectangle (corner samples hit the corners exactly).
        let plate = lipColor ?? wallColor
        let outerRadius = radius + lip
        let start = UInt32(mesh.vertices.count)
        for d in ring {
            let square = d / max(abs(d.x), abs(d.y))
            let inner = circular ? center + d * radius : center + square * radius
            let outer = center + square * outerRadius
            mesh.vertices.append(Vertex3D(position: SIMD3(inner, topZ), normal: up, color: plate))
            mesh.vertices.append(Vertex3D(position: SIMD3(outer, topZ), normal: up, color: plate))
        }
        for k in ring.indices {
            let i0 = start + UInt32(2 * k), i1 = start + UInt32(2 * ((k + 1) % ring.count))
            mesh.indices += [i0, i0 + 1, i1 + 1, i0, i1 + 1, i1]
        }
        return mesh
    }

    /// Top-view raised slab (a silicon die): a `topColor` face at `baseZ + height` over outward `sideColor`
    /// walls that darken toward `baseZ`. Seen straight down only the top shows; `Camera3D.parallaxOffset`
    /// reveals the side walls facing the head motion. `emissive` lights the top fully and the walls by half.
    /// `capped: false` omits the top face (a skirt under a `recessedWell` lip, for example).
    public static func extrudedDie(rect: Rect2D, baseZ: Float, height: Float, topColor: ColorRGBA,
                                   sideColor: ColorRGBA, emissive: Float = 0, capped: Bool = true) -> Mesh3D {
        let topZ = baseZ + max(height, 0)
        let corners = [SIMD2(rect.minX, rect.minY), SIMD2(rect.maxX, rect.minY),
                       SIMD2(rect.maxX, rect.maxY), SIMD2(rect.minX, rect.maxY)]
        let foot = ColorRGBA(r: sideColor.r * 0.5, g: sideColor.g * 0.5, b: sideColor.b * 0.5, a: sideColor.a)
        let center = SIMD2(rect.midX, rect.midY)
        var mesh = Mesh3D()
        for k in 0..<4 {
            let a = corners[k], b = corners[(k + 1) % 4]
            let edge = b - a
            var n2 = SIMD2(-edge.y, edge.x)
            if simd_dot(n2, (a + b) * 0.5 - center) < 0 { n2 = -n2 }
            let n = SIMD3(simd_normalize(n2), 0)
            let base = UInt32(mesh.vertices.count)
            mesh.vertices += [
                Vertex3D(position: SIMD3(a, topZ), normal: n, color: sideColor, emissive: emissive * 0.5),
                Vertex3D(position: SIMD3(b, topZ), normal: n, color: sideColor, emissive: emissive * 0.5),
                Vertex3D(position: SIMD3(b, baseZ), normal: n, color: foot),
                Vertex3D(position: SIMD3(a, baseZ), normal: n, color: foot),
            ]
            mesh.indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        guard capped else { return mesh }
        let base = UInt32(mesh.vertices.count)
        for c in corners {
            mesh.vertices.append(Vertex3D(position: SIMD3(c, topZ), normal: SIMD3(0, 0, 1), color: topColor, emissive: emissive))
        }
        mesh.indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        return mesh
    }

    /// Capped cylinder whose axis runs along `Y` (`height` spans `center.y ± height / 2`).
    public static func cylinder(center: SIMD3<Float>, radius: Float, height: Float, segments: Int = 32,
                                color: ColorRGBA, emissive: Float = 0) -> Mesh3D {
        let count = max(3, segments)
        var mesh = Mesh3D()
        let top = center.y - height * 0.5, bottom = center.y + height * 0.5
        for i in 0...count {
            let a = Float(i) / Float(count) * 2 * .pi
            let n = SIMD3(cos(a), 0, sin(a))
            mesh.vertices.append(Vertex3D(position: SIMD3(center.x + n.x * radius, top, center.z + n.z * radius),
                                          normal: n, color: color, emissive: emissive))
            mesh.vertices.append(Vertex3D(position: SIMD3(center.x + n.x * radius, bottom, center.z + n.z * radius),
                                          normal: n, color: color, emissive: emissive))
        }
        for i in 0..<UInt32(count) {
            let a = i * 2
            mesh.indices += [a, a + 1, a + 3, a, a + 3, a + 2]
        }
        for (y, ny) in [(top, Float(-1)), (bottom, Float(1))] {
            let hub = UInt32(mesh.vertices.count)
            mesh.vertices.append(Vertex3D(position: SIMD3(center.x, y, center.z), normal: SIMD3(0, ny, 0),
                                          color: color, emissive: emissive))
            for i in 0...count {
                let a = Float(i) / Float(count) * 2 * .pi
                mesh.vertices.append(Vertex3D(position: SIMD3(center.x + cos(a) * radius, y, center.z + sin(a) * radius),
                                              normal: SIMD3(0, ny, 0), color: color, emissive: emissive))
            }
            for i in 0..<UInt32(count) { mesh.indices += [hub, hub + 1 + i, hub + 2 + i] }
        }
        return mesh
    }

    /// Tube swept along `points` with parallel-transported rings (open ends).
    public static func tube(points: [SIMD3<Float>], radius: Float, sides: Int = 10, color: ColorRGBA,
                            emissive: Float = 0) -> Mesh3D {
        guard points.count >= 2 else { return Mesh3D() }
        let ring = max(3, sides)
        var mesh = Mesh3D()
        var normal: SIMD3<Float>?
        for (k, p) in points.enumerated() {
            let ahead = points[min(k + 1, points.count - 1)], behind = points[max(k - 1, 0)]
            var tangent = ahead - behind
            if simd_length_squared(tangent) < 1e-12 { tangent = SIMD3(1, 0, 0) }
            tangent = simd_normalize(tangent)
            var n = normal ?? (abs(tangent.z) < 0.9 ? simd_cross(tangent, SIMD3(0, 0, 1)) : simd_cross(tangent, SIMD3(0, 1, 0)))
            // Parallel transport: remove the tangent component so rings never twist.
            n -= tangent * simd_dot(n, tangent)
            if simd_length_squared(n) < 1e-12 { n = simd_cross(tangent, SIMD3(0, 1, 0)) }
            n = simd_normalize(n)
            normal = n
            let b = simd_normalize(simd_cross(tangent, n))
            for s in 0..<ring {
                let a = Float(s) / Float(ring) * 2 * .pi
                let dir = n * cos(a) + b * sin(a)
                mesh.vertices.append(Vertex3D(position: p + dir * radius, normal: dir, color: color, emissive: emissive))
            }
        }
        let r = UInt32(ring)
        for k in 0..<UInt32(points.count - 1) {
            for s in 0..<r {
                let a = k * r + s, b = k * r + (s + 1) % r
                let c = a + r, d = b + r
                mesh.indices += [a, c, b, b, c, d]
            }
        }
        return mesh
    }

    /// Point on the cubic Bézier `p0 p1 p2 p3` at `t`.
    public static func bezier(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ p3: SIMD3<Float>,
                              t: Float) -> SIMD3<Float> {
        let u = 1 - t
        return p0 * (u * u * u) + p1 * (3 * u * u * t) + p2 * (3 * u * t * t) + p3 * (t * t * t)
    }

    public static func bezierTube(p0: SIMD3<Float>, p1: SIMD3<Float>, p2: SIMD3<Float>, p3: SIMD3<Float>,
                                  steps: Int = 24, radius: Float, sides: Int = 10, color: ColorRGBA,
                                  emissive: Float = 0) -> Mesh3D {
        let count = max(1, steps)
        let points = (0...count).map { bezier(p0, p1, p2, p3, t: Float($0) / Float(count)) }
        return tube(points: points, radius: radius, sides: sides, color: color, emissive: emissive)
    }

    /// One glowing depth-tested segment.
    public static func line(from a: SIMD3<Float>, to b: SIMD3<Float>, color: ColorRGBA, width: Float = 0) -> Mesh3D {
        Mesh3D(lines: [Line3DVertex(position: a, color: color, width: width),
                       Line3DVertex(position: b, color: color, width: width)])
    }

    /// Connected segments through `points`.
    public static func polyline(_ points: [SIMD3<Float>], color: ColorRGBA, width: Float = 0) -> Mesh3D {
        guard points.count >= 2 else { return Mesh3D() }
        var lines = [Line3DVertex]()
        lines.reserveCapacity((points.count - 1) * 2)
        for k in 1..<points.count {
            lines.append(Line3DVertex(position: points[k - 1], color: color, width: width))
            lines.append(Line3DVertex(position: points[k], color: color, width: width))
        }
        return Mesh3D(lines: lines)
    }
}

// MARK: - Scene records

/// One `Viewport3D`: a camera rendering into `frame`. `groupId` is the coordinate space of its flat
/// children (the `z == 0` plane of its world); `parentGroup` / `frame` / `clipRect` use the parent space.
public struct Viewport3DInfo: Equatable, Sendable {
    public var id: String
    public var groupId: UInt16
    public var frame: Rect2D
    public var camera: Camera3D
    public var depthBuffer: DepthBufferMode
    public var parentGroup: UInt16
    public var clipRect: Rect2D
    public var debugDepthBuffer: Bool
    public var zIndex: Int32
    public var order: Int

    public init(id: String, groupId: UInt16, frame: Rect2D, camera: Camera3D? = nil,
                depthBuffer: DepthBufferMode = .automatic, parentGroup: UInt16 = 0, clipRect: Rect2D = .infinite,
                debugDepthBuffer: Bool = false, zIndex: Int32 = 0, order: Int = 0) {
        self.id = id
        self.groupId = groupId
        self.frame = frame
        self.camera = camera ?? .standard2D(viewport: frame.size)
        self.depthBuffer = depthBuffer
        self.parentGroup = parentGroup
        self.clipRect = clipRect
        self.debugDepthBuffer = debugDepthBuffer
        self.zIndex = zIndex
        self.order = order
    }
}

/// One `Surface3D`: a coordinate space whose 2D content is drawn on a plane placed by `declared`
/// (or the runtime override) inside viewport `viewportID`.
public struct SpatialLayerInfo: Equatable, Sendable {
    /// Projected scale (screen points per layer point) below which a layer with an
    /// `accessibilitySummary` exposes only its summary element.
    public static let summaryCollapseScale: Float = 0.8

    public var id: String
    public var viewportID: String
    public var groupId: UInt16
    /// Layer frame in the parent space's content coordinates.
    public var frame: Rect2D
    public var declared: Transform3D
    public var parentGroup: UInt16
    public var clipRect: Rect2D
    public var accessibilitySummary: String?
    /// Accessibility node standing in for the whole layer while it is collapsed (0 = none).
    public var summaryNodeID: UInt64
    public var zIndex: Int32
    public var order: Int

    public init(id: String, viewportID: String, groupId: UInt16, frame: Rect2D, declared: Transform3D = .identity,
                parentGroup: UInt16 = 0, clipRect: Rect2D = .infinite, accessibilitySummary: String? = nil,
                summaryNodeID: UInt64 = 0, zIndex: Int32 = 0, order: Int = 0) {
        self.id = id
        self.viewportID = viewportID
        self.groupId = groupId
        self.frame = frame
        self.declared = declared
        self.parentGroup = parentGroup
        self.clipRect = clipRect
        self.accessibilitySummary = accessibilitySummary
        self.summaryNodeID = summaryNodeID
        self.zIndex = zIndex
        self.order = order
    }
}

/// Opaque mesh (and its 3D lines) placed in viewport `viewportID`, optionally riding on the
/// `Surface3D` `layerID`. Vertices are in the viewport's world (points, viewport-local).
public struct Mesh3DInstance: Equatable, Sendable {
    public var id: String
    public var viewportID: String
    public var layerID: String?
    public var transform: Transform3D
    public var mesh: Mesh3D
    public var debugDepth: Bool
    /// Paint position of the instance's 3D lines among the 2D bands (see `RenderPrimitive.paintSegment`).
    package var zIndex: Int32 = 0
    package var paintSegment: UInt32 = 0

    public init(id: String, viewportID: String, layerID: String? = nil, transform: Transform3D = .identity,
                mesh: Mesh3D, debugDepth: Bool = false) {
        self.id = id
        self.viewportID = viewportID
        self.layerID = layerID
        self.transform = transform
        self.mesh = mesh
        self.debugDepth = debugDepth
    }

    /// Model matrix of `transform` pivoting around the mesh bounds (`anchor.xy` normalized over the
    /// bounds, `anchor.z` offset from the bounds' depth center).
    public func modelMatrix(_ transform: Transform3D? = nil) -> simd_float4x4 {
        let t = transform ?? self.transform
        let (lo, hi) = mesh.bounds
        let pivot = SIMD3(lo.x + t.anchor.x * (hi.x - lo.x), lo.y + t.anchor.y * (hi.y - lo.y), (lo.z + hi.z) * 0.5 + t.anchor.z)
        return t.modelMatrix(pivot: pivot)
    }
}

/// Per-frame placement of one mesh instance, resolved from its viewport camera and parent layer.
public struct ResolvedMesh3D: Equatable, Sendable {
    public var index: Int
    /// Mesh vertex → full-view clip space.
    public var mvp: simd_float4x4
    /// Mesh vertex → viewport world (lighting space).
    public var model: simd_float4x4
    /// Camera position in the viewport world.
    public var eye: SIMD3<Float>
    public var near, far: Float
    public var opacity: Float
    /// Accumulated `Transform3D.depthBrightness` of the mesh and its host layers.
    public var brightness: Float = 1
    public var debugDepth: Bool
    public var reliefInk: ReliefInk? = nil
    /// Visible viewport rect in view points (scissor).
    public var scissor: Rect2D
    /// Depth attachment requested by the owning viewport.
    public var depthBuffer: DepthBufferMode
}
