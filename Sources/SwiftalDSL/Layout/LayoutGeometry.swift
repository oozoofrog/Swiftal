import SwiftalCore

enum Axis {
    case horizontal, vertical

    var other: Axis { self == .horizontal ? .vertical : .horizontal }
}

struct FlexibleAxes: OptionSet {
    let rawValue: UInt8
    static let horizontal = FlexibleAxes(rawValue: 1)
    static let vertical = FlexibleAxes(rawValue: 2)
    static let both: FlexibleAxes = [.horizontal, .vertical]

    init(rawValue: UInt8) { self.rawValue = rawValue }
    init(_ axis: Axis) { self = axis == .horizontal ? .horizontal : .vertical }

    func contains(_ axis: Axis) -> Bool { contains(FlexibleAxes(axis)) }
}

/// SwiftUI-style size proposal: `nil` = "ideal size", `.infinity` = "as large as you like".
struct ProposedSize: Equatable {
    var width: Float?
    var height: Float?

    init(width: Float?, height: Float?) {
        self.width = width
        self.height = height
    }

    init(_ size: Size2D) {
        self.init(width: size.width, height: size.height)
    }

    init(axis: Axis, main: Float?, cross: Float?) {
        switch axis {
        case .horizontal: self.init(width: main, height: cross)
        case .vertical: self.init(width: cross, height: main)
        }
    }

    func value(_ axis: Axis) -> Float? {
        axis == .horizontal ? width : height
    }

    func inset(by insets: EdgeInsets) -> ProposedSize {
        ProposedSize(
            width: width.map { max(0, $0 - insets.horizontalTotal) },
            height: height.map { max(0, $0 - insets.verticalTotal) }
        )
    }
}

extension Size2D {
    init(axis: Axis, main: Float, cross: Float) {
        switch axis {
        case .horizontal: self.init(width: main, height: cross)
        case .vertical: self.init(width: cross, height: main)
        }
    }

    func value(_ axis: Axis) -> Float {
        axis == .horizontal ? width : height
    }
}

extension Rect2D {
    func origin(_ axis: Axis) -> Float {
        axis == .horizontal ? x : y
    }

    func inset(by insets: EdgeInsets) -> Rect2D {
        Rect2D(
            x: x + insets.leading,
            y: y + insets.top,
            width: max(0, width - insets.horizontalTotal),
            height: max(0, height - insets.verticalTotal)
        )
    }
}

/// Alignment along one axis.
enum AxisAlignment {
    case start, center, end

    init(_ alignment: HorizontalAlignment) {
        switch alignment {
        case .leading: self = .start
        case .center: self = .center
        case .trailing: self = .end
        }
    }

    init(_ alignment: VerticalAlignment) {
        switch alignment {
        case .top: self = .start
        case .center: self = .center
        case .bottom: self = .end
        }
    }

    func offset(container: Float, child: Float) -> Float {
        switch self {
        case .start: 0
        case .center: (container - child) * 0.5
        case .end: container - child
        }
    }
}

extension Alignment {
    var horizontal: AxisAlignment {
        switch self {
        case .topLeading, .leading, .bottomLeading: .start
        case .top, .center, .bottom: .center
        case .topTrailing, .trailing, .bottomTrailing: .end
        }
    }

    var vertical: AxisAlignment {
        switch self {
        case .topLeading, .top, .topTrailing: .start
        case .leading, .center, .trailing: .center
        case .bottomLeading, .bottom, .bottomTrailing: .end
        }
    }

    /// Origin of a `size` child aligned inside `rect`.
    func place(_ size: Size2D, in rect: Rect2D) -> Rect2D {
        Rect2D(
            x: rect.x + horizontal.offset(container: rect.width, child: size.width),
            y: rect.y + vertical.offset(container: rect.height, child: size.height),
            width: size.width,
            height: size.height
        )
    }
}
