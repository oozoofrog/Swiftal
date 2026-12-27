import AppKit
import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
@testable import SwiftalMetal
import simd
import Testing

/// BGRA8 readback (`renderOffscreen` output).
private struct Raster {
    let data: CFData
    let stride: Int
    let width: Int
    let height: Int

    init(_ image: CGImage) {
        data = image.dataProvider!.data!
        stride = image.bytesPerRow
        width = image.width
        height = image.height
    }

    func rgb(_ x: Int, _ y: Int) -> SIMD3<Int> {
        let p = CFDataGetBytePtr(data)! + y * stride + x * 4
        return SIMD3(Int(p[2]), Int(p[1]), Int(p[0]))
    }

    /// Pixels whose largest channel differs by more than `threshold`, and the mean absolute channel delta.
    func difference(_ other: Raster, threshold: Int) -> (count: Int, mean: Double) {
        var count = 0
        var total = 0
        for y in 0..<height {
            for x in 0..<width {
                let a = rgb(x, y), b = other.rgb(x, y)
                let d = SIMD3(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z))
                total += d.x + d.y + d.z
                if max(d.x, max(d.y, d.z)) > threshold { count += 1 }
            }
        }
        return (count, Double(total) / Double(width * height * 3))
    }
}

/// Viewport 400 × 300 (standard camera: fov 38°, D ≈ 435.6). Back stratum recessed 400 pt (projected scale ≈ 0.52),
/// front stratum on the z = 0 plane (1:1 with the 2D layout).
private struct Deck: SwiftalView {
    let taps: Signal<[String]>
    var depth: DepthBufferMode = .automatic

    var body: some SwiftalView {
        Viewport3D(id: "deck", depthBuffer: depth) {
            ZStack(alignment: .topLeading) {
                Surface3D(id: "back", transform: Transform3D(translation: SIMD3(0, 0, -400)),
                          accessibilitySummary: "Back stratum") {
                    RoundedRect(cornerRadius: 0, fill: ColorRGBA(r: 1, g: 0, b: 1))
                        .frame(width: 200, height: 140)
                        .onTap { taps.update { $0.append("back") } }
                        .accessibility(identifier: "back.card", label: "Back card")
                }
                .padding(EdgeInsets(top: 40, leading: 40))
                Surface3D(id: "front", accessibilitySummary: "Front stratum") {
                    RoundedRect(cornerRadius: 0, fill: ColorRGBA(r: 0, g: 1, b: 1))
                        .frame(width: 160, height: 120)
                        .onTap { taps.update { $0.append("front") } }
                        .accessibility(identifier: "front.card", label: "Front card")
                }
                .padding(EdgeInsets(top: 120, leading: 180))
                Scene3D(id: "chassis") { frame in
                    Mesh3D.box(center: SIMD3(frame.midX, frame.midY, -150), size: SIMD3(60, 40, 30),
                               color: ColorRGBA(r: 0.1, g: 0.3, b: 1))
                        + Mesh3D.line(from: SIMD3(20, 20, -400), to: SIMD3(380, 280, 0), color: .white, width: 2)
                }
            }
        }
    }
}

/// 200 × 200 viewport: a red wall surface at `wallZ` and an opaque blue box at the origin plane.
private struct Occlusion: SwiftalView {
    let wallZ: Float

    var body: some SwiftalView {
        Viewport3D(id: "occ", depthBuffer: .enabled) {
            ZStack(alignment: .topLeading) {
                Surface3D(id: "wall", transform: Transform3D(translation: SIMD3(0, 0, wallZ))) {
                    RoundedRect(cornerRadius: 0, fill: ColorRGBA(r: 1, g: 0, b: 0)).frame(width: 200, height: 200)
                }
                Scene3D(id: "box") { _ in
                    Mesh3D.box(center: SIMD3(100, 100, 0), size: SIMD3(80, 80, 40), color: ColorRGBA(r: 0.1, g: 0.2, b: 1))
                }
            }
        }
    }
}

private struct Card: SwiftalView {
    var body: some SwiftalView {
        ZStack(alignment: .topLeading) {
            RoundedRect(cornerRadius: 14, fill: ColorRGBA(r: 0.1, g: 0.8, b: 0.9))
                .frame(width: 180, height: 110)
                .padding(EdgeInsets(top: 50, leading: 60))
            Circle(fill: ColorRGBA(r: 1, g: 0.2, b: 0.6)).frame(width: 40, height: 40)
                .padding(EdgeInsets(top: 170, leading: 250))
        }
    }
}

