import SwiftalCore

/// Builds one child per element; each element's `ID` is mixed into the child's stable `nodeID`.
public struct ForEach<Data: RandomAccessCollection & Sendable, ID: Hashable & Sendable, Content: SwiftalView>: SwiftalView
where Data.Element: Sendable {
    public typealias Body = Never

    public let data: Data
    let id: KeyPath<Data.Element, ID> & Sendable
    let content: @Sendable (Data.Element) -> Content

    public init(
        _ data: Data,
        id: KeyPath<Data.Element, ID> & Sendable,
        @ViewBuilder content: @escaping @Sendable (Data.Element) -> Content
    ) {
        self.data = data
        self.id = id
        self.content = content
    }
}

extension ForEach where Data.Element: Identifiable, Data.Element.ID: Sendable, ID == Data.Element.ID {
    public init(_ data: Data, @ViewBuilder content: @escaping @Sendable (Data.Element) -> Content) {
        self.init(data, id: \Data.Element.id, content: content)
    }
}

extension ForEach where Data == Range<Int>, ID == Int {
    public init(_ data: Range<Int>, @ViewBuilder content: @escaping @Sendable (Int) -> Content) {
        self.init(data, id: \Int.self, content: content)
    }
}

extension ForEach: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.reserveCapacity(nodes.count + data.count)
        for element in data {
            let key = element[keyPath: id]
            resolveView(content(element), context.child(hashing: key), into: &nodes)
        }
    }
}
