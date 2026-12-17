import SwiftalCore

/// Only geometry crosses the layout queue. The document is accessed on the main actor.
package struct RichTextPlacement: Sendable {
    #if os(macOS)
    package let document: RichTextDocument
    package let frame: Rect2D
    package let clip: Rect2D
    package let group: UInt32
    #endif
}

#if os(macOS)
/// A persistent TextKit editing surface in a Swiftal host. Use one placement per document.
public struct RichTextEditor: SwiftalView {
    public typealias Body = Never
    public let document: RichTextDocument

    public init(_ document: RichTextDocument) { self.document = document }
}

extension RichTextEditor: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(RichEditorNode(id: context.nodeID(.textInput), document: document))
    }
}

private final class RichEditorNode: LayoutNode {
    let document: RichTextDocument
    init(id: UInt64, document: RichTextDocument) {
        self.document = document
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { true }
    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        Size2D(width: proposal.width ?? 320, height: proposal.height ?? 240)
    }

    override func emit(_ emitter: Emitter) {
        guard !emitter.inert else { return }
        emitter.richEditors.append(RichTextPlacement(document: document, frame: frame,
                                                       clip: emitter.clip, group: emitter.space))
    }
}
#endif
