import Foundation
import SwiftalCore

/// Position of an app-owned texture in the receiving scene's top-left point coordinates.
/// A shared SwiftalMetalContext lets two windows use the same texture without readback.
public struct WindowBackdrop: Sendable, Equatable {
    public let key: TextureKey
    public let frame: Rect2D

    public init(key: TextureKey, frame: Rect2D) {
        self.key = key
        self.frame = frame
    }
}

/// Glass over an alpha-clear Metal surface. Without an app-owned backdrop, the
/// window compositor supplies the view through the lens, never its sampled pixels.
public struct WindowGlass: Sendable, Equatable {
    public enum Style: Sendable { case regular, clear }
    public var style: Style
    public var strength: Float
    public var refractiveIndex: Float
    public var blurRadius: Float
    public var tint: ColorRGBA
    public var specular: Float

    public init(_ style: Style = .regular, strength: Float = 1, refractiveIndex: Float = 1.5,
                blurRadius: Float? = nil, tint: ColorRGBA? = nil, specular: Float = 1) {
        self.style = style
        self.strength = strength
        self.refractiveIndex = refractiveIndex
        self.blurRadius = blurRadius ?? (style == .regular ? 10 : 0.5)
        self.tint = tint ?? ColorRGBA(hex: 0x12203e).opacity(style == .regular ? 0.36 : 0.12)
        self.specular = specular
    }

    /// Relative to the profile's measured displacement at n=1.5. Approximate
    /// Snell's law at a representative 60° rim, not a physical thickness model.
    public var displacementScale: Float {
        let n = refractiveIndex.isFinite ? min(2.5, max(1, refractiveIndex)) : 1.5
        guard n > 1 else { return 0 }
        let angle = Float.pi / 3
        func slope(_ index: Float) -> Float { tan(angle - asin(sin(angle) / index)) }
        return slope(n) / slope(1.5)
    }
}

extension PrimitiveEmitter {
    /// Emit before foreground content. The image is clipped to the source bounds
    /// so moving partially off the source never stretches its edge pixels.
    public mutating func windowGlass(_ glass: WindowGlass, in rect: Rect2D, cornerRadius: Float,
                                     backdrop: WindowBackdrop? = nil) {
        guard rect.width > 0, rect.height > 0 else { return }
        if let backdrop {
            let source = backdrop.frame
            let clip = rect.intersected(with: source)
            if source.width > 0, source.height > 0, clip.width > 0, clip.height > 0 {
                emit(RenderPrimitive(frame: rect, kind: .image, fill: .white, cornerRadius: cornerRadius,
                                     param0: (rect.x - source.x) / source.width,
                                     param1: (rect.y - source.y) / source.height,
                                     param2: rect.width / source.width, param3: rect.height / source.height,
                                     clipRect: clip).with(texture: backdrop.key))
            }
        }
        guard glass.strength > 0 else { return }
        var color = glass.tint
        color.a = 1
        var face = RenderPrimitive(frame: rect, kind: .glassPanel, fill: color,
                                   cornerRadius: cornerRadius, opacity: min(1, glass.strength),
                                   param0: min(1, max(0, glass.specular)), param1: glass.tint.a,
                                   param2: min(64, max(0, glass.blurRadius)), param3: glass.displacementScale)
        face.glassProfile = glass.style == .regular ? .macOSRegular : .macOSClear
        face.glassAppearance = .dark
        face.styleFlags |= RenderPrimitive.windowGlassBit
        emit(face)
    }
}
