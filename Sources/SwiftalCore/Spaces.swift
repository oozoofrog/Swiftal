import Foundation
import simd

/// Scrollable axes of a `ScrollView`.
public struct ScrollAxis: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let vertical = ScrollAxis(rawValue: 1 << 0)
    public static let horizontal = ScrollAxis(rawValue: 1 << 1)
    public static let both: ScrollAxis = [.vertical, .horizontal]
}

/// One independently scrolling region (`ScrollView`) of a scene.
///
/// `groupId` is the GPU coordinate-space id stamped into every primitive, text run, hit region and
/// accessibility node inside the region (`scrollGroup`). `viewport` and `clipRect` are expressed in the
/// coordinate space of `parentGroup` (0 = the view itself). Content is laid out at `viewport.origin`.
public struct ScrollRegionInfo: Equatable, Sendable {
    public var id: String
    public var groupId: UInt16
    public var viewport: Rect2D
    public var contentSize: Size2D
    public var axes: ScrollAxis
    public var parentGroup: UInt16
    public var clipRect: Rect2D
    public var zIndex: Int32
    public var order: Int

    public init(id: String, groupId: UInt16, viewport: Rect2D, contentSize: Size2D, axes: ScrollAxis = .vertical,
                parentGroup: UInt16 = 0, clipRect: Rect2D = .infinite, zIndex: Int32 = 0, order: Int = 0) {
        self.id = id
        self.groupId = groupId
        self.viewport = viewport
        self.contentSize = contentSize
        self.axes = axes
        self.parentGroup = parentGroup
        self.clipRect = clipRect
        self.zIndex = zIndex
        self.order = order
    }

    /// Largest valid offset per axis (zero on axes that do not scroll).
    public var maxOffset: Point2D {
        Point2D(x: axes.contains(.horizontal) ? max(0, contentSize.width - viewport.width) : 0,
                y: axes.contains(.vertical) ? max(0, contentSize.height - viewport.height) : 0)
    }

    public func clamp(_ offset: Point2D) -> Point2D {
        let limit = maxOffset
        return Point2D(x: min(limit.x, max(0, offset.x.isFinite ? offset.x : 0)),
                       y: min(limit.y, max(0, offset.y.isFinite ? offset.y : 0)))
    }
}

/// Runtime pan / uniform zoom of a `TransformGroup` (or `PrimitiveEmitter.transformed`).
public struct GroupTransform: Equatable, Hashable, Sendable {
    public var offset: Point2D
    public var scale: Float

    public init(offset: Point2D = .zero, scale: Float = 1) {
        self.offset = offset
        self.scale = scale.isFinite && scale > 0 ? scale : 1
    }

    public static let identity = GroupTransform()
}

/// GPU transform group: content is mapped to its parent as `origin + (p - origin) * scale + offset`,
/// where `origin = frame.origin`, and clipped to `frame` when `clips` is true.
public struct TransformRegionInfo: Equatable, Sendable {
    public var id: String
    public var groupId: UInt16
    public var frame: Rect2D
    /// Transform declared by the view tree. Runtime overrides (`setTransform(id:...)`) win until it changes.
    public var declared: GroupTransform
    public var parentGroup: UInt16
    public var clipRect: Rect2D
    public var clips: Bool
    public var zIndex: Int32

    public init(id: String, groupId: UInt16, frame: Rect2D, declared: GroupTransform = .identity,
                parentGroup: UInt16 = 0, clipRect: Rect2D = .infinite, clips: Bool = true, zIndex: Int32 = 0) {
        self.id = id
        self.groupId = groupId
        self.frame = frame
        self.declared = declared
        self.parentGroup = parentGroup
        self.clipRect = clipRect
        self.clips = clips
        self.zIndex = zIndex
    }
}