private struct SurfacedCard: SwiftalView {
    var body: some SwiftalView {
        Viewport3D(id: "parity") {
            Surface3D(id: "card") { Card().frame(width: 400, height: 300, alignment: .topLeading) }
        }
    }
}

/// Top view (400 × 300) of a square well (green walls, blue floor, grey lip) and a raised die (red top, yellow walls).
private struct WellAndDie: SwiftalView {
    static let well = Rect2D(x: 60, y: 90, width: 120, height: 120)
    static let die = Rect2D(x: 250, y: 110, width: 80, height: 80)

    var body: some SwiftalView {
        Viewport3D(id: "bench", depthBuffer: .enabled) {
            Scene3D(id: "parts") { _ in
                Mesh3D.recessedWell(rect: Self.well, topZ: 0, depth: 60, wallColor: ColorRGBA(r: 0, g: 1, b: 0),
                                    floorColor: ColorRGBA(r: 0, g: 0, b: 1), lip: 24,
                                    lipColor: ColorRGBA(r: 0.5, g: 0.5, b: 0.5))
                    + Mesh3D.recessedWell(rect: Rect2D(x: 160, y: 20, width: 60, height: 50), topZ: -10, depth: 20,
                                          wallColor: .white, floorColor: .black, circular: true, segments: 20)
                    + Mesh3D.extrudedDie(rect: Self.die, baseZ: -50, height: 40, topColor: ColorRGBA(r: 1, g: 0, b: 0),
                                         sideColor: ColorRGBA(r: 1, g: 1, b: 0))
            }
        }
    }
}

@MainActor private func privateRenderer() throws -> MetalBackgroundRenderer {
    // Private contexts: `sharedPrecompiledContext` expects the shared context to hold only the 5 2D pipelines.
    try MetalBackgroundRenderer(context: SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice())))
}

private func restSpaces(_ scene: RenderScene, spatial: [String: Transform3D] = [:]) -> [SpaceTransform] {
    scene.resolveSpaces(scrollOffset: { _ in .zero }, transform: { $0.declared },
                        spatial: { id, declared in spatial[id] ?? declared }, camera: { $0.camera })
}

