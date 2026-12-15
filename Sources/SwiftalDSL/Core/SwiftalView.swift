import SwiftalCore

/// A declarative, value-typed description of UI.
///
/// Bodies are evaluated by `SwiftalEngine` on its serial background layout queue, never on the
/// main thread, so every view must be `Sendable`.
public protocol SwiftalView: Sendable {
    associatedtype Body: SwiftalView
    @ViewBuilder var body: Body { get }
}

extension SwiftalView where Body == Never {
    /// Primitive views are lowered directly by the layout engine; their body is never evaluated.
    public var body: Never {
        fatalError("\(Self.self) is a primitive SwiftalView; its body must never be evaluated.")
    }
}

extension Never: SwiftalView {
    public typealias Body = Never
    public var body: Never {
        fatalError("Never is a primitive SwiftalView; its body must never be evaluated.")
    }
}

/// A view that produces nothing (no layout slot, no spacing, no primitives).
public struct EmptyView: SwiftalView {
    public typealias Body = Never
    public init() {}
}

/// Statically typed list of child views produced by `ViewBuilder.buildBlock`.
public struct TupleView<each Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let value: (repeat each Content)

    public init(_ value: repeat each Content) {
        self.value = (repeat each value)
    }
}

/// Result of `if`/`else` and `switch` inside a `@ViewBuilder`.
public enum ConditionalContent<TrueContent: SwiftalView, FalseContent: SwiftalView>: SwiftalView {
    public typealias Body = Never
    case first(TrueContent)
    case second(FalseContent)
}

extension Optional: SwiftalView where Wrapped: SwiftalView {
    public typealias Body = Never
}

extension Array: SwiftalView where Element: SwiftalView {
    public typealias Body = Never
}

/// Type-erased, `Sendable` view wrapper for heterogeneous containers.
public struct AnySwiftalView: SwiftalView {
    public typealias Body = Never
    let storage: any SwiftalView

    public init<V: SwiftalView>(_ view: V) {
        if let erased = view as? AnySwiftalView {
            storage = erased.storage
        } else {
            storage = view
        }
    }
}

/// Adapts a `@Sendable` builder closure into a view whose body re-runs the closure on every pass.
struct ClosureView<Content: SwiftalView>: SwiftalView {
    let make: @Sendable () -> Content
    var body: Content { make() }
}

// MARK: - Structural lowering

extension EmptyView: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {}
}

extension TupleView: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        var index = 0
        for child in repeat each value {
            resolveView(child, context.child(index), into: &nodes)
            index += 1
        }
    }
}

extension ConditionalContent: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        switch self {
        case .first(let view): resolveView(view, context.child(0), into: &nodes)
        case .second(let view): resolveView(view, context.child(1), into: &nodes)
        }
    }
}

extension Optional: ResolvableView where Wrapped: SwiftalView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        if let view = self {
            resolveView(view, context, into: &nodes)
        }
    }
}

extension Array: ResolvableView where Element: SwiftalView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        for (index, view) in enumerated() {
            resolveView(view, context.child(index), into: &nodes)
        }
    }
}

extension AnySwiftalView: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        resolveView(storage, context, into: &nodes)
    }
}
