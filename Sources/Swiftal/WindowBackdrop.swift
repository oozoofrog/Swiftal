#if os(macOS)
import AppKit
import SwiftalDSL

extension WindowBackdrop {
    /// Map an app-owned source texture stretched across a view into a receiving view.
    /// Recompute when either window moves or resizes. Coordinates stay in points
    /// even when the two windows have different backing scales.
    @MainActor public init?(key: TextureKey, source: NSView, receiver: NSView) {
        guard let back = source.window, let front = receiver.window,
              back.isVisible, !back.isMiniaturized, !source.isHiddenOrHasHiddenAncestor else { return nil }
        let image = back.convertToScreen(source.convert(source.bounds, to: nil))
        let target = front.convertToScreen(receiver.convert(receiver.bounds, to: nil))
        guard image.intersects(target) else { return nil }
        self.init(key: key, frame: .init(x: Float(image.minX - target.minX), y: Float(target.maxY - image.maxY),
                                         width: Float(image.width), height: Float(image.height)))
    }
}
#endif