/// Projective placement of a coordinate space that lives on a `Surface3D` / `Viewport3D` plane.
///
/// "Flat" points are the space's 2D view coordinates before projection (`content * scale + translation`).
/// `mvp` maps a flat point `(x, y, 0, 1)` to the clip space of the whole view; `invHomography` maps a view
/// point `(x, y, 1)` back to the flat plane, with a third component of `1 / w` (`<= 0` behind the camera).
public struct SpaceProjection: Equatable, Sendable {
    public var mvp: simd_float4x4
    public var invHomography: simd_float3x3
    /// Size of the whole view the clip space covers.
    public var viewport: Size2D
    /// Accumulated layer opacity.
    public var opacity: Float
    /// Accumulated `Transform3D.depthBrightness` (RGB multiplier; `1` = undimmed).
    public var brightness: Float
    /// False when this layer or an enclosing one is non-interactive.
    public var interactive: Bool
    /// Clip-space `w` (view depth) of the layer center; smaller is closer.
    public var depthOrder: Float
    /// Projected screen points per flat point at the layer center (shrinks as a layer recedes).
    public var minScale: Float
    /// 1-based GPU layer slot shared by the layer and the scroll / transform spaces nested in it.
    public var layerSlot: UInt32
    /// Full-view NDC placement × projection × view of the owning viewport.
    public var viewProjection: simd_float4x4
    /// Accumulated layer model matrix in the viewport world.
    public var model: simd_float4x4
    /// Viewport origin in flat coordinates (world = flat − origin).
    public var origin: SIMD2<Float>

    /// Projects a flat point into view coordinates; nil when it is behind the camera.
    public func project(flat p: Point2D) -> (point: Point2D, w: Float)? {
        let c = mvp * SIMD4(p.x, p.y, 0, 1)
        guard c.w > 1e-6 else { return nil }
        return (Point2D(x: (c.x / c.w + 1) * 0.5 * viewport.width, y: (1 - c.y / c.w) * 0.5 * viewport.height), c.w)
    }

    /// Inverse homography: view point → flat point and its depth (`w`); nil behind the camera.
    public func unproject(view p: Point2D) -> (flat: Point2D, w: Float)? {
        let q = invHomography * SIMD3(p.x, p.y, 1)
        guard q.z > 1e-5 else { return nil }
        return (Point2D(x: q.x / q.z, y: q.y / q.z), 1 / q.z)
    }

    /// Bounding box of the projected corners of a flat rect; `.zero` when any corner is behind the camera.
    public func bounds(flat r: Rect2D) -> Rect2D {
        guard r.width > 0 || r.height > 0 else { return .zero }
        var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for corner in [Point2D(x: r.minX, y: r.minY), Point2D(x: r.maxX, y: r.minY),
                       Point2D(x: r.minX, y: r.maxY), Point2D(x: r.maxX, y: r.maxY)] {
            guard let p = project(flat: corner)?.point else { return .zero }
            lo = simd_min(lo, SIMD2(p.x, p.y))
            hi = simd_max(hi, SIMD2(p.x, p.y))
        }
        return Rect2D(x: lo.x, y: lo.y, width: hi.x - lo.x, height: hi.y - lo.y)
    }

    /// Builds the projection of `model` (viewport world) seen through `viewProjection`.
    package init(viewProjection: simd_float4x4, model: simd_float4x4, origin: SIMD2<Float>, viewport: Size2D,
                 opacity: Float, brightness: Float = 1, interactive: Bool, layerSlot: UInt32, center: Point2D) {
        self.viewProjection = viewProjection
        self.model = model
        self.origin = origin
        self.viewport = viewport
        self.opacity = opacity
        self.brightness = brightness
        self.interactive = interactive
        self.layerSlot = layerSlot
        mvp = viewProjection * model * .translation(SIMD3(-origin.x, -origin.y, 0))
        // Screen homogeneous = S * (clip.x, clip.y, clip.w) with clip taken from the z = 0 plane.
        let m = mvp
        let rows = simd_float3x3(columns: (SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.w),
                                           SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.w),
                                           SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.w)))
        let w = viewport.width * 0.5, h = viewport.height * 0.5
        let screen = simd_float3x3(columns: (SIMD3(w, 0, 0), SIMD3(0, -h, 0), SIMD3(w, h, 1)))
        let homography = screen * rows
        invHomography = abs(homography.determinant) > 1e-20 ? homography.inverse : simd_float3x3()
        depthOrder = .greatestFiniteMagnitude
        minScale = 0
        let c = mvp * SIMD4(center.x, center.y, 0, 1)
        guard c.w > 1e-6, let p = project(flat: center)?.point,
              let px = project(flat: Point2D(x: center.x + 1, y: center.y))?.point,
              let py = project(flat: Point2D(x: center.x, y: center.y + 1))?.point else { return }
        depthOrder = c.w
        minScale = min(hypot(px.x - p.x, px.y - p.y), hypot(py.x - p.x, py.y - p.y))
    }
}

