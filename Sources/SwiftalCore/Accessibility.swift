public enum AccessibilityRole: Sendable, Hashable {
    case button, checkBox, radioButton, staticText, header, group, slider
    /// Native popup menu button (`PickerButton`).
    case popUpButton
    /// Editable text (`TextField` / `TextArea`).
    case textField
}

/// Pointer cursor shown while hovering (or dragging) a hit region. Mapped to `NSCursor` by `SwiftalMetalView`.
public enum PointerCursor: Sendable, Hashable {
    case arrow, pointingHand
    case crosshair, iBeam, openHand, closedHand, resizeLeftRight, resizeUpDown
}

public struct AccessibilityNode: Sendable, Equatable {
    public var id: UInt64
    public var frame: Rect2D
    public var scrollGroup: UInt32
    public var clipRect: Rect2D
    public var identifier, label, value, help: String?
    public var role: AccessibilityRole
    public var isSelected, isEnabled: Bool
    public var focusID: String?
    public var pressAction: (@MainActor @Sendable () -> Void)?
    public var adjustAction: (@MainActor @Sendable (Int) -> Void)?

    public init(id: UInt64, frame: Rect2D, scrollGroup: UInt32 = 0, clipRect: Rect2D = .infinite,
                identifier: String? = nil, label: String? = nil, value: String? = nil, help: String? = nil,
                role: AccessibilityRole = .button, isSelected: Bool = false, isEnabled: Bool = true,
                focusID: String? = nil, pressAction: (@MainActor @Sendable () -> Void)? = nil,
                adjustAction: (@MainActor @Sendable (Int) -> Void)? = nil) {
        self.id = id
        self.frame = frame
        self.scrollGroup = scrollGroup
        self.clipRect = clipRect
        self.identifier = identifier
        self.label = label
        self.value = value
        self.help = help
        self.role = role
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.focusID = focusID
        self.pressAction = pressAction
        self.adjustAction = adjustAction
    }

    // Scene equality describes visible semantics and supported actions, independent of closure identity.
    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.frame == b.frame && a.scrollGroup == b.scrollGroup && a.clipRect == b.clipRect
            && a.identifier == b.identifier && a.label == b.label && a.value == b.value && a.help == b.help
            && a.role == b.role && a.isSelected == b.isSelected && a.isEnabled == b.isEnabled
            && a.focusID == b.focusID && (a.pressAction == nil) == (b.pressAction == nil)
            && (a.adjustAction == nil) == (b.adjustAction == nil)
    }

    /// Legacy single-region visible frame (primary scroll region only). Prefer
    /// `RenderScene.visibleRect(_:clipRect:group:spaces:)`, which also applies the region viewport.
    public func visibleFrame(scrollOffsetY: Float) -> Rect2D {
        var rect = frame
        if scrollGroup > 0 { rect.y -= scrollOffsetY }
        return rect.intersected(with: clipRect)
    }
}
