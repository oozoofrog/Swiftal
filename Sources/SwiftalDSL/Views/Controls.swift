import Foundation
import SwiftalCore

// All control callbacks are invoked on the main thread when driven by `SwiftalHostView`
// (mouse, keyboard, accessibility and native menu events are all delivered there).

private func formatted(_ value: Double) -> String {
    value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(format: "%.3g", value)
}

private func interaction(_ configure: (inout InteractionHandlers) -> Void) -> ViewModifierKind {
    var handlers = InteractionHandlers()
    configure(&handlers)
    return .interaction(handlers)
}

/// Horizontal value slider: click-to-jump, pointer-captured drag (keeps tracking outside the track),
/// AX `.slider` with increment / decrement. Stateless: feed `value` back from your model in `onChange`.
public struct Slider: SwiftalView {
    public let value: Double
    public let range: ClosedRange<Double>
    public let step: Double
    public let trackColor: ColorRGBA
    public let fillColor: ColorRGBA
    public let thumbColor: ColorRGBA
    public let label: String
    public let onChange: @MainActor @Sendable (Double) -> Void

    public init(value: Double, in range: ClosedRange<Double> = 0...1, step: Double = 0,
                trackColor: ColorRGBA = .track, fillColor: ColorRGBA = .cyan, thumbColor: ColorRGBA = .white,
                label: String = "", onChange: @escaping @MainActor @Sendable (Double) -> Void) {
        self.value = value
        self.range = range
        self.step = step
        self.trackColor = trackColor
        self.fillColor = fillColor
        self.thumbColor = thumbColor
        self.label = label
        self.onChange = onChange
    }

    /// Clamps and snaps `raw` to the slider's range and step.
    static func resolve(_ raw: Double, range: ClosedRange<Double>, step: Double) -> Double {
        var v = min(range.upperBound, max(range.lowerBound, raw.isFinite ? raw : range.lowerBound))
        if step > 0 {
            v = range.lowerBound + ((v - range.lowerBound) / step).rounded() * step
            v = min(range.upperBound, max(range.lowerBound, v))
        }
        return v
    }

    static func thumbRadius(height: Float) -> Float { max(2, min(8, height / 2)) }

    public var body: some SwiftalView {
        let span = range.upperBound - range.lowerBound
        let fraction = Float(span > 0 ? (min(range.upperBound, max(range.lowerBound, value)) - range.lowerBound) / span : 0)
        let (range, step, onChange, value) = (self.range, self.step, self.onChange, self.value)
        let (track, fill, thumb) = (trackColor, fillColor, thumbColor)
        let increment = step > 0 ? step : span / 20
        return Canvas { frame, out in
            let r = Slider.thumbRadius(height: frame.height)
            let x0 = frame.x + r, width = max(0, frame.width - 2 * r), cy = frame.midY
            out.roundedRect(Rect2D(x: x0, y: cy - 2, width: width, height: 4), fill: track, cornerRadius: 2)
            out.roundedRect(Rect2D(x: x0, y: cy - 2, width: width * fraction, height: 4), fill: fill, cornerRadius: 2)
            let knob = Rect2D(x: x0 + width * fraction - r, y: cy - r, width: 2 * r, height: 2 * r)
            out.shadow(knob, shape: .circle, radius: 3, offsetY: 1)
            out.circle(knob, fill: thumb)
        }
        .frame(height: 20)
        .modifier(interaction { handlers in
            handlers.cursor = .pointingHand
            handlers.pointer = { event in
                guard event.button == .left, event.phase == .began || event.phase == .changed,
                      event.nodeSize.width > 0 else { return }
                let r = Slider.thumbRadius(height: event.nodeSize.height)
                let usable = max(1, event.nodeSize.width - 2 * r)
                let f = Double(min(1, max(0, (event.localLocation.x - r) / usable)))
                let next = Slider.resolve(range.lowerBound + f * span, range: range, step: step)
                onChange(next)
            }
            let adjust: @MainActor @Sendable (Int) -> Void = { delta in
                onChange(Slider.resolve(value + Double(delta) * increment, range: range, step: step))
            }
            handlers.adjust = adjust
            handlers.accessibility = AccessibilityNode(id: 0, frame: .zero, label: label, value: formatted(value),
                                                       role: .slider, adjustAction: adjust)
        })
    }
}

public enum ToggleStyle: Sendable, Hashable {
    case `switch`, checkbox
}

/// Switch or checkbox with an optional trailing label. AX `.checkBox`.
public struct Toggle: SwiftalView {
    public let isOn: Bool
    public let label: String
    public let style: ToggleStyle
    public let accentColor: ColorRGBA
    public let onChange: @MainActor @Sendable (Bool) -> Void

    public init(isOn: Bool, label: String = "", style: ToggleStyle = .switch, accentColor: ColorRGBA = .cyan,
                onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.isOn = isOn
        self.label = label
        self.style = style
        self.accentColor = accentColor
        self.onChange = onChange
    }

