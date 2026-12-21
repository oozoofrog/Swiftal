import SwiftalCore

/// Built-in views lower themselves straight into layout nodes instead of evaluating `body`.
protocol ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode])
}

/// Inherited, per-subtree state while lowering a view tree (structural identity + text environment).
struct ResolveContext {
    var identity: UInt64
    var foreground: ColorRGBA = .text
    var font: FontSpec = .body
    var tracking: Float?
    var lineLimit: Int??
    var truncationMode: TextTruncationMode?
    var textAlignment: TextAlignment = .leading
    let measurer: any TextMeasurer

    init(identity: UInt64 = Identity.root, measurer: any TextMeasurer) {
        self.identity = identity
        self.measurer = measurer
    }

    /// Context for the `index`-th structural child.
    func child(_ index: Int) -> ResolveContext {
        scoped(UInt64(bitPattern: Int64(index)))
    }

    /// Context for a data-identified child (`ForEach`, `.id(_:)`).
    func child<H: Hashable>(hashing key: H) -> ResolveContext {
        scoped(UInt64(bitPattern: Int64(key.hashValue)) ^ Identity.explicitSalt)
    }

    func scoped(_ salt: UInt64) -> ResolveContext {
        var copy = self
        copy.identity = Identity.mix(identity, salt)
        return copy
    }

    func nodeID(_ tag: NodeTag) -> UInt64 {
        Identity.mix(identity, tag.rawValue)
    }
}

/// Lowers any view: built-ins resolve directly, composite views recurse into `body`.
func resolveView<V: SwiftalView>(_ view: V, _ context: ResolveContext, into nodes: inout [LayoutNode]) {
    if let builtin = view as? any ResolvableView {
        builtin.resolve(context, into: &nodes)
        return
    }
    guard V.Body.self != Never.self else {
        assertionFailure("\(V.self) declares Body == Never but is not a built-in SwiftalView")
        return
    }
    resolveView(view.body, context, into: &nodes)
}

/// Resolves a view that must occupy a single layout slot (wrapping siblings in a `ZStack`).
func resolveSingle<V: SwiftalView>(_ view: V, _ context: ResolveContext, alignment: Alignment = .center) -> LayoutNode? {
    var nodes: [LayoutNode] = []
    resolveView(view, context, into: &nodes)
    switch nodes.count {
    case 0: return nil
    case 1: return nodes[0]
    default: return ZStackNode(id: context.nodeID(.implicitGroup), alignment: alignment, children: nodes)
    }
}

/// Stable 64-bit structural identity hashing (splitmix64 finalizer).
enum Identity {
    static let root: UInt64 = 0xCBF2_9CE4_8422_2325
    static let explicitSalt: UInt64 = 0xA076_1D64_78BD_642F

    @inline(__always)
    static func mix(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var z = (a ^ (b &* 0x9E37_79B9_7F4A_7C15)) &+ 0x632B_E59B_D9B4_E019 &+ (a << 7)
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return z == 0 ? 1 : z
    }
}

enum NodeTag: UInt64 {
    case scroll = 0x5343
    case vstack = 0x5653, hstack = 0x4853, zstack = 0x5A53, spacer = 0x5350
    case text = 0x5458, numericText = 0x4E54, shape = 0x5348, line = 0x4C4E, canvas = 0x4356
    case padding = 0x5044, frame = 0x4652, decoration = 0x4443, decorationContent = 0x4443_0001
    case backgroundShape = 0x4253, overlayShape = 0x4F53
    case clip = 0x434C, opacity = 0x4F50, zIndex = 0x5A49, chamfer = 0x4348
    case interaction = 0x494E, card = 0x4344, cardBackground = 0x4344_0001, cardContent = 0x4344_0002
    case implicitGroup = 0x4947
    case transform = 0x5447, image = 0x494D, shadow = 0x5344, gradient = 0x4744
    case control = 0x4354, textInput = 0x5449
    case viewport3D = 0x5633, surface3D = 0x5333, surfaceSummary = 0x5333_0001, scene3D = 0x4D33
}