/// Resolved content → view mapping of one coordinate space: `view = content * scale + translation`,
/// visible only inside `clip` (view coordinates). Spaces on a 3D plane additionally carry `projection`:
/// `clip` then bounds the flat (pre-projection) coordinates and every view query goes through the plane.
public struct SpaceTransform: Equatable, Sendable {
    public var scale: Float
    public var translation: Point2D
    public var clip: Rect2D
    public var projection: SpaceProjection?

    public init(scale: Float = 1, translation: Point2D = .zero, clip: Rect2D = .infinite,
                projection: SpaceProjection? = nil) {
        self.scale = scale
        self.translation = translation
        self.clip = clip
        self.projection = projection
    }

    public static let identity = SpaceTransform()

    /// Content point → flat (pre-projection) point.
    @inline(__always)
    public func toFlat(_ p: Point2D) -> Point2D {
        Point2D(x: p.x * scale + translation.x, y: p.y * scale + translation.y)
    }

    public func toFlat(_ r: Rect2D) -> Rect2D {
        let o = toFlat(r.origin)
        return Rect2D(x: o.x, y: o.y, width: r.width * scale, height: r.height * scale)
    }

    /// Flat rect clipped to the space (the visible part before projection).
    public func flatVisible(_ r: Rect2D) -> Rect2D { toFlat(r).intersected(with: clip) }

    public func toView(_ p: Point2D) -> Point2D {
        let flat = toFlat(p)
        guard let projection else { return flat }
        return projection.project(flat: flat)?.point ?? Point2D(x: .infinity, y: .infinity)
    }

    /// View point → content point. On a 3D plane this inverts the homography; points behind the camera
    /// map to infinity (outside every rect).
    public func toContent(_ p: Point2D) -> Point2D {
        var flat = p
        if let projection {
            guard let hit = projection.unproject(view: p) else { return Point2D(x: .infinity, y: .infinity) }
            flat = hit.flat
        }
        return Point2D(x: (flat.x - translation.x) / scale, y: (flat.y - translation.y) / scale)
    }

    /// View-space bounds of a content rect (projected corners on a 3D plane; `.zero` behind the camera).
    public func toView(_ r: Rect2D) -> Rect2D {
        guard let projection else { return toFlat(r) }
        return projection.bounds(flat: toFlat(r))
    }

    /// Rect in view coordinates, clipped to the space's visible region.
    public func visible(_ r: Rect2D) -> Rect2D {
        guard let projection else { return flatVisible(r) }
        if projection.opacity <= 0.001 { return .zero }
        return projection.bounds(flat: flatVisible(r))
    }

    /// Content point under view point `p` and its depth (clip `w`, 0 for flat spaces), or nil when the point
    /// misses the space's clip, the plane is behind the camera, invisible or non-interactive.
    public func hit(_ p: Point2D) -> (content: Point2D, depth: Float)? {
        guard let projection else {
            guard clip.contains(p) else { return nil }
            return (toContent(p), 0)
        }
        guard projection.interactive, projection.opacity > 0.001,
              let hit = projection.unproject(view: p), clip.contains(hit.flat) else { return nil }
        return (Point2D(x: (hit.flat.x - translation.x) / scale, y: (hit.flat.y - translation.y) / scale), hit.w)
    }

    func composed(scale k: Float, translation b: Point2D, clip rect: Rect2D) -> SpaceTransform {
        SpaceTransform(scale: scale * k,
                       translation: Point2D(x: scale * b.x + translation.x, y: scale * b.y + translation.y),
                       clip: flatVisible(rect), projection: projection)
    }
}

