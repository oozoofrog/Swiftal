import Foundation

/// GPU instanced SDF primitive kinds supported by SwiftalMetal's single-pass uber-shader.
public enum PrimitiveKind: UInt32, Equatable, Hashable, Sendable {
    /// Continuous rounded rectangle (fill + border + optional outer glow).
    case roundedRect = 0
    /// Octagonal chamfered card (cut corners of size `cornerRadius`).
    case chamferRect = 1
    /// Circle or ring (`param0`: ring thickness; 0 = filled disc, >0 = stroked ring; `param1`: sweep fraction 0...1).
    case circle = 2
    /// Segmented or continuous progress/heat bar (`param0`: fill fraction 0...1, `param1`: segment count, `param2`: gap px).
    case heatBar = 3
    /// Anti-aliased glowing line segment (`param0..3` = x1, y1, x2, y2 in viewport points; `borderWidth` = stroke thickness).
    case lineSegment = 4
    /// Liquid-glass translucent card (`param0`: specular strength 0...1, `param1`: tint opacity 0...1, `param2`: blur radius and `param3`: refraction in points).
    case glassPanel = 5
    /// Zero-copy GPU ring-buffer sparkline slot (`streamID` selects a registered `GPURingStream`, `param0`: stroke width, `param1`: fill alpha, `param2`: reserved slots or zero to stretch).
    case sparklineSlot = 6
    /// RGBA texture quad (`streamID` = `TextureKey.id`, `param0...3` = normalized UV rect, `cornerRadius`,
    /// `fill` = multiplicative tint, `contentMode` = fit / fill / stretch).
    case image = 7
    /// Soft drop shadow (`fill` = shadow colour, `glowRadius` = blur radius, `cornerRadius`,
    /// `param0` = casting shape: 0 rounded rect, 1 chamfer, 2 circle). Frame already includes the offset.
    case shadow = 8
}

/// Explicit so an offscreen render never depends on the host application's active appearance.
public enum GlassAppearance: Sendable {
    case light, dark
}

/// Measured optics for a Swiftal scene. These do not invoke system views.
/// Raw values are part of the SwiftalMetal instance format.
public enum GlassProfile: UInt8, Sendable, CaseIterable {
    case macOSRegular = 1, macOSClear, iOSRegular, iOSClear
}

/// Flat POD-friendly render primitive emitted by SwiftalDSL's background layout pass
/// and uploaded directly to a triple-buffered Metal instance buffer.
public struct RenderPrimitive: Equatable, Sendable {
    // v0.7 fields sit in former padding (after `kind` and `streamID`), so the struct stays 240 bytes:
    // 10k-node scenes copy every primitive through layout, emit and upload.
    public var frame: Rect2D
    public var kind: PrimitiveKind
    /// Bits 0-1: `ImageContentMode`; bits 2-4: glass profile; bit 5: dark glass; bit 6: window glass; bit 7: linear gradient present.
    package var styleFlags: UInt8
    /// Bit 0 belongs to the content mode on images and to spatial rotation on line segments.
    package static let spinningPointBit: UInt8 = 1
    public var isSpinningPoint: Bool { kind == .lineSegment && styleFlags & Self.spinningPointBit != 0 }
    /// Bit 1 on line segments selects steady flow along a short path.
    package static let flowPointBit: UInt8 = 2
    public var isFlowPoint: Bool { kind == .lineSegment && styleFlags & Self.flowPointBit != 0 }
    /// Gradient angle as a fraction of a full turn (`LinearGradient.packAngle`).
    /// Images have no gradient and keep `TextureKey.check` here.
    package var gradientAngleBits: UInt16
    public var fill: ColorRGBA
    public var borderColor: ColorRGBA
    public var borderWidth: Float
    public var cornerRadius: Float
    public var glowRadius: Float
    public var opacity: Float
    public var param0: Float
    public var param1: Float
    public var param2: Float
    public var param3: Float
    public var clipRect: Rect2D
    public var zIndex: Int32
    package static let windowGlassBit: UInt8 = 0x40
    /// Window surfaces use param2 for blur in points and param3 for the profile displacement multiplier.
    public var isWindowGlass: Bool { glassProfile != nil && styleFlags & Self.windowGlassBit != 0 }