    public var body: some SwiftalView {
        let (isOn, accent, style, onChange) = (self.isOn, accentColor, self.style, self.onChange)
        let size = style == .switch ? Size2D(width: 34, height: 20) : Size2D(width: 16, height: 16)
        let indicator = Canvas(size: size) { frame, out in
            switch style {
            case .switch:
                out.roundedRect(frame, fill: isOn ? accent : .track, cornerRadius: frame.height / 2)
                let knob = Rect2D(x: isOn ? frame.maxX - frame.height + 2 : frame.x + 2, y: frame.y + 2,
                                  width: frame.height - 4, height: frame.height - 4)
                out.shadow(knob, shape: .circle, radius: 2, offsetY: 1)
                out.circle(knob, fill: .white)
            case .checkbox:
                out.roundedRect(frame, fill: isOn ? accent : .clear, cornerRadius: 4,
                                border: isOn ? accent : .muted, borderWidth: 1.5)
                if isOn {
                    let a = Point2D(x: frame.x + 4, y: frame.midY)
                    let b = Point2D(x: frame.x + 7, y: frame.maxY - 4.5)
                    let c = Point2D(x: frame.maxX - 3.5, y: frame.y + 4)
                    out.line(from: a, to: b, color: .ground, width: 2, glow: 0)
                    out.line(from: b, to: c, color: .ground, width: 2, glow: 0)
                }
            }
        }
        return HStack(spacing: 8) {
            indicator
            if !label.isEmpty { Text(label) }
        }
        .modifier(interaction { handlers in
            handlers.tap = { onChange(!isOn) }
            handlers.accessibility = AccessibilityNode(id: 0, frame: .zero, label: label, role: .checkBox,
                                                       isSelected: isOn, pressAction: { onChange(!isOn) })
        })
    }
}

/// Horizontal segmented picker. Each segment is an AX `.radioButton`.
public struct SegmentedControl: SwiftalView {
    public let options: [String]
    public let selectedIndex: Int
    public let accentColor: ColorRGBA
    public let surfaceColor: ColorRGBA
    public let textColor: ColorRGBA
    public let onSelect: @MainActor @Sendable (Int) -> Void

    public init(options: [String], selectedIndex: Int, accentColor: ColorRGBA = .cyan, surfaceColor: ColorRGBA = .surface,
                textColor: ColorRGBA = .text, onSelect: @escaping @MainActor @Sendable (Int) -> Void) {
        self.options = options
        self.selectedIndex = selectedIndex
        self.accentColor = accentColor
        self.surfaceColor = surfaceColor
        self.textColor = textColor
        self.onSelect = onSelect
    }

    public var body: some SwiftalView {
        let (options, selected, accent, text, onSelect) = (self.options, selectedIndex, accentColor, textColor, self.onSelect)
        return HStack(spacing: 2) {
            ForEach(0..<options.count) { index in
                Text(options[index])
                    .foregroundColor(index == selected ? .ground : text)
                    .padding(horizontal: 10, vertical: 4)
                    .background(index == selected ? accent : .clear, cornerRadius: 5)
                    .modifier(interaction { handlers in
                        handlers.tap = { onSelect(index) }
                        handlers.accessibility = AccessibilityNode(id: 0, frame: .zero, label: options[index],
                                                                   role: .radioButton, isSelected: index == selected,
                                                                   pressAction: { onSelect(index) })
                    })
            }
        }
        .padding(2)
        .background(surfaceColor, cornerRadius: 7)
    }
}

/// Button that opens a native `NSMenu` (presented by `SwiftalHostView` at the node's screen rect, with
/// full macOS keyboard navigation). AX `.popUpButton`; press / Return also open the menu.
public struct PickerButton: SwiftalView {
    public let title: String
    public let options: [String]
    public let selectedIndex: Int
    public let textColor: ColorRGBA
    public let surfaceColor: ColorRGBA
    public let borderColor: ColorRGBA
    public let onSelect: @MainActor @Sendable (Int) -> Void

    public init(title: String, options: [String], selectedIndex: Int, textColor: ColorRGBA = .text,
                surfaceColor: ColorRGBA = .surface, borderColor: ColorRGBA = .track,
                onSelect: @escaping @MainActor @Sendable (Int) -> Void) {
        self.title = title
        self.options = options
        self.selectedIndex = selectedIndex
        self.textColor = textColor
        self.surfaceColor = surfaceColor
        self.borderColor = borderColor
        self.onSelect = onSelect
    }

    public var body: some SwiftalView {
        let current = options.indices.contains(selectedIndex) ? options[selectedIndex] : title
        let spec = MenuSpec(options: options, selectedIndex: selectedIndex, onSelect: onSelect)
        let (title, color) = (self.title, textColor)
        return HStack(spacing: 6) {
            Text(current).foregroundColor(color)
            Canvas(size: Size2D(width: 8, height: 5)) { frame, out in
                let mid = Point2D(x: frame.midX, y: frame.maxY)
                out.line(from: Point2D(x: frame.x, y: frame.y), to: mid, color: color, width: 1.5, glow: 0)
                out.line(from: mid, to: Point2D(x: frame.maxX, y: frame.y), color: color, width: 1.5, glow: 0)
            }
        }
        .padding(horizontal: 10, vertical: 5)
        .background(surfaceColor, cornerRadius: 6)
        .border(borderColor, width: 1, cornerRadius: 6)
        .modifier(interaction { handlers in
            handlers.menu = spec
            handlers.accessibility = AccessibilityNode(id: 0, frame: .zero, label: title, value: current,
                                                       role: .popUpButton)
        })
    }
}