/// Stable texture identity. `name` selects the registry slot; `revision` orders updates so a stale
/// asynchronous decode never replaces a newer image.
public struct TextureKey: Hashable, Sendable, ExpressibleByStringLiteral {
    public var name: String
    public var revision: UInt64

    public init(_ name: String, revision: UInt64 = 0) {
        self.name = name
        self.revision = revision
    }

    public init(stringLiteral value: String) { self.init(value) }

    /// Numeric id for `name` (never 0), the same in every process. Carried in `RenderPrimitive.streamID`.
    /// Two names can share an id. `SwiftalTextureRegistry` then refuses the second name.
    public var id: UInt32 { Self.id(for: name) }

    /// 32-bit FNV-1a.
    public static func id(for name: String) -> UInt32 {
        max(1, fnv1a(name, basis: 2_166_136_261, prime: 16_777_619))
    }

    /// 64-bit FNV-1a folded to 16 bits (never 0). Tells apart two names that share an `id`.
    /// Its low bits alone follow the 32-bit hash too closely.
    package var check: UInt16 {
        let hash: UInt64 = Self.fnv1a(name, basis: 14_695_981_039_346_656_037, prime: 1_099_511_628_211)
        return max(1, UInt16(truncatingIfNeeded: hash ^ hash >> 16 ^ hash >> 32 ^ hash >> 48))
    }

    // Equal strings can differ in bytes (composed and decomposed letters), so hash one normal form.
    private static func fnv1a<Hash: FixedWidthInteger>(_ name: String, basis: Hash, prime: Hash) -> Hash {
        let name = name.utf8.allSatisfy { $0 < 0x80 } ? name : name.precomposedStringWithCanonicalMapping
        return name.utf8.reduce(basis) { ($0 ^ Hash($1)) &* prime }
    }
}

/// How an image fills its frame.
public enum ImageContentMode: UInt8, Sendable, Hashable {
    /// Stretch to the frame, ignoring aspect ratio.
    case stretch = 0
    /// Letterbox to show the whole image.
    case fit = 1
    /// Crop to cover the whole frame.
    case fill = 2
}

/// Two-stop linear gradient. `angleRadians` 0 runs leading → trailing, π/2 top → bottom.
public struct LinearGradient: Equatable, Hashable, Sendable {
    public var startColor: ColorRGBA
    public var endColor: ColorRGBA
    public var angleRadians: Float

    public init(startColor: ColorRGBA, endColor: ColorRGBA, angleRadians: Float = 0) {
        self.startColor = startColor
        self.endColor = endColor
        self.angleRadians = angleRadians
    }
}

extension LinearGradient {
    /// RGBA8 packing used to keep `RenderPrimitive` compact.
    package static func packColor(_ c: ColorRGBA) -> UInt32 {
        func byte(_ v: Float) -> UInt32 { UInt32((min(1, max(0, v.isFinite ? v : 0)) * 255).rounded()) }
        return byte(c.r) | byte(c.g) << 8 | byte(c.b) << 16 | byte(c.a) << 24
    }

    package static func unpackColor(_ v: UInt32) -> ColorRGBA {
        ColorRGBA(r: Float(v & 0xFF) / 255, g: Float(v >> 8 & 0xFF) / 255,
                  b: Float(v >> 16 & 0xFF) / 255, a: Float(v >> 24) / 255)
    }

    /// Angle as a fraction of a full turn (resolution 2π / 65536).
    package static func packAngle(_ radians: Float) -> UInt16 {
        let turn = 2 * Float.pi
        var t = (radians.isFinite ? radians : 0).truncatingRemainder(dividingBy: turn)
        if t < 0 { t += turn }
        return UInt16(truncatingIfNeeded: Int((t / turn * 65536).rounded()))
    }

    package static func unpackAngle(_ bits: UInt16) -> Float { Float(bits) / 65536 * 2 * Float.pi }
}

