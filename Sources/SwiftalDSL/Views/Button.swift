import SwiftalCore

/// Tappable label: registers a `HitRegion` over the label and routes `SwiftalEngine.handleTap(at:)` to `action`.
public struct Button<Label: SwiftalView>: SwiftalView {
    public let action: @MainActor @Sendable () -> Void
    public let label: Label

    public init(action: @escaping @MainActor @Sendable () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    public var body: some SwiftalView {
        label.onTap(action)
    }
}

extension Button where Label == ButtonTitleLabel {
    public init(_ title: String, action: @escaping @MainActor @Sendable () -> Void) {
        self.init(action: action) { ButtonTitleLabel(title: title) }
    }
}

/// Default cyberpunk label used by `Button(_ title:action:)`.
public struct ButtonTitleLabel: SwiftalView {
    public let title: String

    public init(title: String) {
        self.title = title
    }

    public var body: some SwiftalView {
        Text(title)
            .padding(horizontal: 14, vertical: 6)
            .background(.surface, cornerRadius: 6)
            .border(ColorRGBA.cyan.opacity(0.6), width: 1, cornerRadius: 6)
    }
}
