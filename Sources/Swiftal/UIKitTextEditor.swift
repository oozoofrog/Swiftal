#if canImport(UIKit) && !os(macOS)
import UIKit
import SwiftalCore
import SwiftalDSL

@MainActor
final class UIKitTextEditor: NSObject, UITextFieldDelegate, UITextViewDelegate {
    private let engine: SwiftalEngine
    private(set) var view: UIView?
    private(set) var id: String?
    private var appliedFont: FontSpec?

    init(engine: SwiftalEngine) {
        self.engine = engine
    }

    func begin(_ region: TextInputRegion, in host: UIView) {
        guard engine.editingTextInputID == region.id else { return }
        if id == region.id {
            view?.becomeFirstResponder()
            return
        }
        remove()
        let editor: UIView
        if region.isMultiline {
            #if os(tvOS)
            // UITextView is read-only on tvOS. Keep the original multiline content visible.
            engine.endTextEditing()
            return
            #else
            let area = UITextView()
            area.text = region.text
            area.textColor = region.textColor.uiColor
            area.textContainer.lineFragmentPadding = 0
            area.delegate = self
            editor = area
            #endif
        } else {
            let field = UITextField()
            field.isSecureTextEntry = region.isSecure
            field.text = region.text
            field.textColor = region.textColor.uiColor
            field.attributedPlaceholder = NSAttributedString(string: region.placeholder,
                attributes: [.foregroundColor: region.placeholderColor.uiColor])
            field.delegate = self
            field.addTarget(self, action: #selector(changed), for: .editingChanged)
            editor = field
        }
        editor.accessibilityIdentifier = region.id
        editor.accessibilityLabel = region.placeholder.isEmpty ? region.id : region.placeholder
        editor.backgroundColor = region.backgroundColor.uiColor
        id = region.id
        view = editor
        host.addSubview(editor)
        reposition()
        if !editor.becomeFirstResponder() { engine.endTextEditing() }
    }

    func remove() {
        let old = view
        view = nil
        id = nil
        appliedFont = nil
        old?.resignFirstResponder()
        old?.removeFromSuperview()
    }

    func reposition() {
        guard let id, let view, let region = engine.textInputRegion(id: id) else { return }
        let spaces = engine.currentSpaces()
        let space = spaces.indices.contains(Int(region.scrollGroup)) ? spaces[Int(region.scrollGroup)] : .identity
        let visible = space.visible(region.frame.intersected(with: region.clipRect))
        let frame = space.toView(region.frame)
        let dx = CGFloat(region.padding.width * space.scale)
        let dy = CGFloat(region.padding.height * space.scale)
        let rect = CGRect(x: CGFloat(frame.x), y: CGFloat(frame.y), width: CGFloat(frame.width), height: CGFloat(frame.height))
        view.frame = rect.insetBy(dx: view is UITextField ? min(dx, rect.width / 2) : 1, dy: 1)
        view.isHidden = visible.width <= 0 || visible.height <= 0
        let clip = CGRect(x: CGFloat(visible.x), y: CGFloat(visible.y), width: CGFloat(visible.width), height: CGFloat(visible.height))
        view.layer.mask = nil
        if !clip.contains(view.frame) {
            let mask = CAShapeLayer()
            mask.path = UIBezierPath(rect: view.convert(clip, from: view.superview)).cgPath
            view.layer.mask = mask
        }
        (view as? UITextView)?.textContainerInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
        // Never assign text during layout. UIKit owns the selection and IME marked range.
        var spec = region.font
        spec.size *= space.scale
        if appliedFont != spec {
            appliedFont = spec
            let font = CoreTextMeasurer.makeCTFont(spec) as UIFont
            (view as? UITextField)?.font = font
            (view as? UITextView)?.font = font
        }
    }

    @objc private func changed(_ field: UITextField) {
        if field === view, let id { engine.updateTextInput(id: id, text: field.text ?? "") }
    }

    func textViewDidChange(_ textView: UITextView) {
        if textView === view, let id { engine.updateTextInput(id: id, text: textView.text ?? "") }
    }

    func textFieldShouldReturn(_ field: UITextField) -> Bool {
        guard field === view, let id, field.markedTextRange == nil else { return false }
        engine.commitTextInput(id: id, text: field.text ?? "")
        if engine.editingTextInputID == id { engine.endTextEditing() }
        return false
    }

    func textFieldDidEndEditing(_ field: UITextField) {
        if field === view, engine.editingTextInputID == id { engine.endTextEditing() }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        if textView === view, engine.editingTextInputID == id { engine.endTextEditing() }
    }
}

private extension ColorRGBA {
    var uiColor: UIColor { UIColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a)) }
}
#endif
