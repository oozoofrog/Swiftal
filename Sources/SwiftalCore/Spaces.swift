import Foundation
import os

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

/// Resolved content → view mapping of one coordinate space: `view = content * scale + translation`,
/// visible only inside `clip` (view coordinates).
public struct SpaceTransform: Equatable, Sendable {
    public var scale: Float
    public var translation: Point2D
    public var clip: Rect2D

    public init(scale: Float = 1, translation: Point2D = .zero, clip: Rect2D = .infinite) {
        self.scale = scale
        self.translation = translation
        self.clip = clip
    }

    public static let identity = SpaceTransform()

    public func toView(_ p: Point2D) -> Point2D {
        Point2D(x: p.x * scale + translation.x, y: p.y * scale + translation.y)
    }

    public func toContent(_ p: Point2D) -> Point2D {
        Point2D(x: (p.x - translation.x) / scale, y: (p.y - translation.y) / scale)
    }

    public func toView(_ r: Rect2D) -> Rect2D {
        let o = toView(r.origin)
        return Rect2D(x: o.x, y: o.y, width: r.width * scale, height: r.height * scale)
    }

    /// Rect in view coordinates, clipped to the space's visible region.
    public func visible(_ r: Rect2D) -> Rect2D { toView(r).intersected(with: clip) }

    func composed(scale k: Float, translation b: Point2D, clip rect: Rect2D) -> SpaceTransform {
        SpaceTransform(scale: scale * k,
                       translation: Point2D(x: scale * b.x + translation.x, y: scale * b.y + translation.y),
                       clip: visible(rect))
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

    private static let table = OSAllocatedUnfairLock(initialState: [String: UInt32]())

    /// Process-wide interned numeric id for `name` (never 0). Carried in `RenderPrimitive.streamID`.
    public var id: UInt32 { Self.id(for: name) }

    public static func id(for name: String) -> UInt32 {
        table.withLock { table in
            if let id = table[name] { return id }
            let id = UInt32(table.count + 1)
            table[name] = id
            return id
        }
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
        let scrolls = effectiveScrollRegions
        guard !scrolls.isEmpty || !transformRegions.isEmpty else { return [.identity] }
        var count = 1
        for region in scrolls { count = max(count, Int(region.groupId) + 1) }
        for region in transformRegions { count = max(count, Int(region.groupId) + 1) }
        var table = [SpaceTransform](repeating: .identity, count: count)
        var i = 0, j = 0
        let transforms = transformRegions
        while i < scrolls.count || j < transforms.count {
            if j >= transforms.count || (i < scrolls.count && scrolls[i].groupId < transforms[j].groupId) {
                let region = scrolls[i]
                i += 1
                let parent = Int(region.parentGroup) < table.count ? table[Int(region.parentGroup)] : .identity
                let offset = region.clamp(scrollOffset(region))
                table[Int(region.groupId)] = parent.composed(
                    scale: 1, translation: Point2D(x: -offset.x, y: -offset.y),
                    clip: region.viewport.intersected(with: region.clipRect))
            } else {
                let region = transforms[j]
                j += 1
                let parent = Int(region.parentGroup) < table.count ? table[Int(region.parentGroup)] : .identity
                let t = transform(region)
                let o = region.frame.origin
                let b = Point2D(x: o.x * (1 - t.scale) + t.offset.x, y: o.y * (1 - t.scale) + t.offset.y)
                let bounds = region.clips ? region.frame.intersected(with: region.clipRect) : region.clipRect
                table[Int(region.groupId)] = parent.composed(scale: t.scale, translation: b, clip: bounds)
            }
        }
        return table
    }

    /// Spaces with only the legacy primary vertical offset applied.
    public func legacySpaces(scrollOffsetY: Float) -> [SpaceTransform] {
        let primary = primaryScrollRegion?.groupId
        return resolveSpaces(scrollOffset: { $0.groupId == primary ? Point2D(x: 0, y: scrollOffsetY) : .zero },
                             transform: { $0.declared })
    }

    /// Topmost hit region containing `point` (view coordinates), honouring every space's mapping and clip,
    /// the region's own content clip, zIndex and paint order. `filter` restricts the candidates.
    public func hitRegion(at point: Point2D, spaces: [SpaceTransform],
                          where filter: ((HitRegion) -> Bool)? = nil) -> HitRegion? {
        var best: HitRegion?
        for region in hitRegions {
            let space = Int(region.scrollGroup) < spaces.count ? spaces[Int(region.scrollGroup)] : .identity
            guard space.clip.contains(point) else { continue }
            let local = space.toContent(point)
            guard region.frame.contains(local), region.clipRect.contains(local) else { continue }
            if let filter, !filter(region) { continue }
            if let current = best {
                if region.zIndex > current.zIndex || (region.zIndex == current.zIndex && region.order >= current.order) {
                    best = region
                }
            } else {
                best = region
            }
        }
        return best
    }

    /// View-space rect of `frame` inside `group`, clipped by the space and by `clipRect` (content space).
    public func visibleRect(_ frame: Rect2D, clipRect: Rect2D, group: UInt32, spaces: [SpaceTransform]) -> Rect2D {
        let space = Int(group) < spaces.count ? spaces[Int(group)] : .identity
        return space.visible(frame.intersected(with: clipRect))
    }

    /// Ancestor chain of `group` (innermost first), excluding 0.
    public func spaceChain(_ group: UInt32) -> [UInt16] {
        var chain = [UInt16]()
        var current = UInt16(truncatingIfNeeded: group)
        var guardCount = 0
        while current != 0 && guardCount < 1024 {
            chain.append(current)
            guardCount += 1
            if let s = effectiveScrollRegions.first(where: { $0.groupId == current }) {
                current = s.parentGroup
            } else if let t = transformRegions.first(where: { $0.groupId == current }) {
                current = t.parentGroup
            } else {
                break
            }
        }
        return chain
    }
}
