import SwiftalCore

/// A declarative, value-typed description of UI.
///
/// Bodies are evaluated by `SwiftalEngine` in its background layout pass, never on the
/// main thread, so every view must be `Sendable`.
public protocol SwiftalView: Sendable {
    associatedtype Body: SwiftalView
    @ViewBuilder var body: Body { get }

    // How the layout pass lowers the view. Only the built-in views implement these two. They are requirements, because
    // a cast to an internal protocol looks the conformance up and copies the view to the heap, once for every view.

    /// The node of a view that is one leaf. Synchronous, so it must not lead to another view of unknown type.
    func _leaf(_ context: _ResolveContext) -> _LayoutNode?
    /// Appends the nodes of a view for which `_leaf` returned nil.
    func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async
}

extension SwiftalView {
    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? { nil }

    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        guard Body.self != Never.self else {
            assertionFailure("\(Self.self) declares Body == Never but is not a built-in SwiftalView")
            return
        }
        await resolveView(body, context, into: &nodes)
    }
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

    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? { self?._leaf(context) }

    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        await self?._resolve(context, into: &nodes)
    }
}

extension Array: SwiftalView where Element: SwiftalView {
    public typealias Body = Never

    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        for (index, view) in enumerated() {
            await resolveView(view, context.child(index), into: &nodes)
        }
    }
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

extension EmptyView {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {}
}

extension TupleView {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        var index = 0
        for child in repeat each value {
            await resolveView(child, context.child(index), into: &nodes)
            index += 1
        }
    }
}

extension ConditionalContent {
    public func _leaf(_ context: _ResolveContext) -> _LayoutNode? {
        switch self {
        case .first(let view): view._leaf(context.child(0))
        case .second(let view): view._leaf(context.child(1))
        }
    }

    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        switch self {
        case .first(let view): await view._resolve(context.child(0), into: &nodes)
        case .second(let view): await view._resolve(context.child(1), into: &nodes)
        }
    }
}

extension AnySwiftalView {
    public func _resolve(_ context: _ResolveContext, into nodes: inout [_LayoutNode]) async {
        await resolveView(storage, context, into: &nodes)
    }
}
