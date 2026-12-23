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

extension ForEach {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        let elements = elements
        nodes.reserveCapacity(nodes.count + elements.count)
        for element in elements {
            let key = element[keyPath: id]
            await resolveView(content(element), context.child(hashing: key), into: &nodes)
        }
    }

    /// An unspecialized step through a `Range<Int>` costs as much as the layout of a small view.
    private var elements: [Data.Element] {
        guard let range = data as? Range<Int> else { return Array(data) }
        return Array(range) as Any as! [Data.Element]
    }
}