    /// A profile supplies size-dependent blur and refraction in place of param2/3.
    /// Set to nil to return to explicit point values.
    public var glassProfile: GlassProfile? {
        get { kind == .glassPanel ? GlassProfile(rawValue: (styleFlags >> 2) & 7) : nil }
        set {
            guard kind == .glassPanel else { return }
            styleFlags = (styleFlags & ~0x1C) | ((newValue?.rawValue ?? 0) << 2)
        }
    }
    public var glassAppearance: GlassAppearance {
        get { kind == .glassPanel && styleFlags & 0x20 != 0 ? .dark : .light }
        set {
            guard kind == .glassPanel else { return }
            if newValue == .dark { styleFlags |= 0x20 } else { styleFlags &= ~0x20 }
        }
    }
    /// For glass this slot identifies a shared material. Zero keeps the panel independent.
    public var glassGroup: UInt32 {
        get { kind == .glassPanel ? streamID : 0 }
        set { if kind == .glassPanel { streamID = newValue } }
    }
    public var streamID: UInt32
    /// Gradient end colour, RGBA8 (`LinearGradient.packColor`); the start colour is `fill`.
    /// Images keep the texture id that their `TextureKey.check` belongs to.
    package var gradientEndRGBA: UInt32
    public var nodeID: UInt64
    public var scrollGroup: UInt32
    /// Paint segment (sits in the padding before `effect`): bumped around every `Surface3D`, so a surface's
    /// shapes and text composite together instead of all text of one z index painting over later surfaces.
    /// Always 0 in 2D scenes.
    package var paintSegment: UInt32 = 0
    public var effect: GPUEffectDescriptor?
    public var motion: PrimitiveMotion
    package static let gradientBit: UInt8 = 0x80

    package var hasGradient: Bool { styleFlags & Self.gradientBit != 0 }

    /// Optional linear gradient for rounded rects, chamfers, circles and glass panels.
    /// The start colour is stored in `fill`, so assigning a gradient also sets `fill`. The end colour is kept
    /// at 8 bits per channel and the angle at 1/65536 of a turn.
    public var gradient: LinearGradient? {
        get {
            hasGradient ? LinearGradient(startColor: fill, endColor: LinearGradient.unpackColor(gradientEndRGBA),
                                         angleRadians: LinearGradient.unpackAngle(gradientAngleBits)) : nil
        }
        set {
            if let newValue {
                fill = newValue.startColor
                gradientEndRGBA = LinearGradient.packColor(newValue.endColor)
                gradientAngleBits = LinearGradient.packAngle(newValue.angleRadians)
                styleFlags |= Self.gradientBit
            } else if hasGradient {
                styleFlags &= ~Self.gradientBit
                gradientEndRGBA = 0
                gradientAngleBits = 0
            }
        }
    }

    /// Image fitting for `.image` primitives.
    public var contentMode: ImageContentMode {
        get { ImageContentMode(rawValue: styleFlags & 0x3) ?? .stretch }
        set { styleFlags = (styleFlags & ~0x3) | newValue.rawValue }
    }

    /// `TextureKey.check` of an image, or 0 when only `streamID` is known. Clients can assign `streamID` and
    /// `gradient`, so the check counts only for the id it was stored with.
    package var textureCheck: UInt16 {
        kind == .image && !hasGradient && gradientEndRGBA == streamID ? gradientAngleBits : 0
    }

    package func with(texture key: TextureKey) -> RenderPrimitive {
        var copy = self
        copy.streamID = key.id
        copy.gradientEndRGBA = copy.streamID
        copy.gradientAngleBits = key.check
        return copy
    }

    public var requiresBackdrop: Bool {
        kind == .glassPanel && (param2 > 0 || param3 > 0 || glassProfile != nil)
    }

    public init(
        frame: Rect2D,
        kind: PrimitiveKind,
        fill: ColorRGBA = .clear,
        borderColor: ColorRGBA = .clear,
        borderWidth: Float = 0,
        cornerRadius: Float = 0,
        glowRadius: Float = 0,
        opacity: Float = 1,
        param0: Float = 0,
        param1: Float = 0,
        param2: Float = 0,
        param3: Float = 0,
        clipRect: Rect2D = .infinite,
        zIndex: Int32 = 0,
        streamID: UInt32 = 0,
        nodeID: UInt64 = 0,
        motion: PrimitiveMotion = .none,
        scrollGroup: UInt32 = 0,
        effect: GPUEffectDescriptor? = nil
    ) {
        // Same signature and trivial body as v0.6 so it stays inlinable in the layout hot path;
        // set `gradient` / `contentMode` afterwards.
        self.scrollGroup = scrollGroup
        self.effect = effect
        self.gradientEndRGBA = 0
        self.gradientAngleBits = 0
        self.styleFlags = 0
        self.frame = frame
        self.kind = kind
        self.fill = fill
        self.borderColor = borderColor
        self.borderWidth = borderWidth
        self.cornerRadius = cornerRadius
        self.glowRadius = glowRadius
        self.opacity = opacity
        self.param0 = param0
        self.param1 = param1
        self.param2 = param2
        self.param3 = param3
        self.clipRect = clipRect
        self.zIndex = zIndex
        self.streamID = streamID
        self.nodeID = nodeID
        self.motion = motion
    }
}

