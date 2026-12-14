import SwiftalCore

/// Result builder assembling `SwiftalView` hierarchies (blocks, `if`/`else`, `if let`, `switch`, `for`).
@resultBuilder
public struct ViewBuilder {
    public static func buildBlock() -> EmptyView {
        EmptyView()
    }

    public static func buildBlock<Content: SwiftalView>(_ content: Content) -> Content {
        content
    }

    /// Any number of children (the parameter pack replaces SwiftUI's historical 10-child limit).
    public static func buildBlock<each Content: SwiftalView>(_ content: repeat each Content) -> TupleView<repeat each Content> {
        TupleView(repeat each content)
    }

    public static func buildOptional<Content: SwiftalView>(_ content: Content?) -> Content? {
        content
    }

    public static func buildEither<TrueContent: SwiftalView, FalseContent: SwiftalView>(
        first content: TrueContent
    ) -> ConditionalContent<TrueContent, FalseContent> {
        .first(content)
    }

    public static func buildEither<TrueContent: SwiftalView, FalseContent: SwiftalView>(
        second content: FalseContent
    ) -> ConditionalContent<TrueContent, FalseContent> {
        .second(content)
    }

    public static func buildArray<Content: SwiftalView>(_ components: [Content]) -> [Content] {
        components
    }

    public static func buildLimitedAvailability<Content: SwiftalView>(_ content: Content) -> AnySwiftalView {
        AnySwiftalView(content)
    }
}
