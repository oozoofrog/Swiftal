import SwiftalCore

// MARK: - Viewport3D

/// Perspective window into a 3D world. Children are laid out inside the viewport's frame as usual and
/// rest on the world's `z == 0` plane, which `Camera3D.standard2D` (the default camera) maps 1:1 onto the
/// frame. `Surface3D` lifts any 2D subtree onto its own plane; `Scene3D` adds opaque meshes and 3D lines.
///
/// Change the camera at runtime with `setCamera3D(_:forViewport:)` / `playCameraTransition(_:completion:)`
/// on `SwiftalHostView` or `SwiftalEngine`: zero layout passes, no scene rebuild.
public struct Viewport3D<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let id: String
    public let camera: Camera3D?
    public let depthBuffer: DepthBufferMode
    public let debugDepthBuffer: Bool
    public let content: Content

    /// `camera == nil` uses `Camera3D.standard2D(viewport:)` for the laid-out frame.
    public init(id: String, camera: Camera3D? = nil, depthBuffer: DepthBufferMode = .automatic,
                debugDepthBuffer: Bool = false, @ViewBuilder content: () -> Content) {
        self.id = id
        self.camera = camera
        self.depthBuffer = depthBuffer
        self.debugDepthBuffer = debugDepthBuffer
        self.content = content()
    }
}

extension Viewport3D: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let nodeID = context.nodeID(.viewport3D)
        var children = [LayoutNode]()
        resolveView(content, context.scoped(nodeID), into: &children)
        let body = ZStackNode(id: Identity.mix(nodeID, NodeTag.implicitGroup.rawValue), alignment: .topLeading,
                              children: children)
        nodes.append(Viewport3DNode(id: nodeID, viewportID: id, camera: camera, depthBuffer: depthBuffer,
                                    debugDepthBuffer: debugDepthBuffer, child: body))
    }
}

final class Viewport3DNode: LayoutNode {
    let viewportID: String
    let camera: Camera3D?
    let depthBuffer: DepthBufferMode
    let debugDepthBuffer: Bool
    let child: LayoutNode

    init(id: UInt64, viewportID: String, camera: Camera3D?, depthBuffer: DepthBufferMode, debugDepthBuffer: Bool,
         child: LayoutNode) {
        self.viewportID = viewportID
        self.camera = camera
        self.depthBuffer = depthBuffer
        self.debugDepthBuffer = debugDepthBuffer
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { true }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        let ideal = child.measure(proposal)
        return Size2D(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
    }

    override func place(in rect: Rect2D) {
        frame = rect
        child.place(in: rect)
    }

    override func emit(_ emitter: Emitter) {
        emitter.within(viewport: viewportID, frame: frame, camera: camera, depthBuffer: depthBuffer,
                       debugDepthBuffer: debugDepthBuffer) { child.emit(emitter) }
    }
}

// MARK: - Surface3D

/// Lifts any 2D subtree (stacks, cards, text, buttons, canvases, sparklines, VFX) onto its own plane in
/// the enclosing `Viewport3D`'s world. Content keeps its layout; the GPU projects, depth-tests, hit-tests and
/// fades it in 3D. Outside a `Viewport3D` the surface gets an implicit `standard2D` viewport over its frame.
///
/// Place it at runtime with `setSpatialTransform(_:forLayer:)` / `playSpatialTransition(_:completion:)`
/// (zero layout passes). With `accessibilitySummary`, a recessed surface (projected scale below
/// `SpatialLayerInfo.summaryCollapseScale`) exposes one summary element instead of its children.
public struct Surface3D<Content: SwiftalView>: SwiftalView {
    public typealias Body = Never
    public let id: String
    public let transform: Transform3D
    public let accessibilitySummary: String?
    public let onSummaryPress: (@Sendable () -> Void)?
    public let content: Content