/// Editable text region emitted by `TextField` / `TextArea`. While unfocused it renders through the glyph
/// atlas; the host overlays a native AppKit field editor at `frame` only while editing.
public struct TextInputRegion: Equatable, Sendable {
    public var id: String
    public var nodeID: UInt64
    /// Frame in the content space of `scrollGroup`.
    public var frame: Rect2D
    public var clipRect: Rect2D
    public var scrollGroup: UInt32
    public var text: String
    public var placeholder: String
    public var isMultiline: Bool
    public var isSecure: Bool
    public var font: FontSpec
    public var textColor: ColorRGBA
    public var placeholderColor: ColorRGBA
    public var backgroundColor: ColorRGBA
    public var borderColor: ColorRGBA
    public var cornerRadius: Float
    /// Text inset inside `frame` (horizontal, vertical).
    public var padding: Size2D

    public init(id: String, nodeID: UInt64 = 0, frame: Rect2D, clipRect: Rect2D = .infinite, scrollGroup: UInt32 = 0,
                text: String, placeholder: String = "", isMultiline: Bool = false, isSecure: Bool = false,
                font: FontSpec = .body, textColor: ColorRGBA = .text, placeholderColor: ColorRGBA = .muted,
                backgroundColor: ColorRGBA = .surface, borderColor: ColorRGBA = .track, cornerRadius: Float = 6,
                padding: Size2D = Size2D(width: 8, height: 6)) {
        self.id = id
        self.nodeID = nodeID
        self.frame = frame
        self.clipRect = clipRect
        self.scrollGroup = scrollGroup
        self.text = text
        self.placeholder = placeholder
        self.isMultiline = isMultiline
        self.isSecure = isSecure
        self.font = font
        self.textColor = textColor
        self.placeholderColor = placeholderColor
        self.backgroundColor = backgroundColor
        self.borderColor = borderColor
        self.cornerRadius = cornerRadius
        self.padding = padding
    }
}

// MARK: - Space resolution

extension RenderScene {
    /// Primary (first) scroll region: the target of the legacy single-offset APIs (`scrollOffsetY`).
    /// Scenes built by hand with only `scrollViewport` get a synthesized vertical region with id `""`.
    public var primaryScrollRegion: ScrollRegionInfo? {
        if let first = scrollRegions.min(by: { $0.groupId < $1.groupId }) { return first }
        guard scrollViewport.width > 0 || scrollViewport.height > 0 || scrollContentHeight > 0 else { return nil }
        return ScrollRegionInfo(id: "", groupId: 1, viewport: scrollViewport,
                                contentSize: Size2D(width: scrollViewport.width, height: scrollContentHeight))
    }

    /// Scroll regions including the synthesized legacy region for hand-built scenes.
    public var effectiveScrollRegions: [ScrollRegionInfo] {
        if !scrollRegions.isEmpty { return scrollRegions }
        return primaryScrollRegion.map { [$0] } ?? []
    }

    /// Resolves every coordinate space (index = group id, 0 = the view) for the given runtime state.
    /// Parents always have smaller ids than their children, so one ordered pass suffices.
    public func resolveSpaces(scrollOffset: (ScrollRegionInfo) -> Point2D,
                              transform: (TransformRegionInfo) -> GroupTransform) -> [SpaceTransform] {
        resolveSpaces(scrollOffset: scrollOffset, transform: transform,
                      spatial: { _, declared in declared }, camera: { $0.camera })
    }

