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
    /// Liquid-glass translucent card (`param0`: specular strength 0...1, `param1`: tint opacity 0...1, `cornerRadius`: radius).
    case glassPanel = 5
    /// Zero-copy GPU ring-buffer sparkline slot (`streamID` selects a registered `GPURingStream`, `param0`: stroke width, `param1`: fill alpha, `param2`: reserved slots or zero to stretch).
    case sparklineSlot = 6
}

/// Flat POD-friendly render primitive emitted by SwiftalDSL's background layout pass
/// and uploaded directly to a triple-buffered Metal instance buffer.
public struct RenderPrimitive: Equatable, Sendable {
    public var frame: Rect2D
    public var kind: PrimitiveKind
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
    public var streamID: UInt32
    public var nodeID: UInt64
    public var scrollGroup: UInt32
    public var effect: GPUEffectDescriptor?
    public var motion: PrimitiveMotion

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
        self.scrollGroup = scrollGroup
        self.effect = effect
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
    public var scrollGroup: UInt32
    public var lineLimit: Int?
    public var truncationMode: TextTruncationMode
    public var text: String
    public var frame: Rect2D
    public var font: FontSpec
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

/// Complete immutable snapshot produced off the main thread by SwiftalDSL and consumed by SwiftalMetal.
public struct RenderScene: Equatable, Sendable {
    public var accessibilityNodes: [AccessibilityNode]
    public var scrollViewport: Rect2D
    public var scrollContentHeight: Float
    public var viewport: Size2D
    public var scale: Float
    public var clearColor: ColorRGBA
    public var primitives: [RenderPrimitive]
    public var textRuns: [TextRun]
    public var hitRegions: [HitRegion]
    public var revision: UInt64
    public var layoutDurationUs: Double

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
        scrollContentHeight: Float = 0
    ) {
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

    public var scrollOverflow: Float { max(0, scrollContentHeight - scrollViewport.height) }

    /// Topmost hit region containing `point` (respecting clipRect, zIndex, and paint order).
    public func hitTest(_ point: Point2D, scrollOffsetY: Float = 0) -> UInt64? {
        hitRegion(at: point, scrollOffsetY: scrollOffsetY)?.nodeID
    }

    public func hitRegion(at point: Point2D, scrollOffsetY: Float = 0) -> HitRegion? {
        var best: HitRegion?
        for region in hitRegions {
            var local = point
            if region.scrollGroup > 0 { local.y += scrollOffsetY }
            guard region.frame.contains(local), region.clipRect.contains(point) else { continue }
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
}

/// Seam implemented by SwiftalMetal (and mock backends in tests) to receive background-built scenes & streams.
public protocol SwiftalSceneConsumer: AnyObject, Sendable {
    func playScrollTransition(_ transition: ScrollTransition)
    func setScrollOffsetY(_ offset: Float)
    func setFocus(id: String?)
    func submit(scene: RenderScene)
    func registerStream(_ stream: GPURingStream)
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
    public func playScrollTransition(_ transition: ScrollTransition) { setScrollOffsetY(transition.to) }
    public func setScrollOffsetY(_ offset: Float) {}
    public func setFocus(id: String?) {}
}