    public init(id: String, transform: Transform3D = .identity, accessibilitySummary: String? = nil,
                onSummaryPress: (@Sendable () -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.id = id
        self.transform = transform
        self.accessibilitySummary = accessibilitySummary
        self.onSummaryPress = onSummaryPress
        self.content = content()
    }
}

extension Surface3D: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        let nodeID = context.nodeID(.surface3D)
        var children = [LayoutNode]()
        resolveView(content, context.scoped(nodeID), into: &children)
        let body: LayoutNode = children.count == 1 ? children[0]
            : ZStackNode(id: Identity.mix(nodeID, NodeTag.implicitGroup.rawValue), alignment: .topLeading,
                         children: children)
        nodes.append(Surface3DNode(id: nodeID, layerID: id, declared: transform, summary: accessibilitySummary,
                                   onSummaryPress: onSummaryPress, child: body))
    }
}

final class Surface3DNode: LayoutNode {
    let layerID: String
    let declared: Transform3D
    let summary: String?
    let onSummaryPress: (@Sendable () -> Void)?
    let child: LayoutNode

    init(id: UInt64, layerID: String, declared: Transform3D, summary: String?,
         onSummaryPress: (@Sendable () -> Void)?, child: LayoutNode) {
        self.layerID = layerID
        self.declared = declared
        self.summary = summary
        self.onSummaryPress = onSummaryPress
        self.child = child
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { child.isFlexible(axis) }
    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D { child.measure(proposal) }

    override func place(in rect: Rect2D) {
        frame = rect
        child.place(in: rect)
    }

    override func emit(_ emitter: Emitter) {
        guard let viewport = emitter.viewport3D else {
            emitter.within(viewport: "surface:" + layerID, frame: frame, camera: nil, depthBuffer: .automatic,
                           debugDepthBuffer: false) { emitLayer(emitter, viewportID: "surface:" + layerID) }
            return
        }
        emitLayer(emitter, viewportID: viewport.id)
    }

    private func emitLayer(_ emitter: Emitter, viewportID: String) {
        let groupId = emitter.allocateSpace()
        var summaryID: UInt64 = 0
        if let summary {
            summaryID = Identity.mix(id, NodeTag.surfaceSummary.rawValue)
            emitter.accessibilityNodes.append(AccessibilityNode(
                id: summaryID, frame: frame, scrollGroup: UInt32(groupId), identifier: "surface3d." + layerID,
                label: summary, role: onSummaryPress == nil ? .group : .button, pressAction: onSummaryPress))
        }
        emitter.spatialLayers.append(SpatialLayerInfo(
            id: layerID, viewportID: viewportID, groupId: groupId, frame: frame, declared: declared,
            parentGroup: UInt16(truncatingIfNeeded: emitter.space), clipRect: emitter.clip,
            accessibilitySummary: summary, summaryNodeID: summaryID, zIndex: emitter.zIndex,
            order: emitter.spatialLayers.count))
        let saved = emitter.layer3D
        emitter.layer3D = layerID
        emitter.breakPaintSegment()
        emitter.within(space: groupId) { child.emit(emitter) }
        emitter.breakPaintSegment()
        emitter.layer3D = saved
    }
}

// MARK: - Scene3D

/// Opaque `Mesh3D` geometry (Pass 1, writes depth) and glowing 3D lines (Pass 2, depth-tested) in the
/// enclosing `Viewport3D`. `build` runs on the layout queue and receives this view's frame in the viewport's
/// world coordinates (points, viewport-local, `z == 0` plane). Inside a `Surface3D` the meshes ride on that
/// surface's plane. Outside a `Viewport3D` the scene gets an implicit `standard2D` viewport over its frame.
/// Fills its proposal like a `Canvas`. Move it at runtime with `setSpatialTransform(_:forLayer: id)`.
public struct Scene3D: SwiftalView {
    public typealias Body = Never
    public let id: String
    public let transform: Transform3D
    public let debugDepth: Bool
    public let build: @Sendable (Rect2D) -> Mesh3D