public struct TextRun: Equatable, Sendable {
    package var spans: [Markdown.Span] = [] { didSet { glyphs.shaped = nil } }
    /// Set it last: another text or style needs other glyphs.
    package var glyphs = RunGlyphs()
    public var scrollGroup: UInt32
    /// See `RenderPrimitive.paintSegment`.
    package var paintSegment: UInt32 = 0
    public var lineLimit: Int? { didSet { glyphs.shaped = nil } }
    public var truncationMode: TextTruncationMode { didSet { glyphs.shaped = nil } }
    public var text: String { didSet { glyphs.shaped = nil } }
    public var frame: Rect2D
    public var font: FontSpec { didSet { glyphs.shaped = nil } }
    public var color: ColorRGBA
    public var alignment: TextAlignment
    public var opacity: Float
    public var clipRect: Rect2D
    public var zIndex: Int32
    public var nodeID: UInt64

    public init(
        text: String,
        frame: Rect2D,
        font: FontSpec = .body,
        color: ColorRGBA = .text,
        alignment: TextAlignment = .leading,
        opacity: Float = 1,
        clipRect: Rect2D = .infinite,
        zIndex: Int32 = 0,
        nodeID: UInt64 = 0,
        scrollGroup: UInt32 = 0,
        lineLimit: Int? = nil,
        truncationMode: TextTruncationMode = .tail
    ) {
        self.scrollGroup = scrollGroup
        self.lineLimit = lineLimit
        self.truncationMode = truncationMode
        self.text = text
        self.frame = frame
        self.font = font
        self.color = color
        self.alignment = alignment
        self.opacity = opacity
        self.clipRect = clipRect
        self.zIndex = zIndex
        self.nodeID = nodeID
    }
}

public struct NumericTextSlot: Equatable, Sendable {
    public var scrollGroup: UInt32
    /// See `RenderPrimitive.paintSegment`.
    package var paintSegment: UInt32 = 0
    public var frame: Rect2D
    public var font: FontSpec
    public var color: ColorRGBA
    public var alignment: TextAlignment
    public var opacity: Float
    public var clipRect: Rect2D
    public var zIndex: Int32
    public var nodeID: UInt64
    public var streamID: UInt32
    public var maxSlots: Int
    /// Fixed slot advance in points. `0` uses the font's widest tabular digit advance.
    public var slotAdvance: Float
    /// Characters pre-warmed into the glyph atlas at scene preparation time.
    public var charset: String

    public init(
        streamID: UInt32,
        frame: Rect2D,
        font: FontSpec = .readout,
        color: ColorRGBA = .text,
        alignment: TextAlignment = .trailing,
        opacity: Float = 1,
        clipRect: Rect2D = .infinite,
        zIndex: Int32 = 0,
        nodeID: UInt64 = 0,
        scrollGroup: UInt32 = 0,
        maxSlots: Int = 8,
        slotAdvance: Float = 0,
        charset: String = GPUNumericStream.telemetryCharset
    ) {
        self.scrollGroup = scrollGroup
        self.frame = frame
        self.font = font
        self.color = color
        self.alignment = alignment
        self.opacity = opacity
        self.clipRect = clipRect
        self.zIndex = zIndex
        self.nodeID = nodeID
        self.streamID = streamID
        self.maxSlots = max(1, maxSlots)
        self.slotAdvance = max(0, slotAdvance)
        self.charset = charset
    }
}

public struct HitRegion: Equatable, Sendable {
    public var nodeID: UInt64
    public var frame: Rect2D
    public var clipRect: Rect2D
    public var zIndex: Int32
    public var scrollGroup: UInt32
    public var cursor: PointerCursor
    public var order: Int

    public init(nodeID: UInt64, frame: Rect2D, clipRect: Rect2D = .infinite, zIndex: Int32 = 0, order: Int = 0,
                scrollGroup: UInt32 = 0, cursor: PointerCursor = .arrow) {
        self.scrollGroup = scrollGroup
        self.cursor = cursor
        self.nodeID = nodeID
        self.frame = frame
        self.clipRect = clipRect
        self.zIndex = zIndex
        self.order = order
    }
}

