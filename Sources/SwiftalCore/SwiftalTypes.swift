import Foundation
import simd

public struct Point2D: Equatable, Hashable, Sendable, Codable {
    public var x: Float
    public var y: Float

    public init(x: Float = 0, y: Float = 0) {
        self.x = x
        self.y = y
    }

    public static let zero = Point2D()
}

public struct Size2D: Equatable, Hashable, Sendable {
    public var width: Float
    public var height: Float

    public init(width: Float = 0, height: Float = 0) {
        self.width = width
        self.height = height
    }

    public static let zero = Size2D()
}

public struct Rect2D: Equatable, Hashable, Sendable {
    public var x: Float
    public var y: Float
    public var width: Float
    public var height: Float

    public init(x: Float = 0, y: Float = 0, width: Float = 0, height: Float = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(origin: Point2D, size: Size2D) {
        self.x = origin.x
        self.y = origin.y
        self.width = size.width
        self.height = size.height
    }

    public static let zero = Rect2D()
    public static let infinite = Rect2D(x: -1_000_000, y: -1_000_000, width: 2_000_000, height: 2_000_000)

    public var minX: Float { x }
    public var minY: Float { y }
    public var maxX: Float { x + width }
    public var maxY: Float { y + height }
    public var midX: Float { x + width * 0.5 }
    public var midY: Float { y + height * 0.5 }
    public var origin: Point2D { Point2D(x: x, y: y) }
    public var size: Size2D { Size2D(width: width, height: height) }

    public func contains(_ p: Point2D) -> Bool {
        p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY
    }

    public func offset(by offset: Point2D) -> Rect2D {
        Rect2D(x: x + offset.x, y: y + offset.y, width: width, height: height)
    }

    public func intersected(with other: Rect2D) -> Rect2D {
        let nx = max(minX, other.minX)
        let ny = max(minY, other.minY)
        let rx = min(maxX, other.maxX)
        let ry = min(maxY, other.maxY)
        return Rect2D(x: nx, y: ny, width: max(0, rx - nx), height: max(0, ry - ny))
    }
}

public struct EdgeInsets: Equatable, Hashable, Sendable {
    public var top: Float
    public var leading: Float
    public var bottom: Float
    public var trailing: Float

    public init(top: Float = 0, leading: Float = 0, bottom: Float = 0, trailing: Float = 0) {
        self.top = top
        self.leading = leading
        self.bottom = bottom
        self.trailing = trailing
    }

    public init(_ all: Float) {
        self.init(top: all, leading: all, bottom: all, trailing: all)
    }

    public init(horizontal: Float = 0, vertical: Float = 0) {
        self.init(top: vertical, leading: horizontal, bottom: vertical, trailing: horizontal)
    }

    public static let zero = EdgeInsets()
    public var horizontalTotal: Float { leading + trailing }
    public var verticalTotal: Float { top + bottom }
}

public struct ColorRGBA: Equatable, Hashable, Sendable, Codable {
    public var r: Float
    public var g: Float
    public var b: Float
    public var a: Float