    /// Resolves every coordinate space including 3D viewports and `Surface3D` planes.
    /// `spatial(id, declared)` returns the current placement of a layer; `camera` the viewport's camera.
    public func resolveSpaces(scrollOffset: (ScrollRegionInfo) -> Point2D,
                              transform: (TransformRegionInfo) -> GroupTransform,
                              spatial: (String, Transform3D) -> Transform3D,
                              camera: (Viewport3DInfo) -> Camera3D) -> [SpaceTransform] {
        let scrolls = effectiveScrollRegions
        guard !scrolls.isEmpty || !transformRegions.isEmpty || has3D else { return [.identity] }
        var count = 1
        for region in scrolls { count = max(count, Int(region.groupId) + 1) }
        for region in transformRegions { count = max(count, Int(region.groupId) + 1) }
        for region in viewports3D { count = max(count, Int(region.groupId) + 1) }
        for region in spatialLayers { count = max(count, Int(region.groupId) + 1) }
        var table = [SpaceTransform](repeating: .identity, count: count)
        func parent(_ group: UInt16) -> SpaceTransform { Int(group) < table.count ? table[Int(group)] : .identity }
        func scroll(_ region: ScrollRegionInfo) {
            let offset = region.clamp(scrollOffset(region))
            table[Int(region.groupId)] = parent(region.parentGroup).composed(
                scale: 1, translation: Point2D(x: -offset.x, y: -offset.y),
                clip: region.viewport.intersected(with: region.clipRect))
        }
        func group(_ region: TransformRegionInfo) {
            let t = transform(region)
            let o = region.frame.origin
            let b = Point2D(x: o.x * (1 - t.scale) + t.offset.x, y: o.y * (1 - t.scale) + t.offset.y)
            let bounds = region.clips ? region.frame.intersected(with: region.clipRect) : region.clipRect
            table[Int(region.groupId)] = parent(region.parentGroup).composed(scale: t.scale, translation: b, clip: bounds)
        }
        guard has3D else {
            // 2D fast path: merge the two id-ordered lists (unchanged from v0.7).
            var i = 0, j = 0
            let transforms = transformRegions
            while i < scrolls.count || j < transforms.count {
                if j >= transforms.count || (i < scrolls.count && scrolls[i].groupId < transforms[j].groupId) {
                    scroll(scrolls[i])
                    i += 1
                } else {
                    group(transforms[j])
                    j += 1
                }
            }
            return table
        }
        enum Entry { case scroll(Int), transform(Int), viewport(Int), layer(Int) }
        var entries = [(UInt16, Entry)]()
        entries.reserveCapacity(scrolls.count + transformRegions.count + viewports3D.count + spatialLayers.count)
        for (k, r) in scrolls.enumerated() { entries.append((r.groupId, .scroll(k))) }
        for (k, r) in transformRegions.enumerated() { entries.append((r.groupId, .transform(k))) }
        for (k, r) in viewports3D.enumerated() { entries.append((r.groupId, .viewport(k))) }
        for (k, r) in spatialLayers.enumerated() { entries.append((r.groupId, .layer(k))) }
        entries.sort { $0.0 < $1.0 }
        var slots: UInt32 = 0
        let view = Size2D(width: max(viewport.width, 1), height: max(viewport.height, 1))
        for (_, entry) in entries {
            switch entry {
            case .scroll(let k): scroll(scrolls[k])
            case .transform(let k): group(transformRegions[k])
            case .viewport(let k):
                let vp = viewports3D[k]
                var base = parent(vp.parentGroup)
                base.projection = nil  // Nested viewports re-project from their flat frame.
                let frame = base.toFlat(vp.frame)
                let cam = camera(vp)
                // Map the camera's NDC (-1...1 over `frame`) into the whole view's clip space.
                let sx = frame.width / view.width, sy = frame.height / view.height
                let bx = (2 * frame.x + frame.width) / view.width - 1
                let by = 1 - (2 * frame.y + frame.height) / view.height
                let place = simd_float4x4(columns: (SIMD4(sx, 0, 0, 0), SIMD4(0, sy, 0, 0), SIMD4(0, 0, 1, 0),
                                                    SIMD4(bx, by, 0, 1)))
                slots += 1
                let projection = SpaceProjection(
                    viewProjection: place * cam.viewProjection(viewport: frame.size), model: matrix_identity_float4x4,
                    origin: SIMD2(frame.x, frame.y), viewport: view, opacity: 1, interactive: true, layerSlot: slots,
                    center: Point2D(x: frame.midX, y: frame.midY))
                table[Int(vp.groupId)] = SpaceTransform(scale: base.scale, translation: base.translation,
                                                        clip: base.flatVisible(vp.frame.intersected(with: vp.clipRect)),
                                                        projection: projection)
            case .layer(let k):
                let layer = spatialLayers[k]
                let host = parent(layer.parentGroup)
                guard let outer = host.projection else {
                    table[Int(layer.groupId)] = host
                    continue
                }
                let t = spatial(layer.id, layer.declared)
                let flat = host.toFlat(layer.frame)
                let local = Rect2D(x: flat.x - outer.origin.x, y: flat.y - outer.origin.y,
                                   width: flat.width, height: flat.height)
                slots += 1
                let projection = SpaceProjection(
                    viewProjection: outer.viewProjection, model: outer.model * t.modelMatrix(frame: local),
                    origin: outer.origin, viewport: view, opacity: outer.opacity * max(0, min(1, t.opacity)),
                    brightness: outer.brightness * max(0, min(1, t.depthBrightness)),
                    interactive: outer.interactive && t.interactive, layerSlot: slots,
                    center: Point2D(x: flat.midX, y: flat.midY))
                table[Int(layer.groupId)] = SpaceTransform(scale: host.scale, translation: host.translation,
                                                           clip: layer.clipRect == .infinite ? host.clip
                                                               : host.flatVisible(layer.clipRect),
                                                           projection: projection)
            }
        }
        return table
    }