/// A GPU-only flow of fragments sampled from the composited scene. The
/// attractor lives in the declaring canvas's coordinate space, like a shape.
public struct ParticleAttraction: Equatable, Sendable {
    public enum Playback: Sendable, Equatable {
        case repeating
        /// One inward pass. The source stays dissolved even under the pointer or keyboard focus.
        case hold
        /// Collect the fragments in an orbit. An optional commit accelerates
        /// the remaining inward pass. Release dissolves the focal artwork.
        case orbit(commit: Double?, release: Double?)
        /// Emit the receiving scene from the focus at pulseStart.
        case burst
    }
    /// Inclination and roll are radians. Reversing inclination exchanges the near and far arcs.
    public struct Vortex: Sendable, Equatable {
        public var inclination, roll, turns: Float
        public init(inclination: Float, roll: Float, turns: Float) {
            self.inclination = inclination
            self.roll = roll
            self.turns = turns
        }
    }
    /// Two model-space positions relative to the focus. Positive Z points toward the camera.
    @frozen public struct BurstPoint: Equatable, Sendable {
        package let start, end, tint: SIMD4<Float>

        public init(from: SIMD3<Float>, to: SIMD3<Float>, diameter: Float, color: ColorRGBA) {
            start = SIMD4(from, diameter)
            end = SIMD4(to, 0)
            tint = SIMD4(color.r, color.g, color.b, color.a)
        }
    }

    /// The emitters move to their final vertices before breaking apart. The remaining
    /// points animate with them but never appear in the restored scene texture.
    public struct BurstSource: Equatable, Sendable {
        package let points: [BurstPoint]
        package let emitterCount: Int
        package private(set) var scale: Float

        /// Reuse the immutable samples across viewport sizes.
        public func scaled(by factor: Float) -> Self {
            var copy = self
            copy.scale *= factor
            return copy
        }

        public init(emitters: [BurstPoint], surrounding: [BurstPoint], scale: Float = 1) {
            self.points = emitters + surrounding
            self.emitterCount = emitters.count
            self.scale = scale
        }
    }

    public var timing = Timing()
    public var style = Style()
    public var animation = Animation()
    /// Restrict both sampled content and moving fragments to this viewport rectangle.
    public var region: Rect2D?
    public var burstSource: BurstSource?
    public var vortex: Vortex?
    public static let absorptionDuration = 22.0
    public static let compressionDuration = 1.8
    public static let burstDuration = 3.2
    public var playback: Playback = .repeating
    /// Visible diameter of the object at the focus, independent of its hit area.
    public var focalDiameter: Float = 0
    /// During an orbit, dissolve only the scene below this glyph overlay.
    /// The overlay assembles from the focus during absorption. Following bands
    /// appear at the end of absorption and stay above the mesh through the hold.
    public var foregroundMeshID: String?
    /// During an isolated orbit, gather the source into one luminous core
    /// before sending fragments to the overlay and its following bands together.
    public var plasmaFormation: Bool = false

    /// Optional paired transition. During an isolated orbit, form a prism and
    /// reveal a relief from its nearest vertices. During burst, reveal the
    /// receiving raster in place. Contact offsets are in viewport points.
    public struct PrismTransition: Equatable, Sendable {
        /// How the receiving prism writes the live raster when no ray field is configured.
        public enum Drawing: Int, Sendable {
            case scan = 1
            case refraction
            case resonance
        }
        public var drawing: Drawing? = nil
        /// Optional tile and ray parameters for the receiving raster.
        public var rayField: RasterRayField? = nil
        /// Normalized assembly progress in 0...1. The primary offset fades to zero
        /// from x to y and the secondary from z to w. Nil disables vertex approach.
        public var approachWindow: SIMD4<Float>? = nil
        /// Emit a shallow ripple as the assembly passes each contact.
        public var contactWake: Bool = false
        /// At normalized assembly progress x the front starts crossing the graphics
        /// plane. At y the back is fully visible. The back (z) and front (w) are
        /// mesh Z coordinates in final projected view points, with +Z toward the viewer.
        /// A valid crossing takes precedence over `contactWake`.
        public var depthCrossing: SIMD4<Float>? = nil