    public init(r: Float, g: Float, b: Float, a: Float = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init(hex: UInt32, alpha: Float = 1) {
        self.r = Float((hex >> 16) & 0xFF) / 255.0
        self.g = Float((hex >> 8) & 0xFF) / 255.0
        self.b = Float(hex & 0xFF) / 255.0
        self.a = alpha
    }

    public func opacity(_ value: Float) -> ColorRGBA {
        ColorRGBA(r: r, g: g, b: b, a: a * value)
    }

    public var simd: SIMD4<Float> { SIMD4<Float>(r, g, b, a) }

    public static let clear = ColorRGBA(r: 0, g: 0, b: 0, a: 0)
    public static let white = ColorRGBA(r: 1, g: 1, b: 1, a: 1)
    public static let black = ColorRGBA(r: 0, g: 0, b: 0, a: 1)
    public static let ground = ColorRGBA(hex: 0x090A15)
    public static let surface = ColorRGBA(hex: 0x111631)
    public static let cyan = ColorRGBA(hex: 0x35F6FF)
    public static let yellow = ColorRGBA(hex: 0xFCEE09)
    public static let magenta = ColorRGBA(hex: 0xFF63BF)
    public static let green = ColorRGBA(hex: 0x39FFAA)
    public static let amber = ColorRGBA(hex: 0xFFB000)
    public static let danger = ColorRGBA(hex: 0xFF5A6E)
    public static let text = ColorRGBA(hex: 0xE2E6FF)
    public static let muted = ColorRGBA(hex: 0x9AA8D2)
    public static let track = ColorRGBA(hex: 0x262B4E)
}

public enum FontWeight: Int, Equatable, Hashable, Sendable {
    case regular = 400
    case medium = 500
    case semibold = 600
    case bold = 700
    case heavy = 800
}

public enum TextAlignment: Int, Equatable, Hashable, Sendable {
    case leading = 0
    case center = 1
    case trailing = 2
}

/// System font design (SF Pro, SF Pro Rounded, New York, SF Mono). Ignored for explicit `family` faces.
public enum FontDesign: Int, Equatable, Hashable, Sendable {
    case `default` = 0
    case rounded = 1
    case serif = 2
    case monospaced = 3
}

public struct FontSpec: Equatable, Hashable, Sendable {
    // Stored order packs the struct into 32 bytes (as in v0.6): it is copied into every layout context.
    public var family: String?
    public var size: Float
    public var tracking: Float = 0
    /// Extra points between wrapped lines.
    public var lineSpacing: Float = 0
    public var weight: FontWeight
    public var monospaced: Bool
    public var monospacedDigits: Bool
    /// Bits 0-1: `design`; bit 2: `italic`.
    private var traits: UInt8 = 0

    /// System design variant for the system font.
    public var design: FontDesign {
        get { FontDesign(rawValue: Int(traits & 0x3)) ?? .default }
        set { traits = (traits & ~0x3) | UInt8(newValue.rawValue & 0x3) }
    }

    /// Italic trait (synthesized with an oblique matrix when the face has no italic).
    public var italic: Bool {
        get { traits & 0x4 != 0 }
        set { traits = newValue ? traits | 0x4 : traits & ~0x4 }
    }

    public init(family: String? = nil, size: Float = 13, weight: FontWeight = .regular,
                monospaced: Bool = false, monospacedDigits: Bool = false, tracking: Float = 0,
                design: FontDesign = .default, italic: Bool = false, lineSpacing: Float = 0) {
        self.family = family
        self.size = size
        self.weight = weight
        self.monospaced = monospaced
        self.monospacedDigits = monospacedDigits
        self.tracking = tracking
        self.design = design
        self.italic = italic
        self.lineSpacing = lineSpacing
    }

    public func design(_ design: FontDesign) -> FontSpec { var copy = self; copy.design = design; return copy }
    public func italic(_ value: Bool = true) -> FontSpec { var copy = self; copy.italic = value; return copy }
    public func lineSpacing(_ value: Float) -> FontSpec { var copy = self; copy.lineSpacing = value; return copy }

    public static let body = FontSpec(size: 13, weight: .regular)
    public static let headline = FontSpec(size: 15, weight: .bold)
    public static let caption = FontSpec(size: 10, weight: .semibold, monospaced: true)
    public static let readout = FontSpec(size: 18, weight: .bold, monospaced: true, monospacedDigits: true)
}

public enum Alignment: Equatable, Hashable, Sendable {
    case topLeading, top, topTrailing
    case leading, center, trailing
    case bottomLeading, bottom, bottomTrailing
}

public enum HorizontalAlignment: Equatable, Hashable, Sendable {
    case leading, center, trailing
}

public enum VerticalAlignment: Equatable, Hashable, Sendable {
    case top, center, bottom
}