    /// Per-frame placement of every mesh: its viewport's camera × its parent layer × its own transform.
    /// Meshes of invisible (opacity <= 0.001) placements are omitted.
    public func resolveMeshes(spaces: [SpaceTransform], spatial: (String, Transform3D) -> Transform3D,
                              camera: (Viewport3DInfo) -> Camera3D,
                              debugDepth: (String) -> Bool? = { _ in nil }) -> [ResolvedMesh3D] {
        guard !meshes3D.isEmpty else { return [] }
        var result = [ResolvedMesh3D]()
        result.reserveCapacity(meshes3D.count)
        for (index, instance) in meshes3D.enumerated() where !instance.mesh.isEmpty {
            guard let vp = viewports3D.first(where: { $0.id == instance.viewportID }),
                  Int(vp.groupId) < spaces.count, let root = spaces[Int(vp.groupId)].projection else { continue }
            var model = matrix_identity_float4x4
            var opacity: Float = 1
            var brightness: Float = 1
            if let id = instance.layerID, let layer = spatialLayers.first(where: { $0.id == id }),
               Int(layer.groupId) < spaces.count, let host = spaces[Int(layer.groupId)].projection {
                model = host.model
                opacity = host.opacity
                brightness = host.brightness
            }
            let t = spatial(instance.id, instance.transform)
            opacity *= max(0, min(1, t.opacity))
            brightness *= max(0, min(1, t.depthBrightness))
            guard opacity > 0.001 else { continue }
            model = model * instance.modelMatrix(t)
            let cam = camera(vp)
            let scissor = spaces[Int(vp.groupId)].clip
            result.append(ResolvedMesh3D(index: index, mvp: root.viewProjection * model, model: model,
                                         eye: cam.eyePosition, near: cam.near, far: cam.far, opacity: opacity,
                                         brightness: brightness,
                                         debugDepth: instance.debugDepth || (debugDepth(vp.id) ?? vp.debugDepthBuffer),
                                         reliefInk: instance.mesh.reliefInk,
                                         scissor: scissor, depthBuffer: vp.depthBuffer))
        }
        return result
    }

    /// Declared placement of `Surface3D(id:)` or `Scene3D(id:)` in this scene.
    public func declaredTransform3D(id: String) -> Transform3D? {
        spatialLayers.first { $0.id == id }?.declared ?? meshes3D.first { $0.id == id }?.transform
    }

    /// Spaces with only the legacy primary vertical offset applied.
    public func legacySpaces(scrollOffsetY: Float) -> [SpaceTransform] {
        let primary = primaryScrollRegion?.groupId
        return resolveSpaces(scrollOffset: { $0.groupId == primary ? Point2D(x: 0, y: scrollOffsetY) : .zero },
                             transform: { $0.declared })
    }