        package var validatedDepthCrossing: SIMD4<Float>? {
            guard let d = depthCrossing,
                  d.x.isFinite, d.y.isFinite, d.z.isFinite, d.w.isFinite,
                  0 <= d.x, d.x < d.y, d.y <= 1, d.z < d.w else { return nil }
            return d
        }

        public var extent: Float
        public var contacts: SIMD4<Float>
        public var focusLayerID: String?
        public init(extent: Float, contacts: SIMD4<Float>, focusLayerID: String? = nil) {
            self.extent = extent
            self.contacts = contacts
            self.focusLayerID = focusLayerID
        }
    }
    public var prismTransition: PrismTransition?

    /// In an assembled orbit the mesh's RGB encodes its fully illuminated
    /// vertex colors. Pulse between the unlit tint and that baked light map.
    public struct OrbitLight: Equatable, Sendable {
        public var ambient: ColorRGBA
        public var emission: ColorRGBA
        /// Optional glass emitter. Match the rigid cloud's pivot, side, axis,
        /// initial quaternion (xyzw) and rate. Distances are in points.
        public struct Prism: Equatable, Sendable {
            public var side: Float
            public var axis: SIMD3<Float>
            public var orientation: SIMD4<Float>
            public var rate: Double
            public var focalDistance: Float
            /// Above this distance from the emitter, marks can drift upward.
            public var liftAbove: Float?

            public init(side: Float, axis: SIMD3<Float>, orientation: SIMD4<Float>,
                        rate: Double, focalDistance: Float, liftAbove: Float? = nil) {
                self.side = side
                self.axis = axis
                self.orientation = orientation
                self.rate = rate
                self.focalDistance = focalDistance
                self.liftAbove = liftAbove
            }
        }
        public var prism: Prism?

        public init(ambient: ColorRGBA, emission: ColorRGBA) {
            self.ambient = ambient
            self.emission = emission
        }
    }
    public var orbitLight: OrbitLight?
    /// Optional, sparse convergences in the settled glyph foreground.
    public var convergence: Convergence?
    /// Independent, color-only highlights while the foreground waits for commit.
    public var afterglow: Afterglow?
    public var center: Point2D
    public var protectedRadius: Float
    /// Optional luminous detail outside the center, given as two endpoints
    /// (x0, y0, x1, y1) in point offsets from the attractor. The pull stays centered.
    public var protectedSegment: SIMD4<Float> = .zero
    public var strength: Float
    /// Start time of the first inward wave in GPUMotionClock seconds.
    /// Reuse the start time when replacing a scene to preserve its position in the pass.
    public var pulseStart: Double?
    /// Fixed controls in viewport points that must remain legible.
    public var protectedRegion: Rect2D = .zero
    /// Preserve a bottom action row even if the source scrolls.
    public var protectedBottomInset: Float = 0
    public var scrollGroup: UInt32 = 0
    public var clipRect: Rect2D = .infinite

    public init(center: Point2D, protectedRadius: Float, strength: Float, pulseStart: Double? = nil) {
        self.center = center
        self.protectedRadius = protectedRadius
        self.strength = strength
        self.pulseStart = pulseStart
    }
}

/// Complete immutable snapshot produced off the main thread by SwiftalDSL and consumed by SwiftalMetal.
public struct RenderScene: Equatable, Sendable {
    public var accessibilityNodes: [AccessibilityNode]
    public var scrollViewport: Rect2D
    public var scrollContentHeight: Float
    public var viewport: Size2D
    public var scale: Float
    public var clearColor: ColorRGBA
    package var particleMorphs: [ParticleMorph] = []
    public var primitives: [RenderPrimitive]
    public var textRuns: [TextRun]
    public var numericTextSlots: [NumericTextSlot]
    public var hitRegions: [HitRegion]
    public var revision: UInt64
    public var layoutDurationUs: Double
    /// Every `ScrollView` in emission order (group ids ascending). The first is the legacy primary region.
    public var scrollRegions: [ScrollRegionInfo]
    /// Every `TransformGroup` / `PrimitiveEmitter.transformed` space in emission order.
    public var transformRegions: [TransformRegionInfo]
    /// Editable `TextField` / `TextArea` regions.
    public var textInputRegions: [TextInputRegion]
    /// Every `Viewport3D` (and implicit viewport of a standalone `Surface3D` / `Scene3D`) in emission order.
    public var viewports3D: [Viewport3DInfo]
    /// Every `Surface3D` in emission order (group ids ascending).
    public var spatialLayers: [SpatialLayerInfo]
    /// Opaque meshes and 3D lines of every `Scene3D`.
    public var meshes3D: [Mesh3DInstance]
    public var particleAttraction: ParticleAttraction?

