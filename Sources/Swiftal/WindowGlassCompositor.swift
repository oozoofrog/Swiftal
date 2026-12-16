#if os(macOS)
import AppKit
import QuartzCore
import SwiftalCore

/// Optional WindowServer pass beneath Swiftal's Metal surface. No screen content
/// is returned to the process. The experimental backend is excluded from normal
/// release builds because it depends on undocumented QuartzCore types.
@MainActor
public final class WindowGlassCompositor {
    #if DEBUG || SWIFTAL_EXPERIMENTAL_COMPOSITOR
    private let clip = CALayer()
    private let backdrop: CALayer
    private let distance: CALayer
    private let shape: CALayer
    private let makeFilter: () -> NSObject?
    private var last: RenderPrimitive?
    #endif

    public init?() {
        #if DEBUG || SWIFTAL_EXPERIMENTAL_COMPOSITOR
        guard #available(macOS 26, *),
              let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let distanceClass = NSClassFromString("CASDFLayer") as? CALayer.Type,
              let elementClass = NSClassFromString("CASDFElementLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let factory = NSSelectorFromString("filterWithType:")
        guard filterClass.responds(to: factory) else { return nil }
        makeFilter = { filterClass.perform(factory, with: "glassBackground")?.takeUnretainedValue() as? NSObject }
        guard let filter = makeFilter(), filter.responds(to: NSSelectorFromString("inputKeys")),
              let keys = filter.value(forKey: "inputKeys") as? [String],
              Set(Self.parameters(amount: 0, height: 0, blur: 0).keys).isSubset(of: keys) else { return nil }
        backdrop = backdropClass.init()
        distance = distanceClass.init()
        shape = elementClass.init()
        guard ["setWindowServerAware:", "setAllowsSubstituteColor:", "setScale:"].allSatisfy({
            backdrop.responds(to: NSSelectorFromString($0))
        }) else { return nil }
        backdrop.setValue(true, forKey: "windowServerAware")
        backdrop.setValue(true, forKey: "allowsSubstituteColor")
        backdrop.setValue(1, forKey: "scale")
        distance.name = "shape"
        distance.addSublayer(shape)
        backdrop.addSublayer(distance)
        clip.name = "Swiftal.WindowGlass"
        clip.masksToBounds = true
        clip.addSublayer(backdrop)
        #else
        return nil
        #endif
    }

    /// Synchronize a single root-space window lens. The supplied parent must
    /// be layer-backed and host the Metal surface above the inserted layer.
    public func update(in parent: NSView, face: RenderPrimitive?) {
        #if DEBUG || SWIFTAL_EXPERIMENTAL_COMPOSITOR
        guard let face, face.isWindowGlass, face.scrollGroup == 0, face.opacity > 0,
              face.frame.width > 0, face.frame.height > 0, let root = parent.layer,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
              !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else { remove(); return }
        let r = face.frame
        let frame = CGRect(x: CGFloat(r.x), y: parent.isFlipped ? CGFloat(r.y) : parent.bounds.height - CGFloat(r.maxY),
                           width: CGFloat(r.width), height: CGFloat(r.height))
        guard last != face || clip.frame != frame || clip.superlayer !== root else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if clip.superlayer !== root { root.insertSublayer(clip, at: 0) }
        clip.frame = frame
        clip.opacity = min(1, face.opacity)
        backdrop.frame = clip.bounds
        distance.frame = backdrop.bounds
        shape.frame = distance.bounds
        let side = min(r.width, r.height)
        let radius = CGFloat(max(0, min(face.cornerRadius, side / 2)))
        clip.cornerRadius = radius
        shape.cornerRadius = radius
        if last?.frame.size != face.frame.size || last?.param2 != face.param2 ||
            last?.param3 != face.param3 || last?.glassProfile != face.glassProfile {
            guard let filter = makeFilter() else { remove(); return }
            let clear = face.glassProfile == .macOSClear
            let amount = min(clear ? 56.71 : 48.83, side * (clear ? 0.635 : 0.412)) * face.param3
            let height = min(clear ? 23.7 : 20.6, side * 0.5)
            // A zero kernel causes black fringes on the macOS 27 compositor.
            let values = Self.parameters(amount: amount, height: height, blur: max(0.1, face.param2 * 0.5))
            filter.setValuesForKeys(values)
            backdrop.filters = [filter]
        }
        last = face
        #endif
    }

    public func remove() {
        #if DEBUG || SWIFTAL_EXPERIMENTAL_COMPOSITOR
        clip.removeFromSuperlayer()
        last = nil
        #endif
    }

    #if DEBUG || SWIFTAL_EXPERIMENTAL_COMPOSITOR
    // Keep the color transform neutral. Swiftal draws the tint, rim, glint and controls.
    private static func parameters(amount: Float, height: Float, blur: Float) -> [String: Any] {
        ["inputSourceSublayerName": "shape", "inputInnerRefractionAmount": amount,
         "inputInnerRefractionHeight": height, "inputBlurRadius": blur, "inputFaceOpacity": 1,
         "inputFaceColorMatrixWhite": 1, "inputFaceColorMatrixBlack": 0, "inputFaceColorMatrixSaturation": 1,
         "inputBlurOpacity0": 1, "inputBlurOpacity1": 1, "inputBlurOpacity2": 1,
         "inputBlurOpacity3": 1, "inputBlurOpacity4": 1, "inputRefractionOpacity": 0,
         "inputShadowOpacity": 0, "inputBleedOpacity": 0, "inputRingShadowOpacity": 0,
         "inputKeyFillHighlightAmount": 0, "inputOuterRefractionAmount": 0,
         "inputOuterRefractionHeight": 0, "inputAberrationAmount": 0, "inputShadowAmount": 0]
    }
    #endif
}
#endif
