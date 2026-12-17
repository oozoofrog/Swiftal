#if canImport(UIKit) && !os(macOS)
import UIKit
import SwiftalCore
import SwiftalDSL
import SwiftalMetal

/// Hosts a Swiftal scene in a UIKit window. Layout and rendering run off the main thread.
@MainActor
public final class SwiftalHostView: UIView {
    private lazy var editor = UIKitTextEditor(engine: engine)
    public var activeTextEditor: UIView? { editor.view }
    public var editingTextInputID: String? { engine.editingTextInputID }
    public func beginTextEditing(id: String) { engine.beginTextEditing(id: id) }
    public func endTextEditing() { engine.endTextEditing() }

    public let engine: SwiftalEngine
    public let metalView: SwiftalMetalView

    public convenience init<Root: SwiftalView>(
        root: Root, clearColor: ColorRGBA = .ground, context: SwiftalMetalContext? = nil
    ) throws {
        try self.init(clearColor: clearColor, context: context) { root }
    }

    public init<Root: SwiftalView>(
        clearColor: ColorRGBA = .ground, context: SwiftalMetalContext? = nil,
        @ViewBuilder content: @escaping @Sendable () -> Root
    ) throws {
        let renderer = try MetalBackgroundRenderer(context: context ?? SwiftalMetalContext.shared())
        metalView = SwiftalMetalView(renderer: renderer)
        engine = SwiftalEngine(consumer: renderer, viewport: .init(width: 0, height: 0),
                               clearColor: clearColor, content: content)
        super.init(frame: .zero)
        isOpaque = false
        metalView.isUserInteractionEnabled = false
        addSubview(metalView)
        metalView.onViewportChange = { [weak engine] size, scale in
            engine?.setViewport(size, scale: scale)
        }
        engine.onBeginTextEditing = { [weak self] region in
            Task { @MainActor in
                guard let self else { return }
                self.editor.begin(region, in: self)
                self.updateElements()
            }
        }
        engine.onEndTextEditing = { [weak self] id in
            Task { @MainActor in
                guard let self, self.editor.id == id, self.engine.editingTextInputID != id else { return }
                self.editor.remove()
                self.updateElements()
            }
        }
        engine.onGeometryChange = { [weak self] in
            Task { @MainActor in self?.updateElements() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func layoutSubviews() {
        super.layoutSubviews()
        metalView.frame = bounds
    }

    public override var isHidden: Bool { didSet { metalView.isHidden = isHidden } }
    public var animationSuspended: Bool {
        get { metalView.animationSuspended }
        set { metalView.animationSuspended = newValue }
    }
    public var frameRatePolicy: FrameRatePolicy {
        get { metalView.frameRatePolicy }
        set { metalView.frameRatePolicy = newValue }
    }
    public func setScreenEffect(_ effect: CRTScreenEffect) { metalView.renderer.setScreenEffect(effect) }
    public func playCRTTransition(_ transition: CRTTransition,
                                  completion: (@MainActor @Sendable () -> Void)? = nil) {
        metalView.renderer.playCRTTransition(transition, completion: completion)
    }
    public func releaseResources(_ policy: ResourceReleasePolicy = .transient) async {
        await metalView.renderer.releaseResources(policy)
    }

    #if !os(tvOS)
    private var origin: Point2D?
    private var dragged = false
    private var captured = false

    private func route(_ touches: Set<UITouch>, _ phase: PointerPhase) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: self)
        let previous = touch.previousLocation(in: self)
        let location = Point2D(x: Float(point.x), y: Float(point.y))
        let delta = Point2D(x: Float(point.x - previous.x), y: Float(point.y - previous.y))
        let event = PointerEvent(phase: phase, location: location, delta: phase == .began ? .zero : delta)
        switch phase {
        case .began:
            if editor.view != nil { engine.endTextEditing() }
            origin = location
            dragged = false
            captured = engine.handlePointer(event)
            metalView.renderer.setGlassPointer(location, pressed: true)
        case .changed:
            if let origin, hypot(location.x - origin.x, location.y - origin.y) > 8 { dragged = true }
            if captured { _ = engine.handlePointer(event) }
            else if dragged { engine.scrollBy(deltaY: -delta.y) }
            metalView.renderer.setGlassPointer(location, pressed: true)
        case .ended, .cancelled:
            if captured { _ = engine.handlePointer(event) }
            else if phase == .ended, !dragged, let origin,
                    engine.hitRegion(at: origin)?.nodeID == engine.hitRegion(at: location)?.nodeID {
                engine.handleTap(at: location)
            }
            origin = nil
            captured = false
            metalView.renderer.setGlassPointer(nil)
        }
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { route(touches, .began) }
    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { route(touches, .changed) }
    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { route(touches, .ended) }
    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { route(touches, .cancelled) }
    #endif

    // Keep the same native focus targets across scene rebuilds. Only Swiftal paints their contents.
    #if os(tvOS) || os(visionOS)
    private var targets: [UInt64: FocusTarget] = [:]
    #endif

    private func updateElements() {
        guard let scene = engine.latestScene else { return }
        let spaces = engine.currentSpaces()
        editor.reposition()
        var elements: [Any] = []
        #if os(tvOS) || os(visionOS)
        let needsInitialFocus = targets.isEmpty
        var old = targets
        targets.removeAll(keepingCapacity: true)
        #endif
        for node in scene.accessibilityNodes {
            let rect = scene.visibleRect(node.frame, clipRect: node.clipRect, group: node.scrollGroup, spaces: spaces)
            guard rect.width > 0, rect.height > 0 else { continue }
            let frame = CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y), width: CGFloat(rect.width), height: CGFloat(rect.height))
            if node.role == .textField, let active = editor.view, editor.id == node.identifier {
                elements.append(active)
                continue
            }
            let element: NSObject
            #if os(tvOS) || os(visionOS)
            if node.pressAction != nil {
                let target = old.removeValue(forKey: node.id) ?? FocusTarget(type: .custom)
                target.frame = frame
                target.accessibilityIdentifier = node.identifier
                target.isEnabled = node.isEnabled
                target.action = node.pressAction
                target.focus = { [weak engine] focused in engine?.setFocus(id: focused ? node.focusID : nil) }
                if target.superview == nil {
                    addSubview(target)
                    target.addTarget(target, action: #selector(FocusTarget.press), for: .primaryActionTriggered)
                }
                targets[node.id] = target
                element = target
            } else {
                element = SceneElement(container: self, node: node, frame: frame)
            }
            #else
            element = SceneElement(container: self, node: node, frame: frame)
            #endif
            element.accessibilityLabel = node.label
            element.accessibilityValue = node.value
            element.accessibilityHint = node.help
            var traits: UIAccessibilityTraits = node.role == .header ? .header : .staticText
            if node.pressAction != nil { traits = .button }
            if node.adjustAction != nil { traits.insert(.adjustable) }
            if node.isSelected { traits.insert(.selected) }
            if !node.isEnabled { traits.insert(.notEnabled) }
            element.accessibilityTraits = traits
            elements.append(element)
        }
        #if os(tvOS) || os(visionOS)
        for target in old.values { target.removeFromSuperview() }
        if needsInitialFocus && !targets.isEmpty { setNeedsFocusUpdate() }
        #endif
        accessibilityElements = elements
    }
}

@MainActor
private final class SceneElement: UIAccessibilityElement {
    let node: AccessibilityNode
    init(container: UIView, node: AccessibilityNode, frame: CGRect) {
        self.node = node
        super.init(accessibilityContainer: container)
        accessibilityIdentifier = node.identifier
        accessibilityFrameInContainerSpace = frame
    }

    override func accessibilityActivate() -> Bool {
        guard node.isEnabled, let action = node.pressAction else { return false }
        action()
        return true
    }

    override func accessibilityIncrement() { if node.isEnabled { node.adjustAction?(1) } }
    override func accessibilityDecrement() { if node.isEnabled { node.adjustAction?(-1) } }
}

#if os(tvOS) || os(visionOS)
@MainActor
private final class FocusTarget: UIButton {
    var action: (@Sendable () -> Void)?
    var focus: ((Bool) -> Void)?
    @objc func press() { action?() }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        focus?(isFocused)
    }
}
#endif
#endif