    public init(
        viewport: Size2D = .zero,
        scale: Float = 2,
        clearColor: ColorRGBA = .ground,
        primitives: [RenderPrimitive] = [],
        textRuns: [TextRun] = [],
        hitRegions: [HitRegion] = [],
        revision: UInt64 = 0,
        layoutDurationUs: Double = 0,
        accessibilityNodes: [AccessibilityNode] = [],
        scrollViewport: Rect2D = .zero,
        scrollContentHeight: Float = 0,
        scrollRegions: [ScrollRegionInfo] = [],
        transformRegions: [TransformRegionInfo] = [],
        textInputRegions: [TextInputRegion] = [],
        viewports3D: [Viewport3DInfo] = [],
        spatialLayers: [SpatialLayerInfo] = [],
        meshes3D: [Mesh3DInstance] = [],
        particleAttraction: ParticleAttraction? = nil,
        numericTextSlots: [NumericTextSlot] = []
    ) {
        self.particleAttraction = particleAttraction
        self.numericTextSlots = numericTextSlots
        self.viewports3D = viewports3D
        self.spatialLayers = spatialLayers
        self.meshes3D = meshes3D
        self.scrollRegions = scrollRegions
        self.transformRegions = transformRegions
        self.textInputRegions = textInputRegions
        self.accessibilityNodes = accessibilityNodes
        self.scrollViewport = scrollViewport
        self.scrollContentHeight = scrollContentHeight
        self.viewport = viewport
        self.scale = scale
        self.clearColor = clearColor
        self.primitives = primitives
        self.textRuns = textRuns
        self.hitRegions = hitRegions
        self.revision = revision
        self.layoutDurationUs = layoutDurationUs
    }

    /// True when the scene contains a `Viewport3D` (depth pass, mesh pass and projected layers).
    public var has3D: Bool { !viewports3D.isEmpty }

    /// Vertical overflow of the primary scroll region (legacy single-ScrollView API).
    public var scrollOverflow: Float { max(0, scrollContentHeight - scrollViewport.height) }

    /// Topmost hit region containing `point` (respecting clips, zIndex, and paint order).
    /// `scrollOffsetY` applies to the primary scroll region only; see `hitRegion(at:spaces:where:)`.
    public func hitTest(_ point: Point2D, scrollOffsetY: Float = 0) -> UInt64? {
        hitRegion(at: point, scrollOffsetY: scrollOffsetY)?.nodeID
    }

    public func hitRegion(at point: Point2D, scrollOffsetY: Float = 0) -> HitRegion? {
        hitRegion(at: point, spaces: legacySpaces(scrollOffsetY: scrollOffsetY))
    }
}

/// Seam implemented by SwiftalMetal (and mock backends in tests) to receive background-built scenes & streams.
/// The engine calls it on the main actor.
@MainActor
public protocol SwiftalSceneConsumer: AnyObject, Sendable {
    /// The calls between `beginUpdate()` and `endUpdate()` belong to one published scene. They include the calls that
    /// `SwiftalEngine.onScenePublished` makes, and a consumer can show them together. Every other call stands alone.
    func beginUpdate()
    func endUpdate()
    func playScrollTransition(_ transition: ScrollTransition)
    func setScrollOffsetY(_ offset: Float)
    func setFocus(id: String?)
    func submit(scene: RenderScene)
    func registerStream(_ stream: GPURingStream)
    func registerNumericStream(_ stream: GPUNumericStream)
    /// Scroll offset of the region with `ScrollRegionInfo.id == id` (zero layout passes).
    func setScrollOffset(_ offset: Point2D, forRegion id: String)
    /// Pan / zoom of the transform group with `TransformRegionInfo.id == id` (zero layout passes).
    func setTransform(_ transform: GroupTransform, forGroup id: String)
    /// Replaces the camera of `Viewport3D(id:)` (zero layout passes, no scene rebuild).
    func setCamera3D(_ camera: Camera3D, forViewport id: String)
    /// Flies the camera of `transition.viewportID` on the GPU timeline (zero layout passes).
    func playCameraTransition(_ transition: CameraTransition, completion: (@MainActor @Sendable () -> Void)?)
    /// Places `Surface3D(id:)` / `Scene3D(id:)` (zero layout passes, no scene rebuild).
    func setSpatialTransform(_ transform: Transform3D, forLayer id: String)
    /// Flies `Surface3D(id:)` / `Scene3D(id:)` on the GPU timeline (zero layout passes).
    func playSpatialTransition(_ transition: SpatialTransition, completion: (@MainActor @Sendable () -> Void)?)
    /// Shades the meshes of `Viewport3D(id:)` by depth.
    func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String)
}