@Suite(.serialized, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct Spatial3DTests {
    @Test func strideAndPrecompiledLibrary() async throws {
        #expect(MemoryLayout<Instance>.stride == 128)
        #expect(MemoryLayout<GlyphQuad>.stride == 80)
        #expect(MemoryLayout<SpaceGPU>.stride == 32)
        #expect(MemoryLayout<MetalBackgroundRenderer.Uniforms>.stride == 64)
        #expect(MemoryLayout<MetalBackgroundRenderer.CRTControls>.stride == 64)
        #expect(MemoryLayout<RenderPrimitive>.stride == 240)
        #expect(MemoryLayout<Vertex3D>.stride == 48)
        #expect(MemoryLayout<Line3DVertex>.stride == 32)
        #expect(MemoryLayout<SpatialLayerGPU>.stride == 80)
        #expect(MemoryLayout<MeshUniforms>.stride == 192)
        let renderer = try privateRenderer()
        let engine = SwiftalEngine(root: Deck(taps: .init([])), consumer: renderer,
                                         viewport: Size2D(width: 400, height: 300), scale: 1)
        _ = try await renderer.renderOffscreen(scene: engine.buildScene())
        let snapshot = await renderer.context.resourceSnapshot()
        #expect(snapshot.usedPrecompiledLibrary)
        // 5 base + 7 lazily built depth-pass pipelines (the 2D image pipeline stays unloaded: no images here).
        #expect(snapshot.pipelineCount == 5 + SwiftalShaders.Spatial.pipelineCount)
        #expect(SwiftalShaders.Spatial.pipelineCount == 7)
    }

    @Test @MainActor func cameraAndSpatialFlightsNeverLayOut() async throws {
        let renderer = try privateRenderer()
        let engine = SwiftalEngine(root: Deck(taps: .init([])), consumer: renderer,
                                   viewport: Size2D(width: 400, height: 300), scale: 2)
        let scene = await engine.buildScene()
        #expect(scene.has3D && scene.spatialLayers.count == 2 && scene.meshes3D.count == 1)
        _ = try await renderer.measureSubmittedFrame()
        let passes = engine.layoutPassCount
        let serial = renderer.submittedSerial
        let rebuilds = await renderer.metrics.slotRebuilds
        let declared = try #require(engine.camera(forViewport: "deck"))
        let orbit = declared.orbited(yaw: 0.6, pitch: -0.2)
        engine.playCameraTransition(CameraTransition(viewportID: "deck", from: declared, to: orbit,
                                                     timeline: GPUTimeline(startTime: 0, duration: 1)))
        engine.playSpatialTransition(SpatialTransition(
            id: "back", from: Transform3D(translation: SIMD3(0, 0, -400)),
            to: Transform3D(translation: SIMD3(0, 0, -100), rotationEuler: SIMD3(0.3, 0.4, 0)),
            timeline: GPUTimeline(startTime: 0, duration: 1)))
        engine.playSpatialTransition(SpatialTransition(id: "chassis", from: .identity,
                                                       to: Transform3D(rotationEuler: SIMD3(0, 2 * .pi, 0)),
                                                       timeline: GPUTimeline(startTime: 0, duration: 1, repeats: true)))
        engine.setSpatialTransform(Transform3D(opacity: 0.5), forLayer: "front")
        engine.setDebugDepthBuffer(true, forViewport: "deck")
        for i in 1...60 {
            if i == 30 { engine.setCamera3D(orbit.orbited(yaw: 0.1, pitch: 0), forViewport: "deck") }
            _ = try await renderer.measureSubmittedFrame(animationClock: Double(i) / 60)
        }
        #expect(engine.layoutPassCount == passes)
        #expect(renderer.submittedSerial == serial)
        #expect(await renderer.frameSerials().allSatisfy { $0 == nil || $0 == serial })
        #expect(await renderer.metrics.slotRebuilds == rebuilds)
        #expect(renderer.camera(forViewport: "deck") == orbit.orbited(yaw: 0.1, pitch: 0))
        #expect(renderer.spatialTransform(forLayer: "front")?.opacity == 0.5)
        // A repeating GPU flight keeps the display link alive; a finished one does not.
        #expect(renderer.isAnimating)
        engine.setSpatialTransform(.identity, forLayer: "chassis")
        #expect(!renderer.isAnimating)
        #expect(engine.layoutPassCount == passes)
    }

    @Test func releaseReturnsDepthAndMeshBytesToZero() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let memoryless = context.device.supportsFamily(.apple4)
        do {
            let renderer = try MetalBackgroundRenderer(context: context)
            let explicit = SwiftalEngine(root: Deck(taps: .init([]), depth: .enabled), consumer: renderer,
                                               viewport: Size2D(width: 400, height: 300), scale: 2)
            let scene = await explicit.buildScene()
            for cycle in 0..<3 {
                _ = try await renderer.renderOffscreen(scene: scene, screenEffect: cycle == 1 ? .cyberpunkCRT() : .off)
                let live = await renderer.resourceSnapshot()
                #expect(live.depthTextureBytes >= 400 * 2 * 300 * 2 * 4, "cycle \(cycle)")
                #expect(live.meshBufferBytes > 0 && live.geometryBufferBytes > 0)
                await renderer.releaseResources(.allRecreatable)
                let empty = await context.resourceSnapshot()
                #expect(empty.depthTextureBytes == 0 && empty.meshBufferBytes == 0, "cycle \(cycle)")
                #expect(empty.intermediateTextureBytes == 0 && empty.atlasBytes == 0 && empty.glyphBufferBytes == 0)
            }
            // Turning the CRT effect off drops intermediates and every depth / mesh resource too.
            renderer.submit(scene: scene)
            _ = try await renderer.measureSubmittedFrame(screenEffect: .cyberpunkCRT())
            renderer.setScreenEffect(.cyberpunkCRT())
            #expect(await renderer.resourceSnapshot().meshBufferBytes > 0)
            renderer.setScreenEffect(.off)
            _ = await renderer.frameSerials() // drains the render queue
            let dropped = await renderer.resourceSnapshot()
            #expect(dropped.depthTextureBytes == 0 && dropped.meshBufferBytes == 0 && dropped.intermediateTextureBytes == 0)

            // `.automatic` depth on Apple GPUs is memoryless: never resident, counted as 0 bytes.
            let automatic = SwiftalEngine(root: Deck(taps: .init([])), consumer: renderer,
                                                viewport: Size2D(width: 400, height: 300), scale: 2)
            _ = try await renderer.renderOffscreen(scene: automatic.buildScene())
            #expect(await renderer.resourceSnapshot().depthTextureBytes == (memoryless ? 0 : 400 * 2 * 300 * 2 * 4))
            await renderer.releaseResources(.allRecreatable)
            withExtendedLifetime((explicit, automatic)) {}
        }
        for _ in 0..<200 {
            if await context.resourceSnapshot().activeRendererCount == 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let final = await context.resourceSnapshot()
        #expect(final.activeRendererCount == 0)
        #expect(final.depthTextureBytes == 0 && final.meshBufferBytes == 0 && final.atlasBytes == 0)
        #expect(final.intermediateTextureBytes == 0)
    }

    @Test @MainActor func flowPointMovesInOrderAndRepeatsWithoutLayout() async throws {
        let renderer = try privateRenderer()
        let size = Size2D(width: 80, height: 80)
        let view = Canvas(size: size) { _, pen in
            pen.flowPoint(at: .init(x: 40, y: 40), travel: [0, 40], rate: 0.5,
                          phase: 0, color: .white, diameter: 6)
        }
        let engine = SwiftalEngine(root: view, consumer: renderer, viewport: size, scale: 1, clearColor: .black)
        let scene = await engine.buildScene()
        func image(_ t: Double) async throws -> Raster {
            Raster(try await renderer.renderOffscreen(scene: scene, animationClock: t))
        }
        let early = try await image(0.5), late = try await image(1.5)
        #expect(early.rgb(40, 30).x > 200 && early.rgb(40, 50).x < 10)
        #expect(late.rgb(40, 30).x < 10 && late.rgb(40, 50).x > 200)
        #expect(try await early.difference(image(2.5), threshold: 0).count == 0)
        #expect(try await image(2).rgb(40, 20).x == 0)
        #expect(engine.layoutPassCount == 1)
    }

    @Test func unlitMeshUsesVertexColorForEveryNormal() async throws {
        let renderer = try privateRenderer()
        let viewport = Size2D(width: 120, height: 120)
        func pixel(_ normal: SIMD3<Float>) async throws -> SIMD3<Int> {
            let view = Viewport3D(id: "unlit", depthBuffer: .enabled) {
                Scene3D(id: "flat") { _ in
                    var mesh = Mesh3D.box(center: [60, 60, 0], size: [80, 80, 4],
                                          color: ColorRGBA(r: 0.65, g: 0, b: 0))
                    for i in mesh.vertices.indices {
                        mesh.vertices[i].isUnlit = true
                        mesh.vertices[i].normal = normal
                    }
                    return mesh
                }
            }
            let engine = SwiftalEngine(root: view, consumer: renderer, viewport: viewport, scale: 1)
            return Raster(try await renderer.renderOffscreen(scene: engine.buildScene())).rgb(60, 60)
        }
        let front = try await pixel([0, 0, 1])
        #expect(front.x > 100 && front.y == 0 && front.z == 0)
        #expect(try await pixel([1, 0, 0]) == front)
    }

    @Test func glassPassPreservesMeshDepth() async throws {
        let renderer = try privateRenderer()
        var scene = await SwiftalEngine(root: Occlusion(wallZ: -200), consumer: renderer,
                                        viewport: Size2D(width: 200, height: 200), scale: 1, clearColor: .black)
            .buildScene()
        let reference = Raster(try await renderer.renderOffscreen(scene: scene))
        let wall = try #require(scene.primitives.firstIndex { $0.kind == .roundedRect })
        scene.primitives[wall].kind = .glassPanel
        scene.primitives[wall].param1 = 1
        scene.primitives[wall].param2 = 6
        let glass = Raster(try await renderer.renderOffscreen(scene: scene))
        #expect(glass.rgb(100, 100) == reference.rgb(100, 100))
        #expect(glass.rgb(50, 100).x > 200)
    }

    @Test func opaqueMeshOccludesRecessedSurface() async throws {
        let renderer = try privateRenderer()
        func render(_ wallZ: Float) async throws -> Raster {
            let engine = SwiftalEngine(root: Occlusion(wallZ: wallZ), consumer: renderer,
                                             viewport: Size2D(width: 200, height: 200), scale: 1, clearColor: .black)
            return Raster(try await renderer.renderOffscreen(scene: engine.buildScene()))
        }
        // Wall 200 pt behind the box: the box hides the wall's middle, the wall shows around it.
        let behind = try await render(-200)
        let center = behind.rgb(100, 100), rim = behind.rgb(50, 100)
        #expect(center.z > center.x + 60, "box (blue) must occlude the recessed wall: \(center)")
        #expect(rim.x > 200 && rim.z < 40, "wall visible beside the box: \(rim)")
        // Wall 100 pt in front of the box: depth-tested surface paints over the box.
        let front = try await render(100)
        let covered = front.rgb(100, 100)
        #expect(covered.x > 200 && covered.z < 40, "nearer surface must cover the box: \(covered)")
    }

    @Test @MainActor func raycastHitTestingAndAccessibilityBounds() async throws {
        let taps = Signal<[String]>([])
        let renderer = try privateRenderer()
        let engine = SwiftalEngine(root: Deck(taps: taps), consumer: renderer,
                                   viewport: Size2D(width: 400, height: 300), scale: 2)
        let scene = await engine.buildScene()
        let spaces = restSpaces(scene)
        let regions = Dictionary(uniqueKeysWithValues: scene.accessibilityNodes.compactMap { node in
            node.identifier.map { ($0, node) }
        })
        let back = try #require(regions["back.card"]), front = try #require(regions["front.card"])

        // AX bounds = bounding box of the projected corners. Front sits on z = 0 (1:1); back shrinks toward the center.
        let frontRect = scene.visibleRect(front.frame, clipRect: front.clipRect, group: front.scrollGroup, spaces: spaces)
        #expect(abs(frontRect.x - 180) < 0.05 && abs(frontRect.y - 120) < 0.05)
        #expect(abs(frontRect.width - 160) < 0.05 && abs(frontRect.height - 120) < 0.05)
        let camera = try #require(scene.viewports3D.first).camera
        let s = camera.distance / (camera.distance + 400)
        let backRect = scene.visibleRect(back.frame, clipRect: back.clipRect, group: back.scrollGroup, spaces: spaces)
        #expect(abs(backRect.x - (200 + (40 - 200) * s)) < 0.05 && abs(backRect.y - (150 + (40 - 150) * s)) < 0.05)
        #expect(abs(backRect.width - 200 * s) < 0.05 && abs(backRect.height - 140 * s) < 0.05)

        // Ray casts: overlap -> nearer layer, back-only area -> back, outside -> nothing.
        func hit(_ x: Float, _ y: Float, _ spaces: [SpaceTransform]) -> UInt64? {
            scene.hitRegion(at: Point2D(x: x, y: y), spaces: spaces)?.nodeID
        }
        let overlap = Point2D(x: 200, y: 140)
        #expect(backRect.contains(overlap) && frontRect.contains(overlap))
        #expect(hit(200, 140, spaces) == front.id)
        #expect(hit(140, 110, spaces) == back.id)
        #expect(hit(20, 20, spaces) == nil)
        // Invisible or non-interactive layers are skipped; a plane behind the camera is never hit nor visible.
        #expect(hit(200, 140, restSpaces(scene, spatial: ["front": Transform3D(opacity: 0)])) == back.id)
        #expect(hit(200, 140, restSpaces(scene, spatial: ["front": Transform3D(interactive: false)])) == back.id)
        let behind = restSpaces(scene, spatial: ["front": Transform3D(translation: SIMD3(0, 0, 900))])
        #expect(hit(300, 200, behind) == nil)
        #expect(scene.visibleRect(front.frame, clipRect: front.clipRect, group: front.scrollGroup, spaces: behind) == .zero)
        // A tilted plane still maps the ray back to the right content point.
        let tilted = restSpaces(scene, spatial: ["front": Transform3D(rotationEuler: SIMD3(0.5, -0.6, 0))])
        let tiltedSpace = tilted[Int(front.scrollGroup)]
        let probe = tiltedSpace.toView(Point2D(x: 230, y: 150))
        let back2D = tiltedSpace.toContent(probe)
        #expect(abs(back2D.x - 230) < 0.01 && abs(back2D.y - 150) < 0.01)
        #expect(hit(probe.x, probe.y, tilted) == front.id)

        // Engine routing uses the same raycast, including runtime overrides (no relayout).
        #expect(engine.handleTap(at: overlap))
        engine.setSpatialTransform(Transform3D(opacity: 0), forLayer: "front")
        #expect(engine.handleTap(at: overlap))
        engine.setSpatialTransform(.identity, forLayer: "front")
        #expect(engine.handleTap(at: Point2D(x: 300, y: 200)))
        #expect(taps.peek() == ["front", "back", "front"])

        // Accessibility: the recessed back stratum collapses to its summary; the front one exposes its content.
        let ids = Set(scene.accessibleNodes(spaces: spaces).compactMap(\.identifier))
        #expect(ids.contains("surface3d.back") && !ids.contains("back.card"))
        #expect(ids.contains("front.card") && !ids.contains("surface3d.front"))
        let summary = try #require(scene.accessibleNodes(spaces: spaces).first { $0.identifier == "surface3d.back" })
        let summaryRect = scene.visibleRect(summary.frame, clipRect: summary.clipRect, group: summary.scrollGroup,
                                            spaces: spaces)
        #expect(abs(summaryRect.width - backRect.width) < 0.05 && abs(summaryRect.height - backRect.height) < 0.05)
        let pushed = restSpaces(scene, spatial: ["front": Transform3D(translation: SIMD3(0, 0, -300))])
        let pushedIDs = Set(scene.accessibleNodes(spaces: pushed).compactMap(\.identifier))
        #expect(pushedIDs.contains("surface3d.front") && !pushedIDs.contains("front.card"))
        let hidden = restSpaces(scene, spatial: ["front": Transform3D(opacity: 0)])
        #expect(!Set(scene.accessibleNodes(spaces: hidden).compactMap(\.identifier)).contains("front.card"))
        #expect(engine.layoutPassCount == 1)
    }

    @Test @MainActor func restPoseMatches2DAndReduceMotionSnaps() async throws {
        let renderer = try privateRenderer()
        let size = Size2D(width: 400, height: 300)
        let flat = SwiftalEngine(root: Card(), consumer: renderer, viewport: size, scale: 2, clearColor: .black)
        let reference = Raster(try await renderer.renderOffscreen(scene: flat.buildScene()))
        let spatial = SwiftalEngine(root: SurfacedCard(), consumer: renderer, viewport: size, scale: 2, clearColor: .black)
        let surfaced = await spatial.buildScene()
        #expect(surfaced.has3D)
        let rest = Raster(try await renderer.renderOffscreen(scene: surfaced))
        let diff = rest.difference(reference, threshold: 24)
        print("[Spatial3DTests] rest-pose parity: \(diff.count) of \(rest.width * rest.height) px differ > 24, mean |d| \(diff.mean)")
        #expect(diff.count <= rest.width * rest.height / 500)
        #expect(diff.mean < 0.5)

        // Reduce Motion: zero-duration flights land immediately, finish their completion and never animate.
        let declared = try #require(spatial.camera(forViewport: "parity"))
        let target = declared.orbited(yaw: 0.4, pitch: 0.1)
        var done = 0
        spatial.playCameraTransition(CameraTransition(viewportID: "parity", from: declared, to: target,
                                                      timeline: GPUTimeline(duration: 0))) { done += 1 }
        let tilt = Transform3D(rotationEuler: SIMD3(0.2, 0, 0))
        spatial.playSpatialTransition(SpatialTransition(id: "card", from: .identity, to: tilt,
                                                        timeline: GPUTimeline(duration: 0))) { done += 1 }
        #expect(spatial.camera(forViewport: "parity") == target && renderer.camera(forViewport: "parity") == target)
        #expect(spatial.spatialTransform(forLayer: "card") == tilt && renderer.spatialTransform(forLayer: "card") == tilt)
        #expect(!renderer.isAnimating)
        let flown = Raster(try await renderer.renderOffscreen(scene: surfaced, cameras: ["parity": target],
                                                        spatialTransforms: ["card": tilt]))
        #expect(flown.difference(reference, threshold: 24).count > rest.width * rest.height / 50)
        for _ in 0..<400 where done < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done == 2)
        #expect(spatial.layoutPassCount == 1)
    }

    @Test func offAxisParallaxPinsFocalPlaneAndShiftsDeepLayers() async throws {
        // 1. Projection: focal plane pixel-locked, deeper points shift by offset * d / (D + d).
        let size = Size2D(width: 400, height: 300)
        let rest = Camera3D.standard2D(viewport: size)
        let offset = SIMD2<Float>(50, -35)
        let camera = rest.withParallax(offset)
        #expect(camera.parallaxOffset == offset && rest.parallaxOffset == .zero && camera != rest)
        let d = camera.distance
        for x in stride(from: Float(-40), through: 440, by: 60) {
            for y in stride(from: Float(-30), through: 330, by: 45) {
                let p = camera.project(SIMD3(x, y, 0), viewport: size)
                #expect(abs(p.x - x) < 1e-3 && abs(p.y - y) < 1e-3, "focal (\(x), \(y)) -> (\(p.x), \(p.y))")
                let deep = camera.project(SIMD3(x, y, -40), viewport: size)
                let flat = rest.project(SIMD3(x, y, -40), viewport: size)
                let shift = SIMD2(deep.x - flat.x, deep.y - flat.y)
                #expect(simd_length(shift) > 2.0)
                let expected = offset * (40 / (d + 40))
                #expect(simd_length(shift - expected) < 1e-2, "z -40 shift \(shift) vs \(expected)")
            }
        }
        // The eye really moves (lighting / ray origin) while the optical axis stays perpendicular to z = 0.
        #expect(simd_length(camera.eyePosition - (rest.position + SIMD3(50, -35, 0))) < 1e-3)
        let ray = camera.unprojectRay(screenPoint: Point2D(x: 123, y: 77), viewport: size)
        let hit = try #require(ray.intersectPlane(z: 0).map { ray.point(at: $0) })
        #expect(abs(hit.x - 123) < 1e-2 && abs(hit.y - 77) < 1e-2)
        #expect(rest.interpolated(to: camera, t: 0.5).parallaxOffset == offset * 0.5)
        let decoded = try JSONDecoder().decode(Camera3D.self, from: JSONEncoder().encode(camera))
        #expect(decoded == camera)
        let legacy = #"{"position":[1,2,3],"target":[1,2,0],"up":[0,-1,0],"fovDegrees":38,"near":1,"far":100,"orthographic":false}"#
        #expect(try JSONDecoder().decode(Camera3D.self, from: Data(legacy.utf8)).parallaxOffset == .zero)
        let legacyLayer = #"{"translation":[0,0,-5],"rotationEuler":[0,0,0],"scale":[1,1,1],"anchor":[0.5,0.5,0],"opacity":1,"interactive":true}"#
        #expect(try JSONDecoder().decode(Transform3D.self, from: Data(legacyLayer.utf8)).depthBrightness == 1)
        #expect(Transform3D().interpolated(to: Transform3D(depthBrightness: 0.5), t: 0.5).depthBrightness == 0.75)

        // 2. Hit-testing / AX bounds follow the head shift: the recessed stratum slides, the focal one stays.
        let deck = await SwiftalEngine(root: Deck(taps: .init([])), consumer: try privateRenderer(),
                                       viewport: size, scale: 1).buildScene()
        let shifted = deck.resolveSpaces(scrollOffset: { _ in .zero }, transform: { $0.declared },
                                         spatial: { _, declared in declared }, camera: { $0.camera.withParallax(offset) })
        let still = restSpaces(deck)
        let nodes = Dictionary(uniqueKeysWithValues: deck.accessibilityNodes.compactMap { n in n.identifier.map { ($0, n) } })
        let back = try #require(nodes["back.card"]), front = try #require(nodes["front.card"])
        func rect(_ n: AccessibilityNode, _ spaces: [SpaceTransform]) -> Rect2D {
            deck.visibleRect(n.frame, clipRect: n.clipRect, group: n.scrollGroup, spaces: spaces)
        }
        #expect(abs(rect(front, shifted).x - rect(front, still).x) < 1e-3 && abs(rect(front, shifted).y - 120) < 1e-3)
        let slide = offset * (400 / (d + 400))
        #expect(abs(rect(back, shifted).x - rect(back, still).x - slide.x) < 0.05)
        #expect(abs(rect(back, shifted).y - rect(back, still).y - slide.y) < 0.05)
        let probe = Point2D(x: rect(back, shifted).minX + 4, y: rect(back, shifted).minY + 4)
        #expect(deck.hitRegion(at: probe, spaces: shifted)?.nodeID == back.id)

        // 3. depthBrightness dims RGB of recessed surfaces and of meshes (alpha / coverage untouched).
        let renderer = try privateRenderer()
        let occlusion = await SwiftalEngine(root: Occlusion(wallZ: -200), consumer: renderer,
                                            viewport: Size2D(width: 200, height: 200), scale: 1, clearColor: .black)
            .buildScene()
        let lit = Raster(try await renderer.renderOffscreen(scene: occlusion))
        let dimmed = Raster(try await renderer.renderOffscreen(scene: occlusion, spatialTransforms: [
            "wall": Transform3D(translation: SIMD3(0, 0, -200), depthBrightness: 0.5),
            "box": Transform3D(depthBrightness: 0.5),
        ]))
        let wallLit = lit.rgb(50, 100).x, wallDim = dimmed.rgb(50, 100).x
        #expect(wallLit > 200 && abs(Float(wallDim) / Float(wallLit) - 0.5) < 0.06, "wall \(wallLit) -> \(wallDim)")
        let boxLit = lit.rgb(100, 100).z, boxDim = dimmed.rgb(100, 100).z
        #expect(boxDim < boxLit && abs(Float(boxDim) / Float(boxLit) - 0.5) < 0.08, "box \(boxLit) -> \(boxDim)")

        // 4. Top-view inner walls: the wall opposite the head motion emerges; the die's facing side wall shows.
        let well = SwiftalMesh.wellAndDieCheck
        #expect(well.wellTriangles == 4 * 2 + 4 + 4 * 2 && well.dieTriangles == 5 * 2 && well.inwardWalls)
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        do {
            let bench = try MetalBackgroundRenderer(context: context)
            let scene = await SwiftalEngine(root: WellAndDie(), consumer: bench, viewport: size, scale: 2, clearColor: .black)
                .buildScene()
            func render(_ dx: Float) async throws -> Raster {
                Raster(try await bench.renderOffscreen(scene: scene, cameras: ["bench": rest.withParallax(SIMD2(dx, 0))]))
            }
            func count(_ r: Raster, _ box: Rect2D, _ match: (SIMD3<Int>) -> Bool) -> Int {
                var n = 0
                for y in Int(box.minY * 2)..<Int(box.maxY * 2) {
                    for x in Int(box.minX * 2)..<Int(box.maxX * 2) where match(r.rgb(x, y)) { n += 1 }
                }
                return n
            }
            let wall: (SIMD3<Int>) -> Bool = { $0.y > 90 && $0.y > $0.z + 30 && $0.y > $0.x + 30 }
            let side: (SIMD3<Int>) -> Bool = { $0.y > 90 && $0.x > 90 }
            // A strip along the left wall only (the top / bottom walls barely change with a horizontal shift).
            let leftHalf = Rect2D(x: WellAndDie.well.minX - 10, y: WellAndDie.well.midY - 30, width: 50, height: 60)
            let right = try await render(50), left = try await render(-50)
            let leftWallRight = count(right, leftHalf, wall), leftWallLeft = count(left, leftHalf, wall)
            #expect(leftWallRight > leftWallLeft * 3 / 2 && leftWallLeft > 0, "left wall \(leftWallLeft) -> \(leftWallRight)")
            let dieBox = Rect2D(x: WellAndDie.die.x - 30, y: WellAndDie.die.y - 30, width: WellAndDie.die.width + 60, height: WellAndDie.die.height + 60)
            let sideLeft = count(left, dieBox, side), sideRight = count(right, dieBox, side)
            #expect(sideLeft > sideRight * 3 / 2 && sideLeft > 0, "die side walls \(sideRight) -> \(sideLeft)")
            let floorCenter = right.rgb(Int(WellAndDie.well.midX * 2), Int(WellAndDie.well.midY * 2))
            #expect(floorCenter.z > 120 && floorCenter.x < 60, "well floor \(floorCenter)")
            let dieTop = right.rgb(Int(WellAndDie.die.midX * 2), Int(WellAndDie.die.midY * 2))
            #expect(dieTop.x > 120 && dieTop.y < 60, "die top \(dieTop)")
            let live = await bench.resourceSnapshot()
            #expect(live.depthTextureBytes > 0 && live.meshBufferBytes > 0)
            await bench.releaseResources(.allRecreatable)
            let empty = await context.resourceSnapshot()
            #expect(empty.depthTextureBytes == 0 && empty.meshBufferBytes == 0 && empty.geometryBufferBytes == 0)
            #expect(empty.intermediateTextureBytes == 0 && empty.atlasBytes == 0 && empty.glyphBufferBytes == 0)
        }
        for _ in 0..<200 {
            if await context.resourceSnapshot().activeRendererCount == 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await context.resourceSnapshot().activeRendererCount == 0)
        #expect(MemoryLayout<SpatialLayerGPU>.stride == 80 && MemoryLayout<MeshUniforms>.stride == 192)
    }
}

/// Geometry checks of the top-view builders (counts and inward-facing walls).
private enum SwiftalMesh {
    static var wellAndDieCheck: (wellTriangles: Int, dieTriangles: Int, inwardWalls: Bool) {
        let rect = Rect2D(x: 0, y: 0, width: 100, height: 60)
        let well = Mesh3D.recessedWell(rect: rect, topZ: -4, depth: 30, wallColor: .white, floorColor: .black, lip: 8)
        let die = Mesh3D.extrudedDie(rect: rect, baseZ: -20, height: 14, topColor: .white, sideColor: .white)
        let center = SIMD2<Float>(50, 30)
        let walls = well.vertices.prefix(16)
        let inward = walls.allSatisfy { v in simd_dot(SIMD2(v.normal.x, v.normal.y), center - SIMD2(v.position.x, v.position.y)) > 0 }
        let (lo, hi) = die.bounds
        let circular = Mesh3D.recessedWell(rect: rect, topZ: 0, depth: 10, wallColor: .white, floorColor: .black,
                                           circular: true, segments: 20)
        return (well.triangleCount, lo.z == -20 && hi.z == -6 && circular.triangleCount == 24 * 3 ? die.triangleCount : -1,
                inward && well.bounds.min.z == -34)
    }
}
