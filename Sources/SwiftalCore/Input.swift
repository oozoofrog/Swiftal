import Foundation

/// Lifecycle phase of a pointer, drag, or magnify interaction.
public enum PointerPhase: Sendable, Hashable {
    case began, changed, ended, cancelled
}

/// Mouse button that produced a pointer event.
public enum PointerButton: Sendable, Hashable {
    case left, right, other
}

/// Keyboard modifier state captured with an input event.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let command = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let control = KeyModifiers(rawValue: 1 << 3)
}

/// Pointer (mouse / trackpad click-and-drag) event delivered to `.onPointer` / `.onDrag` handlers.
///
/// `location` is in view coordinates (top-leading origin, points). `localLocation` is relative to the
/// receiving node's frame origin in that node's own content space (scroll and transform groups applied),
/// so it stays meaningful while the pointer is captured outside the node's bounds.
public struct PointerEvent: Sendable, Hashable {
    public var phase: PointerPhase
    public var location: Point2D
    public var localLocation: Point2D
    /// Movement since the previous event of the same interaction, in view points.
    public var delta: Point2D
    public var button: PointerButton
    public var modifiers: KeyModifiers
    public var clickCount: Int
    /// Size of the receiving node's frame (content points). Zero for raw events not yet routed.
    public var nodeSize: Size2D

    public init(phase: PointerPhase, location: Point2D, localLocation: Point2D = .zero, delta: Point2D = .zero,
                button: PointerButton = .left, modifiers: KeyModifiers = [], clickCount: Int = 1,
                nodeSize: Size2D = .zero) {
        self.phase = phase
        self.location = location
        self.localLocation = localLocation
        self.delta = delta
        self.button = button
        self.modifiers = modifiers
        self.clickCount = clickCount
        self.nodeSize = nodeSize
    }
}

/// Two-axis scroll-wheel / trackpad scroll event.
///
/// `deltaX` / `deltaY` follow AppKit's `scrollingDelta` sign convention (positive = the content should move
/// right / down) and are already expressed in points (line-based wheels are multiplied by 16).
public struct ScrollEvent: Sendable, Hashable {
    public var location: Point2D
    public var deltaX: Float
    public var deltaY: Float
    public var isPrecise: Bool
    public var modifiers: KeyModifiers

    public init(location: Point2D, deltaX: Float = 0, deltaY: Float = 0, isPrecise: Bool = true,
                modifiers: KeyModifiers = []) {
        self.location = location
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.isPrecise = isPrecise
        self.modifiers = modifiers
    }
}

/// Trackpad pinch event. `magnification` is the incremental scale delta (AppKit `NSEvent.magnification`).
public struct MagnifyEvent: Sendable, Hashable {
    public var location: Point2D
    public var magnification: Float
    public var phase: PointerPhase
    public var modifiers: KeyModifiers

    public init(location: Point2D, magnification: Float, phase: PointerPhase = .changed, modifiers: KeyModifiers = []) {
        self.location = location
        self.magnification = magnification
        self.phase = phase
        self.modifiers = modifiers
    }
}

/// Native popup-menu request produced by `PickerButton` and presented by the host (`NSMenu`).
public struct MenuRequest: Sendable {
    public var nodeID: UInt64
    /// Node frame in view coordinates (top-leading origin), scroll / transform groups applied.
    public var frame: Rect2D
    public var options: [String]
    public var selectedIndex: Int
    public var onSelect: @MainActor @Sendable (Int) -> Void

    public init(nodeID: UInt64, frame: Rect2D, options: [String], selectedIndex: Int,
                onSelect: @escaping @MainActor @Sendable (Int) -> Void) {
        self.nodeID = nodeID
        self.frame = frame
        self.options = options
        self.selectedIndex = selectedIndex
        self.onSelect = onSelect
    }
}