/// The place of the scene of one layout pass in its consumer.
package struct ScenePlace: Sendable {
    /// A later scene has a higher number.
    package let serial: UInt64
    /// The pass calls it once, outside the main actor, with all streams of the scene. With `isEarly` a frame can show the
    /// scene at once. The result goes to `submit(_:at:)`.
    package let prepare: @Sendable (RenderScene, [GPURingStream], [GPUNumericStream], _ isEarly: Bool) -> any Sendable

    package init(serial: UInt64, prepare: @escaping @Sendable (RenderScene, [GPURingStream], [GPUNumericStream], _ isEarly: Bool) -> any Sendable) {
        self.serial = serial
        self.prepare = prepare
    }
}

/// A consumer that prepares a scene in its layout pass and can draw it while the main actor is busy.
@MainActor
package protocol EarlySceneConsumer: SwiftalSceneConsumer {
    func reservePlace() -> ScenePlace
    /// Takes the place of `submit(scene:)`, together with the calls that belong to the scene.
    func submit(_ prepared: any Sendable, at place: ScenePlace)
    /// From now on the scene of `place` waits for `submit(_:at:)`. A frame can show it already.
    func holdScene(at place: ScenePlace)
}

/// Per-frame transform and phosphor intensity for the rendered content.
/// Clear color and interaction coordinates remain in the original viewport.
public struct CRTEnvelope: Hashable, Sendable {
    public var scaleX: Float
    public var scaleY: Float
    public var brightness: Float
    public var alpha: Float
    public var flash: Float
    /// Optional screen-space emission, independent of the collapsing content's opacity.
    public var phosphor: CRTPhosphor?

    public init(scaleX: Float = 1, scaleY: Float = 1, brightness: Float = 1,
                alpha: Float = 1, flash: Float = 0, phosphor: CRTPhosphor? = nil) {
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.brightness = brightness
        self.alpha = alpha
        self.flash = flash
        self.phosphor = phosphor
    }

    public static let identity = CRTEnvelope()
}

/// Beam height in points. Width is a fraction of the unscaled viewport.
public struct CRTPhosphor: Hashable, Sendable {
    public var beamWidthFraction, beamHeight, beamOpacity, dotOpacity, scanlineOpacity, bloomOpacity: Float

    public init(beamWidthFraction: Float = 1, beamHeight: Float = 4, beamOpacity: Float = 0,
                dotOpacity: Float = 0, scanlineOpacity: Float = 0, bloomOpacity: Float = 0) {
        self.beamWidthFraction = beamWidthFraction
        self.beamHeight = beamHeight
        self.beamOpacity = beamOpacity
        self.dotOpacity = dotOpacity
        self.scanlineOpacity = scanlineOpacity
        self.bloomOpacity = bloomOpacity
    }
}

/// Full-screen glass and phosphor controls. Time is a caller-driven phase in seconds.
public struct CRTScreenEffect: Hashable, Sendable {
    public var clockDriven: Bool
    public var enabled: Bool
    public var curvature, scanlineIntensity, grilleIntensity, chromaticAberration: Float
    public var vignette, bloom, glitchIntensity, time: Float
    /// Global cyberpsychosis strain `0...1`; shifts the Fury vignette from amber to crimson.
    public var strain: Float
    /// Peripheral heartbeat vignette `0...1` on the outer rim only (smooth ~0.6 Hz double bump).
    public var furyVignette: Float
    /// Normalized UV `[minX, minY, maxX, maxY]` that receives the full tear, chromatic split and
    /// block-mosh. Outside it the glitch is capped at `0.04`. `.zero` keeps the global glitch.
    public var tearRect: SIMD4<Float>
    /// Spatial 3-tap cyan/green/magenta hue trail `0...1`. Disabled under `reduceMotion`.
    public var sandevistan: Float
    /// Crimson/black noise crawling along the top and bottom 2.5% rim `0...1`.
    public var blackwall: Float
    /// Freezes heartbeat and crawl, and disables tearing, block-mosh and trails.
    public var reduceMotion: Bool