    /// Topmost hit region containing `point` (view coordinates), honouring every space's mapping and clip,
    /// the region's own content clip, zIndex and paint order. `filter` restricts the candidates.
    ///
    /// Regions on 3D planes are ray-cast through the plane's inverse homography. Non-interactive or invisible
    /// layers are skipped, and when two hits lie on different layers the one closest to the camera wins.
    public func hitRegion(at point: Point2D, spaces: [SpaceTransform],
                          where filter: ((HitRegion) -> Bool)? = nil) -> HitRegion? {
        var best: HitRegion?
        var bestDepth: Float = 0
        var bestSlot: UInt32 = 0
        for region in hitRegions {
            let space = Int(region.scrollGroup) < spaces.count ? spaces[Int(region.scrollGroup)] : .identity
            guard let (local, depth) = space.hit(point) else { continue }
            guard region.frame.contains(local), region.clipRect.contains(local) else { continue }
            if let filter, !filter(region) { continue }
            let slot = space.projection?.layerSlot ?? 0
            if let current = best {
                let wins: Bool
                if slot != 0 && bestSlot != 0 && slot != bestSlot
                    && abs(depth - bestDepth) > 1e-3 * max(1, min(depth, bestDepth)) {
                    wins = depth < bestDepth
                } else {
                    wins = region.zIndex > current.zIndex || (region.zIndex == current.zIndex && region.order >= current.order)
                }
                if wins {
                    best = region
                    bestDepth = depth
                    bestSlot = slot
                }
            } else {
                best = region
                bestDepth = depth
                bestSlot = slot
            }
        }
        return best
    }

    /// View-space rect of `frame` inside `group`, clipped by the space and by `clipRect` (content space).
    /// On a 3D plane this is the bounding box of the projected corners (`.zero` when behind the camera).
    public func visibleRect(_ frame: Rect2D, clipRect: Rect2D, group: UInt32, spaces: [SpaceTransform]) -> Rect2D {
        let space = Int(group) < spaces.count ? spaces[Int(group)] : .identity
        return space.visible(frame.intersected(with: clipRect))
    }

    /// Accessibility nodes to expose for the given spaces. A `Surface3D` with an `accessibilitySummary`
    /// collapses to its single summary element while it is recessed (projected scale below
    /// `SpatialLayerInfo.summaryCollapseScale`), non-interactive or invisible; otherwise the summary is hidden.
    /// Nodes on invisible layers are omitted.
    public func accessibleNodes(spaces: [SpaceTransform]) -> [AccessibilityNode] {
        guard has3D else { return accessibilityNodes }
        var collapsed = [UInt16]()
        var hiddenSummaries = Set<UInt64>()
        for layer in spatialLayers where layer.summaryNodeID != 0 {
            let projection = Int(layer.groupId) < spaces.count ? spaces[Int(layer.groupId)].projection : nil
            let recessed = projection.map {
                $0.minScale < SpatialLayerInfo.summaryCollapseScale || !$0.interactive || $0.opacity <= 0.001
            } ?? false
            if recessed { collapsed.append(layer.groupId) } else { hiddenSummaries.insert(layer.summaryNodeID) }
        }
        return accessibilityNodes.filter { node in
            if hiddenSummaries.contains(node.id) { return false }
            let space = Int(node.scrollGroup) < spaces.count ? spaces[Int(node.scrollGroup)] : .identity
            if let projection = space.projection, projection.opacity <= 0.001 { return false }
            guard !collapsed.isEmpty, node.scrollGroup != 0 else { return true }
            if spatialLayers.contains(where: { $0.summaryNodeID == node.id }) { return true }
            let chain = spaceChain(node.scrollGroup)
            return !collapsed.contains { chain.contains($0) }
        }
    }

    /// Ancestor chain of `group` (innermost first), excluding 0.
    public func spaceChain(_ group: UInt32) -> [UInt16] {
        guard var current = UInt16(exactly: group) else { return [] }
        var chain = [UInt16]()
        var guardCount = 0
        while current != 0 && guardCount < 1024 {
            chain.append(current)
            guardCount += 1
            if let s = effectiveScrollRegions.first(where: { $0.groupId == current }) {
                current = s.parentGroup
            } else if let t = transformRegions.first(where: { $0.groupId == current }) {
                current = t.parentGroup
            } else if let l = spatialLayers.first(where: { $0.groupId == current }) {
                current = l.parentGroup
            } else if let v = viewports3D.first(where: { $0.groupId == current }) {
                current = v.parentGroup
            } else {
                break
            }
        }
        return chain
    }
}