    public init(id: String, transform: Transform3D = .identity, debugDepth: Bool = false,
                build: @escaping @Sendable (Rect2D) -> Mesh3D) {
        self.id = id
        self.transform = transform
        self.debugDepth = debugDepth
        self.build = build
    }
}

extension Scene3D: ResolvableView {
    func resolve(_ context: ResolveContext, into nodes: inout [LayoutNode]) {
        nodes.append(Scene3DNode(id: context.nodeID(.scene3D), sceneID: id, transform: transform,
                                 debugDepth: debugDepth, build: build))
    }
}

final class Scene3DNode: LayoutNode {
    let sceneID: String
    let transform: Transform3D
    let debugDepth: Bool
    let build: @Sendable (Rect2D) -> Mesh3D

    init(id: UInt64, sceneID: String, transform: Transform3D, debugDepth: Bool,
         build: @escaping @Sendable (Rect2D) -> Mesh3D) {
        self.sceneID = sceneID
        self.transform = transform
        self.debugDepth = debugDepth
        self.build = build
        super.init(id: id)
    }

    override func computeFlexible(_ axis: Axis) -> Bool { true }

    override func sizeThatFits(_ proposal: ProposedSize) -> Size2D {
        Size2D(width: proposal.width ?? 100, height: proposal.height ?? 100)
    }

    override func emit(_ emitter: Emitter) {
        guard let viewport = emitter.viewport3D else {
            emitter.within(viewport: "scene:" + sceneID, frame: frame, camera: nil, depthBuffer: .automatic,
                           debugDepthBuffer: false) { emitMesh(emitter, viewportID: "scene:" + sceneID, origin: frame.origin) }
            return
        }
        emitMesh(emitter, viewportID: viewport.id, origin: viewport.frame.origin)
    }

    private func emitMesh(_ emitter: Emitter, viewportID: String, origin: Point2D) {
        let local = Rect2D(x: frame.x - origin.x, y: frame.y - origin.y, width: frame.width, height: frame.height)
        var instance = Mesh3DInstance(id: sceneID, viewportID: viewportID, layerID: emitter.layer3D,
                                      transform: transform, mesh: build(local), debugDepth: debugDepth)
        // Its own paint segment: the scene's lines paint between what was declared before and after it.
        emitter.breakPaintSegment()
        instance.zIndex = emitter.zIndex
        instance.paintSegment = emitter.paintSegment
        emitter.meshes3D.append(instance)
        emitter.breakPaintSegment()
    }
}

// MARK: - Links3D

/// One glowing link between two world points, bowed toward the viewer by `lift` points.
public struct Link3D: Sendable, Equatable {
    public var from: SIMD3<Float>
    public var to: SIMD3<Float>
    public var color: ColorRGBA
    public var width: Float
    public var lift: Float

    public init(from: SIMD3<Float>, to: SIMD3<Float>, color: ColorRGBA = .cyan, width: Float = 2, lift: Float = 0) {
        self.from = from
        self.to = to
        self.color = color
        self.width = width
        self.lift = lift
    }
}

/// Depth-tested glowing 3D links (Pass 2 lines) in the enclosing `Viewport3D`'s world, e.g. connecting a
/// recessed stratum to the front one. Points are viewport-local world coordinates.
public struct Links3D: SwiftalView {
    public let id: String
    public let links: [Link3D]
    public let segments: Int

    public init(id: String, links: [Link3D], segments: Int = 16) {
        self.id = id
        self.links = links
        self.segments = max(1, segments)
    }

    public var body: some SwiftalView {
        let links = links, segments = segments
        return Scene3D(id: id) { _ in
            Mesh3D.combine(links.map { link in
                let mid = (link.from + link.to) * 0.5 + SIMD3(0, 0, link.lift * 2)
                let points = (0...segments).map { k -> SIMD3<Float> in
                    let t = Float(k) / Float(segments), u = 1 - t
                    return link.from * (u * u) + mid * (2 * u * t) + link.to * (t * t)
                }
                return Mesh3D.polyline(points, color: link.color, width: link.width)
            })
        }
    }
}