    public init(enabled: Bool = true, curvature: Float = 0.035, scanlineIntensity: Float = 0.34,
                grilleIntensity: Float = 0.36, chromaticAberration: Float = 0.0022,
                vignette: Float = 0.18, bloom: Float = 0.22, glitchIntensity: Float = 0, time: Float = 0,
                clockDriven: Bool = false, strain: Float = 0, furyVignette: Float = 0,
                tearRect: SIMD4<Float> = .zero, sandevistan: Float = 0, blackwall: Float = 0,
                reduceMotion: Bool = false) {
        self.strain = strain
        self.furyVignette = furyVignette
        self.tearRect = tearRect
        self.sandevistan = sandevistan
        self.blackwall = blackwall
        self.reduceMotion = reduceMotion
        self.clockDriven = clockDriven
        self.enabled = enabled
        self.curvature = curvature
        self.scanlineIntensity = scanlineIntensity
        self.grilleIntensity = grilleIntensity
        self.chromaticAberration = chromaticAberration
        self.vignette = vignette
        self.bloom = bloom
        self.glitchIntensity = min(1, max(0, glitchIntensity))
        self.time = time
    }

    public static let off = CRTScreenEffect(enabled: false)

    /// True when the rim effects need a running clock (`clockDriven` and not Reduce Motion).
    package var hasLivingRim: Bool {
        clockDriven && !reduceMotion && (furyVignette > 0 || blackwall > 0)
    }

    public static func cyberpunkCRT(glitch: Float = 0, time: Float = 0, reduceMotion: Bool = false,
                                    highContrast: Bool = false) -> Self {
        let intensity = reduceMotion ? 0 : min(1, max(0, glitch))
        var effect = Self(chromaticAberration: 0.0022 + 0.012 * intensity,
                          glitchIntensity: intensity, time: reduceMotion ? 0 : time,
                          reduceMotion: reduceMotion)
        if highContrast {
            effect.scanlineIntensity *= 0.5
            effect.grilleIntensity = 0
            effect.vignette = 0
            effect.bloom = 0
            effect.chromaticAberration *= 0.5
        }
        return effect
    }
}

extension SwiftalSceneConsumer {
    public func beginUpdate() {}
    public func endUpdate() {}
    public func registerNumericStream(_ stream: GPUNumericStream) {}
    public func playScrollTransition(_ transition: ScrollTransition) { setScrollOffsetY(transition.to) }
    public func setScrollOffsetY(_ offset: Float) {}
    public func setFocus(id: String?) {}
    public func setScrollOffset(_ offset: Point2D, forRegion id: String) {}
    public func setTransform(_ transform: GroupTransform, forGroup id: String) {}
    public func setCamera3D(_ camera: Camera3D, forViewport id: String) {}
    public func setSpatialTransform(_ transform: Transform3D, forLayer id: String) {}
    public func setDebugDepthBuffer(_ enabled: Bool, forViewport id: String) {}

    public func playCameraTransition(_ transition: CameraTransition,
                                     completion: (@MainActor @Sendable () -> Void)?) {
        setCamera3D(transition.to, forViewport: transition.viewportID)
        scheduleSpatialCompletion(completion, end: transition.timeline.end)
    }

    public func playSpatialTransition(_ transition: SpatialTransition,
                                      completion: (@MainActor @Sendable () -> Void)?) {
        setSpatialTransform(transition.to, forLayer: transition.id)
        scheduleSpatialCompletion(completion, end: transition.timeline.end)
    }

    public func playCameraTransition(_ transition: CameraTransition) {
        playCameraTransition(transition, completion: nil)
    }

    public func playSpatialTransition(_ transition: SpatialTransition) {
        playSpatialTransition(transition, completion: nil)
    }
}

/// Runs `completion` on the main actor once `end` (`GPUMotionClock` time) has passed.
/// Completions whose end has already passed run in call order.
package func scheduleSpatialCompletion(_ completion: (@MainActor @Sendable () -> Void)?, end: Double,
                                       isCurrent: (@MainActor @Sendable () -> Bool)? = nil) {
    guard let completion, end.isFinite else { return }
    // `Duration` traps on overflow, and a finite timeline can end 1e38 seconds away.
    let delay = min(max(0, end - GPUMotionClock.now()), 1e9)
    let deadline = SuspendingClock.now.advanced(by: .seconds(delay))
    Task { @MainActor in
        // Even an expired sleep returns through the shared pool, which loses the call order.
        if delay > 0 { try? await Task.sleep(until: deadline, clock: .suspending) }
        guard isCurrent?() ?? true else { return }
        completion()
    }
}
