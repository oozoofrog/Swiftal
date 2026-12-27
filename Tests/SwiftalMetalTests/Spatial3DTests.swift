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

/// `small`: a view of 3.125 points has a target of 4 pixels at 1x. `thin`: a projection is never thinner than a point.
/// `squashed`, `starting`: the screen turns on.
enum GlassPlace: CaseIterable, Sendable { case flat, zoomed, layer, tilted, small, thin, squashed, starting }

/// A glass panel over colored stripes: on the view, in a group at twice its size, or on a 3D layer.
private struct GlassSample: SwiftalView {
    let place: GlassPlace

    var body: some SwiftalView {
        switch place {
        case .flat: panel
        case .zoomed: TransformGroup(id: "zoom", scale: 2) { panel }
        case .layer, .small, .thin, .squashed, .starting: layer(.identity)
        case .tilted: layer(Transform3D(translation: SIMD3(0, 0, 60), rotationEuler: SIMD3(0.4, 1, 0)))
        }
    }

    private func layer(_ transform: Transform3D) -> some SwiftalView {
        Viewport3D(id: "space") { Surface3D(id: "panel", transform: transform, accessibilitySummary: "Panel") { panel } }
    }

    @ViewBuilder private var panel: some SwiftalView {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 5) {
                for color in [ColorRGBA.white, .cyan, .init(r: 1, g: 0.3, b: 0), .white, .init(r: 0.2, g: 1, b: 0.1)] {
                    RoundedRect(cornerRadius: 0, fill: color).frame(width: 9, height: 70)
                }
            }
            VStack(spacing: 6) {
                for _ in 0..<7 { RoundedRect(cornerRadius: 0, fill: .init(r: 0.1, g: 0, b: 0.4)).frame(width: 7, height: 4) }
            }
            GlassPanel(profile: .macOSRegular, cornerRadius: 8) { Spacer() }.frame(width: 80, height: 70)
        }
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

    /// The levels of the backdrop that a glass does not need keep old content. Whatever they hold, the picture stays the same.
    @Test(arguments: GlassPlace.allCases) @MainActor func glassReadsOnlyTheLevelsDrawnForIt(_ place: GlassPlace) async throws {
        // The thin view is one pixel wide at 1x and 2x and shows a single color.
        for scale: Float in place == .thin ? [3] : [1, 2, 3] {
            let renderer = try privateRenderer()
            let size = switch place {
            case .small: Size2D(width: 3.125, height: 3.125)
            case .thin: Size2D(width: 0.5, height: 64)
            default: Size2D(width: 200, height: 160)
            }
            let engine = SwiftalEngine(root: GlassSample(place: place), consumer: renderer, viewport: size, scale: scale)
            var scene = await engine.buildScene()
            let index = try #require(scene.primitives.firstIndex { $0.kind == .glassPanel })
            let envelope = place == .squashed ? CRTEnvelope(scaleX: 0.2, scaleY: 0.3) : .identity
            let start = CRTTransition(kind: .powerOn, timeline: GPUTimeline(startTime: 0, duration: 1))
            func draw() async throws -> Data {
                Raster(try await renderer.renderOffscreen(scene: scene, crtEnvelope: envelope, transition: place == .starting ? start : nil,
                                                          animationClock: 0.6)).data as Data
            }
            var pictures = Set<Data>()
            func check(_ name: String, _ change: (inout RenderPrimitive) -> Void) async throws {
                change(&scene.primitives[index])
                var seen = Set<Data>()
                for gray in [0.0, 1.0] {
                    _ = try await draw()
                    try await fillBackdrops(renderer.core, gray: gray)
                    let picture = try await draw()
                    seen.insert(picture)
                    pictures.insert(picture)
                }
                #expect(seen.count == 1, "\(name) at \(scale)x")
            }
            for profile in GlassProfile.allCases {
                for appearance in [GlassAppearance.light, .dark] {
                    try await check("\(profile) \(appearance)") {
                        $0.glassProfile = profile
                        $0.glassAppearance = appearance
                    }
                }
            }
            for blur: Float in [0, 0.3, 1.5, 2, 3.4, 10, 26, 64] {
                try await check("window glass, blur \(blur)") {
                    $0.glassProfile = .macOSRegular
                    $0.styleFlags |= RenderPrimitive.windowGlassBit
                    $0.param2 = blur
                }
            }
            #expect(pictures.count > (place == .small || place == .thin ? 1 : 12))
        }
    }

    /// Compares the bounds with the differences of neighbor pixels, which the shader uses, on 600 random layers.
    @Test func pixelsPerPointBoundsEachPixelOfALayer() {
        var seed: UInt64 = 7
        func random(_ range: ClosedRange<Float>) -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + (range.upperBound - range.lowerBound) * Float(seed >> 40) / Float(1 << 24)
        }
        let view = Size2D(width: 60, height: 48)
        var bounded = 0, pixels = 0, wrong = 0
        for round in 0..<600 {
            let distance = random(30...160), steep = round % 3 == 0 ? Float(1.5) : 0.6
            let camera = simd_float4x4(rows: [SIMD4(2 * distance / view.width, 0, 0, 0), SIMD4(0, -2 * distance / view.height, 0, 0),
                                              SIMD4(0, 0, 0, 0), SIMD4(0, 0, -1, distance)])
            let model = Transform3D(translation: SIMD3(random(-20...20), random(-20...20), random(-60...20)),
                                    rotationEuler: SIMD3(random(-steep...steep), random(-steep...steep), random(-3...3)),
                                    scale: SIMD3(repeating: random(0.3...2))).modelMatrix(pivot: .zero)
            let projection = SpaceProjection(viewProjection: camera, model: model, origin: SIMD2(30, 24), viewport: view, opacity: 1,
                                             interactive: true, layerSlot: 1, center: Point2D(x: 30, y: 24))
            let space = SpaceTransform(scale: random(0.5...3), translation: Point2D(x: random(-9...9), y: random(-9...9)),
                                       projection: projection)
            let longest: Float = round % 2 == 0 ? 50 : 2
            let frame = Rect2D(x: random(-20...40), y: random(-20...40), width: random(0.5...longest), height: random(0.5...longest))
            let target = SIMD2(random(0.4...3), random(0.4...3))
            guard let range = space.pixelsPerPoint(in: frame, viewScale: 1, target: target * SIMD2(view.width, view.height)) else { continue }
            let border = 1 / (space.scale * max(projection.minScale, 1e-3))
            let quad = Rect2D(x: frame.x - border, y: frame.y - border, width: frame.width + 2 * border, height: frame.height + 2 * border)
            bounded += 1
            func point(_ x: Int, _ y: Int) -> SIMD2<Float>? {
                projection.unproject(view: Point2D(x: (Float(x) + 0.5) / target.x, y: (Float(y) + 0.5) / target.y))
                    .map { SIMD2($0.flat.x - space.translation.x, $0.flat.y - space.translation.y) / space.scale }
            }
            for y in 0..<Int(view.height * target.y) {
                for x in 0..<Int(view.width * target.x) {
                    guard let here = point(x, y), quad.contains(Point2D(x: here.x, y: here.y)) else { continue }
                    pixels += 1
                    for side in [-1, 1] {
                        for row in [-1, 1] {
                            // A GPU takes the differences of four pixels in the row and the column of any of them.
                            guard let across = point(x + side, y), let down = point(x, y + row), let last = point(x + side, y + row)
                            else { wrong += 1; continue }
                            for dx in [simd_distance(here, across), simd_distance(down, last)] {
                                for dy in [simd_distance(here, down), simd_distance(across, last)] {
                                    let size = 1 / max(dx, dy)
                                    if size < range.lowerBound * 0.999 || size > range.upperBound * 1.001 { wrong += 1 }
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(wrong == 0)
        #expect(bounded > 200 && pixels > 20_000, "\(bounded) layers, \(pixels) pixels")
        // A Float near 600,000 has steps of a 16th of a point.
        let front = SpaceProjection(viewProjection: matrix_identity_float4x4, model: matrix_identity_float4x4, origin: .zero, viewport: view,
                                    opacity: 1, interactive: true, layerSlot: 1, center: .zero)
        func range(at x: Float) -> ClosedRange<Float>? {
            SpaceTransform(translation: Point2D(x: -x, y: 0), projection: front)
                .pixelsPerPoint(in: Rect2D(x: x, y: 0, width: 2, height: 2), viewScale: 1, target: SIMD2(view.width, view.height))
        }
        #expect(range(at: 600) != nil && range(at: 600_000) == nil)
    }

    /// Dark macOS glass at 2x reads the levels 3 to 5, and level 2 is on the way. A layer that faces the camera needs no other ones.
    @Test(arguments: [GlassPlace.flat, .layer]) @MainActor func glassDrawsFewLevels(_ place: GlassPlace) async throws {
        let renderer = try privateRenderer()
        let engine = SwiftalEngine(root: GlassSample(place: place), consumer: renderer,
                                   viewport: Size2D(width: 200, height: 160), scale: 2)
        var scene = await engine.buildScene()
        let index = try #require(scene.primitives.firstIndex { $0.kind == .glassPanel })
        var draws = [Int]()
        for profile in [nil, GlassProfile.macOSRegular] {
            scene.primitives[index].glassProfile = profile
            scene.primitives[index].glassAppearance = .dark
            scene.primitives[index].param2 = 2
            renderer.submit(scene: scene)
            draws.append(try await renderer.measureSubmittedFrame().drawCallCount)
        }
        #expect(draws[1] - draws[0] == 4)
    }

    /// A small panel reads parts of the levels. With whole levels the picture is the same.
    @Test func partsOfLevelsGiveTheSamePicture() async throws {
        func panel(_ frame: Rect2D, window blur: Float? = nil, lens: Float = 0) -> RenderPrimitive {
            var panel = RenderPrimitive(frame: frame, kind: .glassPanel, cornerRadius: min(4, frame.height / 4), param0: 1)
            panel.glassProfile = .macOSRegular
            panel.glassAppearance = .dark
            if let blur {
                panel.styleFlags |= RenderPrimitive.windowGlassBit
                (panel.param2, panel.param3) = (blur, lens)
            }
            return panel
        }
        func scene(_ width: Float, _ height: Float, scale: Float = 1, step: Float = 9, _ panels: RenderPrimitive...) -> RenderScene {
            let boxes = stride(from: 0, to: width * height / (step * step), by: 1).map { i in
                RenderPrimitive(frame: Rect2D(x: i.truncatingRemainder(dividingBy: (width / step).rounded(.up)) * step,
                                              y: (i / (width / step).rounded(.up)).rounded(.down) * step, width: 0.8 * step, height: 0.6 * step),
                                kind: .roundedRect, fill: ColorRGBA(r: Float(Int(i) % 3) / 2, g: Float(Int(i) % 5) / 4, b: Float(Int(i) % 7) / 6))
            }
            return RenderScene(viewport: Size2D(width: width, height: height), scale: scale, clearColor: .black, primitives: boxes + panels)
        }
        @discardableResult
        func check(_ name: String, _ scene: RenderScene, usesPatch: Bool, envelope: CRTEnvelope = .identity, transition: CRTTransition? = nil,
                   effect: CRTScreenEffect = .off, pointer: Point2D? = nil) async throws -> Raster {
            var pictures = [Raster](), patches = [Bool]()
            for allowed in [true, false] {
                let renderer = try privateRenderer()
                await allowPatches(renderer.core, allowed)
                pictures.append(Raster(try await renderer.renderOffscreen(scene: scene, crtEnvelope: envelope, screenEffect: effect,
                                                                          transition: transition, animationClock: 0.6,
                                                                          glassPointer: pointer, glassPressed: pointer != nil)))
                patches.append(await copies(renderer.core).contains("patch"))
            }
            #expect(patches == [usesPatch, false], "\(name)")
            #expect(pictures[0].difference(pictures[1], threshold: 2).count == 0, "\(name)")
            return pictures[0]
        }
        let small = panel(Rect2D(x: 90, y: 70, width: 44, height: 18))
        try await check("flat", scene(300, 280, small), usesPatch: true)
        // `quarter` and the part of level 2 are the same 3 by 3 pixels.
        try await check("tiny picture", scene(15, 15, step: 3, panel(Rect2D(width: 0.6, height: 0.6), window: 3.45)), usesPatch: true)
        // The border of a pixel around the panel is 32 pixels wide on the screen.
        var wide = panel(Rect2D(x: 199, y: 140, width: 2, height: 20), window: 2)
        wide.scrollGroup = 2
        var layer = scene(400, 300, wide)
        layer.viewports3D = [Viewport3DInfo(id: "space", groupId: 1, frame: Rect2D(width: 400, height: 300))]
        layer.spatialLayers = [SpatialLayerInfo(id: "layer", viewportID: "space", groupId: 2, frame: Rect2D(x: 190, y: 100, width: 20, height: 100),
                                                declared: Transform3D(scale: SIMD3(32, 1, 1)), parentGroup: 1)]
        try await check("a layer 32 times as wide", layer, usesPatch: true)
        // The view of a projection is never narrower than a point.
        var narrow = panel(Rect2D(x: 0.375, y: 1, width: 0.125, height: 0.25), window: 0.03125)
        narrow.scrollGroup = 1
        var view = scene(0.5, 4, scale: 128, step: 0.03, narrow)
        view.viewports3D = [Viewport3DInfo(id: "space", groupId: 1, frame: Rect2D(width: 1, height: 4))]
        try await check("a view narrower than a point", view, usesPatch: true)
        // For the lens this panel is a pixel wide.
        var thin = panel(Rect2D(x: 512.375, y: 496, width: 0.125, height: 32), window: 2, lens: 32)
        thin.glassProfile = .macOSClear
        try await check("a panel thinner than a pixel", scene(1024, 1024, thin), usesPatch: true, pointer: Point2D(x: 466.5, y: 512.5))
        // No pixel shows this panel.
        try await check("far away", scene(300, 280, panel(Rect2D(x: 1e20, y: -1e20, width: 44, height: 18))), usesPatch: true)
        // The shader changes the size of the picture.
        try await check("squashed", scene(300, 280, small), usesPatch: false, envelope: CRTEnvelope(scaleX: 0.6, scaleY: 0.5))
        for kind in [CRTTransitionKind.powerOn, .powerOff] {
            try await check("\(kind)", scene(300, 280, small), usesPatch: false,
                            transition: CRTTransition(kind: kind, timeline: GPUTimeline(startTime: 0, duration: 1)))
        }
        // The effect draws the last picture, also when a glass panel is the last one before it.
        let effect = CRTScreenEffect(curvature: 0.035, chromaticAberration: 0, bloom: 0)
        let curved = try await check("effect", scene(300, 280, small), usesPatch: true, effect: effect)
        let plain = Raster(try await privateRenderer().renderOffscreen(scene: scene(300, 280), screenEffect: effect))
        #expect((160..<280).allSatisfy { y in (0..<300).allSatisfy { x in curved.rgb(x, y) == plain.rgb(x, y) } })
    }

    /// The view can have another size than its target while a window changes its size.
    @Test func aPartFollowsTheSizeOfTheTarget() throws {
        var panel = RenderPrimitive(frame: Rect2D(x: 40, y: 30, width: 20, height: 10), kind: .glassPanel, param0: 1)
        panel.glassProfile = .iOSClear
        let blur = try #require(GlassBlur(panel)), view = Size2D(width: 100, height: 100)
        func part(_ width: Int, _ height: Int) throws -> Rect2D {
            try #require(blur.part(of: SIMD2(width, height), in: .identity, viewport: view, pixelsPerPoint: 1...1, viewScale: 1))
        }
        let same = try part(100, 100), other = try part(400, 200)
        // The same reach, around a panel that is 4 times as wide and 2 times as high. The border of a point grows with it.
        let reach = 39 - same.x
        #expect(abs(other.x - (4 * 39 - reach)) < 0.01 && abs(other.width - (4 * 22 + 2 * reach)) < 0.01)
        #expect(abs(other.y - (2 * 29 - reach)) < 0.01 && abs(other.height - (2 * 12 + 2 * reach)) < 0.01)
    }

    @Test func aMeshIsClippedInATargetWithOtherProportions() {
        func scissor(_ rect: Rect2D, _ width: Int, _ height: Int, squash: SIMD2<Float> = SIMD2(1, 1)) -> [Int]? {
            MTLScissorRect(rect, of: Size2D(width: 100, height: 100), squash: squash, in: SIMD2(width, height)).map { [$0.x, $0.y, $0.width, $0.height] }
        }
        let lower = Rect2D(x: 0, y: 50, width: 100, height: 50)
        #expect(scissor(lower, 200, 200) == [0, 100, 200, 100])
        #expect(scissor(lower, 400, 200) == [0, 100, 400, 100])
        #expect(scissor(lower, 200, 400) == [0, 200, 200, 200])
        #expect(scissor(lower, 400, 200, squash: SIMD2(0.5, -0.5)) == [100, 100, 200, 50])
        #expect(scissor(Rect2D(x: -10, y: -10, width: 20.1, height: 20.1), 100, 100) == [0, 0, 11, 11])
        #expect(scissor(Rect2D(x: 100, y: 0, width: 50, height: 50), 400, 200) == nil)
    }

    /// A frame keeps only the copies that its own panels read.
    @Test func copiesOfAnotherKindAreReleased() async throws {
        let renderer = try privateRenderer()
        func panel(_ width: Float, _ height: Float) -> RenderPrimitive {
            var panel = RenderPrimitive(frame: Rect2D(x: 9, y: 9, width: width, height: height), kind: .glassPanel, param0: 1)
            panel.glassProfile = .macOSRegular
            return panel
        }
        let small = panel(40, 20), large = panel(280, 260)
        var clear = small
        clear.styleFlags |= RenderPrimitive.windowGlassBit
        var soft = clear
        soft.param2 = 2
        let ground = RenderPrimitive(frame: Rect2D(width: 30, height: 30), kind: .roundedRect, fill: .cyan)
        for (panels, expected) in [([small], ["patch", "quarter"]), ([large], ["levels"]), ([large, small], ["levels", "patch", "quarter"]),
                                   ([small], ["patch", "quarter"]), ([soft], ["patch"]), ([clear], []), ([large], ["levels"]), ([], [])] as [([RenderPrimitive], Set<String>)] {
            let scene = RenderScene(viewport: Size2D(width: 300, height: 280), scale: 1, clearColor: .black, primitives: [ground] + panels)
            _ = try await renderer.renderOffscreen(scene: scene)
            #expect(await copies(renderer.core) == expected)
        }
        // Large glass fills each slot. The frames after it all use one.
        func render(_ panels: [RenderPrimitive], effect: CRTScreenEffect = CRTScreenEffect(curvature: 0.035)) async throws {
            let scene = RenderScene(viewport: Size2D(width: 300, height: 280), scale: 1, clearColor: .black, primitives: [ground] + panels)
            _ = try await renderer.renderOffscreen(scene: scene, screenEffect: effect)
        }
        for (panels, expected) in [([small], ["patch", "quarter"]), ([], [])] as [([RenderPrimitive], Set<String>)] {
            for count in 1...3 {
                try await render([large, small])
                #expect(await turnSlots(renderer.core) == count)
            }
            try await render(panels)
            #expect(await copies(renderer.core) == expected)
        }
        #expect(await hasBackdrop(renderer.core) == false)
        // The GPU still reads two of the slots. They let go too, because no other frame has to follow.
        for _ in 1...3 {
            try await render([large, small])
            _ = await turnSlots(renderer.core)
        }
        #expect(await hasBackdrop(renderer.core))
        let busy = await takeSlots(renderer.core)
        // Without an effect the last panel goes straight to the screen, and nothing reads the picture again.
        try await render([small], effect: .off)
        #expect(await copies(renderer.core) == ["patch", "quarter"])
        #expect(await hasBackdrop(renderer.core) == false)
        await give(back: busy, to: renderer.core)
    }

    /// Behind the first item there is only the clear color. Glass there needs no copy of the picture and no texture for it.
    @Test func glassThatIsTheFirstItemReadsOnePixel() async throws {
        func panel(_ profile: GlassProfile, dark: Bool = false, window: Bool = false, group: UInt32 = 0,
                   _ frame: Rect2D = Rect2D(x: 9, y: 9, width: 200, height: 160)) -> RenderPrimitive {
            var panel = RenderPrimitive(frame: frame, kind: .glassPanel, cornerRadius: 12, param0: 1)
            panel.glassProfile = profile
            panel.glassAppearance = dark ? .dark : .light
            panel.glassGroup = group
            if window {
                panel.styleFlags |= RenderPrimitive.windowGlassBit
                (panel.param2, panel.param3) = (6, 1)
            }
            return panel
        }
        let box = RenderPrimitive(frame: Rect2D(x: 40, y: 30, width: 60, height: 50), kind: .roundedRect, fill: .cyan)
        // Without a pixel of its own, but the glass after it is no longer the first item.
        let nothing = RenderPrimitive(frame: Rect2D(width: 4, height: 4), kind: .roundedRect)
        let view = Size2D(width: 220, height: 180)
        let half = ColorRGBA(r: 0.31, g: 0.62, b: 0.93, a: 0.47)
        func check(_ name: String, _ items: [RenderPrimitive], color: ColorRGBA = half, in space: Bool = false, copies expected: Set<String> = [],
                   texture: Bool = false, effect: CRTScreenEffect = .off, envelope: CRTEnvelope = .identity, transition: CRTTransition? = nil) async throws {
            var pictures = [Raster]()
            for items in [items, [nothing] + items] {
                let renderer = try privateRenderer(), isFirst = pictures.isEmpty
                var scene = RenderScene(viewport: view, scale: 2, clearColor: color, primitives: items)
                if space {
                    scene.viewports3D = [Viewport3DInfo(id: "space", groupId: 1, frame: Rect2D(origin: .zero, size: view), depthBuffer: .automatic)]
                    scene.spatialLayers = [SpatialLayerInfo(id: "layer", viewportID: "space", groupId: 2, frame: Rect2D(origin: .zero, size: view),
                                                            declared: Transform3D(rotationEuler: SIMD3(0.2, 0.4, 0)), parentGroup: 1)]
                    for index in scene.primitives.indices { scene.primitives[index].scrollGroup = 2 }
                }
                pictures.append(Raster(try await renderer.renderOffscreen(scene: scene, crtEnvelope: envelope, screenEffect: effect, transition: transition,
                                                                          animationClock: 0.6, glassPointer: Point2D(x: 60, y: 50), glassPressed: true)))
                if isFirst {
                    #expect(await copies(renderer.core) == expected, "\(name)")
                    #expect(await hasPicture(renderer.core) == texture, "\(name)")
                } else {
                    #expect(await hasPicture(renderer.core), "\(name)")
                }
            }
            #expect(pictures[0].difference(pictures[1], threshold: 0).count == 0, "\(name)")
        }
        for profile in [GlassProfile.macOSRegular, .macOSClear, .iOSRegular, .iOSClear] {
            for dark in [false, true] { try await check("\(profile) \(dark)", [panel(profile, dark: dark), box]) }
        }
        for color in [ColorRGBA.clear, .black, ColorRGBA(r: 2, g: -1, b: 0.5)] { try await check("\(color)", [panel(.macOSRegular)], color: color) }
        try await check("window", [panel(.macOSRegular, window: true), box])
        try await check("merged", [panel(.macOSRegular, group: 3, Rect2D(x: 9, y: 9, width: 90, height: 60)),
                                   panel(.macOSRegular, group: 3, Rect2D(x: 104, y: 9, width: 90, height: 60)), box])
        try await check("in a layer", [panel(.macOSRegular), box], in: true)
        try await check("squashed", [panel(.macOSRegular), box], envelope: CRTEnvelope(scaleX: 0.6, scaleY: 0.5))
        // The second panel reads the first one, and the effect reads the whole picture.
        try await check("two panels", [panel(.macOSRegular), box, panel(.macOSClear, Rect2D(x: 14, y: 12, width: 180, height: 150))],
                        copies: ["levels"], texture: true)
        try await check("effect", [panel(.macOSRegular), box], texture: true, effect: CRTScreenEffect(curvature: 0.035, chromaticAberration: 0, bloom: 0))
        // The transition draws the clear color as an item of its own.
        try await check("power on", [panel(.macOSRegular), box], copies: ["levels"], texture: true,
                        transition: CRTTransition(kind: .powerOn, timeline: GPUTimeline(startTime: 0, duration: 1)))
    }

    private func hasPicture(_ core: isolated RenderCore) -> Bool { core.frames.contains { $0.intermediate != nil } }

    /// Leaves one free slot.
    private func takeSlots(_ core: isolated RenderCore) -> ArraySlice<Int> {
        defer { core.free = [core.free[0]] }
        return core.free.dropFirst()
    }

    private func give(back slots: ArraySlice<Int>, to core: isolated RenderCore) { core.free += slots }

    private func hasBackdrop(_ core: isolated RenderCore) -> Bool { core.frames.contains { $0.backdrop != nil } }

    /// The next frame takes another slot. Returns the number of slots with levels.
    private func turnSlots(_ core: isolated RenderCore) -> Int {
        core.free.insert(core.free.removeLast(), at: 0)
        return core.frames.count { $0.glassLevels != nil }
    }

    private func allowPatches(_ core: isolated RenderCore, _ allowed: Bool) { for frame in core.frames { frame.allowsPatches = allowed } }

    private func copies(_ core: isolated RenderCore) -> Set<String> {
        core.frames.reduce(into: []) { names, frame in
            if frame.glassLevels != nil { names.insert("levels") }
            if frame.glassPatch != nil { names.insert("patch") }
            if frame.glassQuarter != nil { names.insert("quarter") }
        }
    }

    private func fillBackdrops(_ core: isolated RenderCore, gray: Double) throws {
        var passes = core.frames.compactMap(\.glassLevels).flatMap(\.passes).map(\.pass)
        for patch in core.frames.flatMap({ [$0.glassPatch, $0.glassQuarter].compactMap { $0 } }) {
            passes.append(MTLRenderPassDescriptor())
            passes.last?.colorAttachments[0].texture = patch
            passes.last?.colorAttachments[0].storeAction = .store
        }
        let command = try #require(core.context.device.makeCommandQueue()?.makeCommandBuffer())
        for original in passes {
            let pass = try #require(original.copy() as? MTLRenderPassDescriptor)
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(gray, gray, gray, gray)
            try #require(command.makeRenderCommandEncoder(descriptor: pass)).endEncoding()
        }
        command.commit()
        command.waitUntilCompleted()
        #expect(command.status == .completed)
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
        // The low bits of an unknown space can look like a known one.
        #expect(scene.spaceChain(front.scrollGroup).contains(UInt16(front.scrollGroup)) && scene.spaceChain(0x10000 + front.scrollGroup).isEmpty)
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
