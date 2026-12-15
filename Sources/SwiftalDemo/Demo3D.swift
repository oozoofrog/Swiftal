import AppKit
import Foundation
import Swiftal

// MARK: - Layout constants shared by the scenes, the links and the camera flights

enum Strata {
    struct Layer: Sendable {
        let id: String
        let origin: Point2D
        let z: Float
        let accent: ColorRGBA
        let title: String
        let readout: String
        let load: Float
    }

    static let card = Size2D(width: 400, height: 236)
    static let snapshotViewport = Size2D(width: 960, height: 560)
    /// Back to front: surfaces composite in paint order, so the farthest stratum is declared first.
    static let layers: [Layer] = [
        Layer(id: "stratum.back", origin: Point2D(x: 92, y: 40), z: -440, accent: .magenta,
              title: "STRATUM 03 // NEURAL FABRIC", readout: "ANE 71% · 18.2 TOPS", load: 0.71),
        Layer(id: "stratum.mid", origin: Point2D(x: 262, y: 128), z: -220, accent: .yellow,
              title: "STRATUM 02 // GPU CLUSTER", readout: "GPU 64% · 1.38 GHz", load: 0.64),
        Layer(id: "stratum.front", origin: Point2D(x: 432, y: 216), z: 0, accent: .cyan,
              title: "STRATUM 01 // OPERATOR DECK", readout: "CPU 34% · 8P+4E", load: 0.34),
    ]

    static func center(_ layer: Layer) -> SIMD3<Float> {
        SIMD3(layer.origin.x + card.width * 0.5, layer.origin.y + card.height * 0.5, layer.z)
    }

    /// Corner-to-corner links from stratum `k - 1` into stratum `k` (a wireframe of the deck's depth). They are
    /// declared between the two surfaces, so they paint over the farther one and under the nearer one.
    static func links(into k: Int) -> [Link3D] {
        guard k > 0, k < layers.count else { return [] }
        let a = layers[k - 1], b = layers[k]
        return [(Float(0), Float(0)), (1, 0), (0, 1), (1, 1)].map { u, v in
            Link3D(from: SIMD3(a.origin.x + u * card.width, a.origin.y + v * card.height, a.z),
                   to: SIMD3(b.origin.x + u * card.width, b.origin.y + v * card.height, b.z),
                   color: a.accent.opacity(0.9), width: 1.6, lift: 18)
        }
    }

    /// Camera flown to face `layer` head-on at the standard 1:1 distance.
    static func focusCamera(_ layer: Layer, viewport: Size2D) -> Camera3D {
        var camera = Camera3D.standard2D(viewport: viewport)
        let target = center(layer)
        camera.position = target + SIMD3(0, 0, camera.distance)
        camera.target = target
        return camera
    }

    static func sideCamera(viewport: Size2D) -> Camera3D {
        Camera3D.standard2D(viewport: viewport).orbited(yaw: 0.62, pitch: -0.2)
    }
}

final class Demo3DModel: Sendable {
    let streams: [GPURingStream] = (0..<3).map { _ in GPURingStream(capacity: 64, minValue: 0, maxValue: 100) }

    init() {
        for (k, stream) in streams.enumerated() {
            for i in 0..<64 {
                let t = Float(i) * 0.19 + Float(k) * 1.7
                stream.push(48 + sin(t) * 22 + cos(t * 2.6) * 9)
            }
        }
    }
}

// MARK: - Scene 1: multi-strata Z-depth UI

struct StratumCard: SwiftalView {
    let index: Int
    let layer: Strata.Layer
    let stream: GPURingStream
    let onFocus: @Sendable () -> Void

    var body: some SwiftalView {
        let accent = layer.accent
        ChamferCard(cut: 14, fill: ColorRGBA.surface.opacity(0.92), border: accent, borderWidth: 1.4, glow: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Circle(fill: accent).frame(width: 8, height: 8)
                    Text(layer.title)
                        .font(FontSpec(size: 11, weight: .bold, monospaced: true))
                        .foregroundColor(accent)
                    Spacer()
                    Text(String(format: "Z %+.0f", layer.z))
                        .font(FontSpec(size: 10, weight: .medium, monospaced: true))
                        .foregroundColor(.muted)
                }
                Text(layer.readout)
                    .font(FontSpec(size: 22, weight: .heavy, monospaced: true, monospacedDigits: true))
                    .foregroundColor(.text)
                Sparkline(stream: stream, color: accent, strokeWidth: 2, fillAlpha: 0.24)
                    .frame(height: 50)
                HeatBar(fraction: layer.load, segments: 16, gap: 2, fill: accent, track: .track)
                    .frame(height: 6)
                HStack(alignment: .center, spacing: 10) {
                    Button("FOCUS", action: onFocus)
                        .accessibility(identifier: "focus.\(layer.id)", label: "Focus \(layer.title)")
                    Spacer()
                    Canvas { frame, out in
                        out.effect(GPUEffectDescriptor(kind: .arc, speed: 0.7, seed: UInt32(index + 3)),
                                   in: frame, color: accent, secondary: .white, glow: 4, intensity: 0.9,
                                   staticUnderReduceMotion: true)
                    }
                    .frame(width: 150, height: 26)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(14)
        }
        .frame(width: Strata.card.width, height: Strata.card.height)
    }
}

struct StrataScene: SwiftalView {
    let model: Demo3DModel
    let onFocus: @Sendable (Int) -> Void
    let onOrbit: @Sendable (PointerEvent) -> Void

    var body: some SwiftalView {
        Viewport3D(id: "strata") {
            ZStack(alignment: .topLeading) {
                // Backdrop grid far behind the deck.
                Surface3D(id: "strata.backdrop",
                          transform: Transform3D(translation: SIMD3(0, 0, -720), scale: SIMD3(repeating: 2.1),
                                                 interactive: false)) {
                    Canvas { frame, out in
                        out.effect(GPUEffectDescriptor(kind: .grid, parameters: SIMD4(28, 1, 0, 0), speed: 0.04),
                                   in: frame, color: ColorRGBA.cyan.opacity(0.18))
                    }
                }
                ForEach(0..<Strata.layers.count, id: \.self) { index in
                    let layer = Strata.layers[index]
                    ZStack(alignment: .topLeading) {
                        Links3D(id: "strata.links.\(index)", links: Strata.links(into: index))
                        Surface3D(id: layer.id, transform: Transform3D(translation: SIMD3(0, 0, layer.z)),
                                  accessibilitySummary: "\(layer.title), \(layer.readout)",
                                  onSummaryPress: { onFocus(index) }) {
                            StratumCard(index: index, layer: layer, stream: model.streams[index]) { onFocus(index) }
                                .onTap { onFocus(index) }
                        }
                        .padding(EdgeInsets(top: layer.origin.y, leading: layer.origin.x))
                    }
                }
            }
        }
        .onDrag(onOrbit)
    }
}

// MARK: - Scene 2: opaque meshes + depth-tested translucent plane and additive VFX

struct MeshScene: SwiftalView {
    var body: some SwiftalView {
        ZStack(alignment: .topLeading) {
            viewport
            Text("2-PASS METAL // OPAQUE MESH + DEPTH-TESTED VFX")
                .font(FontSpec(size: 11, weight: .bold, monospaced: true))
                .foregroundColor(.muted)
                .padding(16)
        }
    }

    private var viewport: some SwiftalView {
        Viewport3D(id: "mesh") {
            ZStack(alignment: .topLeading) {
                Scene3D(id: "chassis") { frame in
                    let c = SIMD3(frame.midX, frame.midY + 20, 0)
                    var mesh = Mesh3D.box(center: c, size: SIMD3(360, 110, 150), color: ColorRGBA(hex: 0x1A2040),
                                          topColor: ColorRGBA(hex: 0x2C3A78), emissive: 0.05,
                                          rotationEuler: SIMD3(0, 0.35, 0))
                    mesh.append(.box(center: c + SIMD3(0, -70, 0), size: SIMD3(250, 30, 100),
                                     color: ColorRGBA(hex: 0x35F6FF).opacity(1), emissive: 0.55,
                                     rotationEuler: SIMD3(0, 0.35, 0)))
                    for k in 0..<3 {
                        let x = c.x - 110 + Float(k) * 110
                        mesh.append(.cylinder(center: SIMD3(x, c.y - 100, 20), radius: 18, height: 40, segments: 28,
                                              color: k == 1 ? .magenta : .yellow, emissive: 0.25))
                    }
                    mesh.append(.bezierTube(p0: SIMD3(frame.minX + 40, frame.maxY - 60, 160),
                                            p1: SIMD3(frame.minX + 260, frame.minY - 40, -260),
                                            p2: SIMD3(frame.maxX - 260, frame.maxY + 40, 220),
                                            p3: SIMD3(frame.maxX - 40, frame.minY + 70, -120),
                                            steps: 48, radius: 9, sides: 14, color: .magenta, emissive: 0.6))
                    mesh.append(.polyline([SIMD3(frame.minX + 40, frame.maxY - 60, 160), c + SIMD3(0, 0, 120),
                                           SIMD3(frame.maxX - 40, frame.minY + 70, -120)],
                                          color: .yellow, width: 2))
                    return mesh
                }
                // Translucent glass plane tilted back through the chassis and the tube.
                Surface3D(id: "mesh.plane", transform: Transform3D(translation: SIMD3(0, 40, -10),
                                                                    rotationEuler: SIMD3(1.05, 0, 0),
                                                                    interactive: false)) {
                    GlassPanel(cornerRadius: 18, tint: ColorRGBA.cyan.opacity(0.22), specular: 0.8,
                               border: ColorRGBA.cyan.opacity(0.8)) {
                        Text("DEPTH-TESTED GLASS PLANE")
                            .font(FontSpec(size: 14, weight: .bold, monospaced: true))
                            .foregroundColor(.cyan)
                            .padding(16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .frame(width: 720, height: 420)
                }
                .padding(EdgeInsets(top: 70, leading: 120))
                // Additive VFX floating in front of the chassis: glow over the opaque box, no depth holes.
                Surface3D(id: "mesh.vfx", transform: Transform3D(translation: SIMD3(0, 0, 140), interactive: false)) {
                    Canvas { frame, out in
                        let bolt = Rect2D(x: frame.x, y: frame.y, width: frame.width, height: frame.height * 0.5)
                        out.effect(GPUEffectDescriptor(kind: .arc, parameters: SIMD4(-150, 8, 150, -8), speed: 0.6,
                                                       seed: 7),
                                   in: bolt, color: .cyan, secondary: .magenta, glow: 6, intensity: 1.2,
                                   staticUnderReduceMotion: true)
                        let embers = Rect2D(x: frame.x, y: frame.midY - 20, width: frame.width, height: frame.height * 0.5 + 20)
                        out.effect(GPUEffectDescriptor(kind: .ember, speed: 0.4, seed: 11), in: embers,
                                   color: .amber, secondary: .danger, glow: 2, intensity: 1.1,
                                   staticUnderReduceMotion: true)
                    }
                    .frame(width: 360, height: 180)
                }
                .padding(EdgeInsets(top: 150, leading: 300))
            }
        }
    }
}

// MARK: - Headless snapshots

func render3DSnapshots(to directory: String) throws {
    let model = Demo3DModel()
    let viewport = Strata.snapshotViewport
    let strata = StrataScene(model: model, onFocus: { _ in }, onOrbit: { _ in })
    let shots: [(String, any SwiftalView, [String: Camera3D])] = [
        ("strata_front.png", strata, [:]),
        ("strata_side.png", strata, ["strata": Strata.sideCamera(viewport: viewport)]),
        ("mesh_occlusion.png", MeshScene(),
         ["mesh": Camera3D.standard2D(viewport: viewport).orbited(yaw: 0.32, pitch: -0.16)]),
    ]
    for (name, view, cameras) in shots {
        let result = try renderSnapshot(view, viewport: viewport, cameras: cameras, streams: model.streams)
        let path = URL(fileURLWithPath: directory).appendingPathComponent(name).path
        try savePNG(result.image, to: path)
        print(String(format: "%@: %dx%d px | viewports %d | surfaces %d | meshes %d (%d tris, %d segs) | draw calls %d | GPU %.3f ms",
                     name, result.image.width, result.image.height, result.scene.viewports3D.count,
                     result.scene.spatialLayers.count, result.scene.meshes3D.count,
                     result.scene.meshes3D.reduce(0) { $0 + $1.mesh.triangleCount },
                     result.scene.meshes3D.reduce(0) { $0 + $1.mesh.segmentCount },
                     result.metrics.drawCallCount, result.metrics.gpuMS))
    }
}

private func renderSnapshot(_ view: any SwiftalView, viewport: Size2D, cameras: [String: Camera3D],
                            streams: [GPURingStream]) throws -> (image: CGImage, scene: RenderScene, metrics: RenderMetrics) {
    func open<V: SwiftalView>(_ root: V) throws -> (image: CGImage, scene: RenderScene, metrics: RenderMetrics) {
        try SwiftalSnapshot.render(root: root, viewport: viewport, scale: 2, clearColor: .ground, streams: streams,
                                   cameras: cameras)
    }
    return try open(view)
}

/// Renders a 12-second (360-frame @ 30 fps) 2× Retina 1920×1120 Metal demonstration sequence:
///   0..119:   Multi-Strata 3D orbit (front → right 3D side → left 3D side → center) with live GPU sparklines & arcs
///   120..239: Z-depth focus flights through STRATUM 01 → STRATUM 02 → STRATUM 03 → 3D overview
///   240..359: 2-Pass Opaque 3D Mesh + Depth-Tested Glass & VFX (360° chassis spin + orbit + Depth Buffer X-ray pass)
func render3DVideoFrames(to directory: String) throws {
    let model = Demo3DModel()
    let viewport = Strata.snapshotViewport
    let strata = StrataScene(model: model, onFocus: { _ in }, onOrbit: { _ in })
    let mesh = MeshScene()
    let base = Camera3D.standard2D(viewport: viewport)
    let fFront = Strata.focusCamera(Strata.layers[2], viewport: viewport)
    let fMid   = Strata.focusCamera(Strata.layers[1], viewport: viewport)
    let fBack  = Strata.focusCamera(Strata.layers[0], viewport: viewport)

    func ease(_ u: Float) -> Float {
        let t = max(0, min(1, u))
        return t * t * (3 - 2 * t)
    }

    let totalFrames = 360
    for i in 0..<totalFrames {
        try autoreleasepool {
            let clock = Double(i) / 30.0
            let phase = Float(i) * 0.14
            for (k, stream) in model.streams.enumerated() {
                let t = phase + Float(k) * 1.7
                stream.push(48 + sin(t) * 22 + cos(t * 2.6) * 9)
            }

            let img: CGImage
            if i < 120 {
                // Act 1: Smooth 3D orbit around the 3 Z-strata
                let u = Float(i) / 120.0
                let yaw: Float
                let pitch: Float
                if u < 0.35 {
                    let e = ease(u / 0.35)
                    yaw = 0.68 * e
                    pitch = -0.22 * e
                } else if u < 0.72 {
                    let e = ease((u - 0.35) / 0.37)
                    yaw = 0.68 - 1.18 * e
                    pitch = -0.22 + 0.34 * e
                } else {
                    let e = ease((u - 0.72) / 0.28)
                    yaw = -0.50 * (1 - e)
                    pitch = 0.12 * (1 - e)
                }
                let cam = base.orbited(yaw: yaw, pitch: pitch)
                img = try SwiftalSnapshot.render(
                    root: strata, viewport: viewport, scale: 2, clearColor: .ground,
                    streams: model.streams, animationClock: clock, cameras: ["strata": cam]
                ).image
            } else if i < 240 {
                // Act 2: Smooth Z-depth focus flights through all 3 strata
                let s = i - 120
                let cam: Camera3D
                switch s {
                case 0..<26:
                    cam = base.interpolated(to: fFront, t: ease(Float(s) / 25.0))
                case 26..<36:
                    cam = fFront
                case 36..<62:
                    cam = fFront.interpolated(to: fMid, t: ease(Float(s - 36) / 25.0))
                case 62..<72:
                    cam = fMid
                case 72..<96:
                    cam = fMid.interpolated(to: fBack, t: ease(Float(s - 72) / 23.0))
                default:
                    let overview = Strata.sideCamera(viewport: viewport)
                    cam = fBack.interpolated(to: overview, t: ease(Float(s - 96) / 23.0))
                }
                img = try SwiftalSnapshot.render(
                    root: strata, viewport: viewport, scale: 2, clearColor: .ground,
                    streams: model.streams, animationClock: clock, cameras: ["strata": cam]
                ).image
            } else {
                // Act 3: 2-Pass Metal Opaque 3D Mesh + Depth-Tested Glass & Additive VFX + Depth Buffer X-ray
                let s = i - 240
                let u = Float(s) / 120.0
                let yaw = 0.24 + sin(u * .pi * 2) * 0.42
                let pitch = -0.18 + cos(u * .pi * 2) * 0.12
                let cam = base.orbited(yaw: yaw, pitch: pitch)
                let spin = Transform3D(rotationEuler: SIMD3(0, u * .pi * 2, 0))
                let debugDepth: Set<String> = (s >= 56 && s < 90) ? ["mesh"] : []
                img = try SwiftalSnapshot.render(
                    root: mesh, viewport: viewport, scale: 2, clearColor: .ground,
                    animationClock: clock, cameras: ["mesh": cam],
                    spatialTransforms: ["chassis": spin],
                    debugDepthViewports: debugDepth
                ).image
            }
            let file = String(format: "frame_%04d.png", i)
            let path = URL(fileURLWithPath: directory).appendingPathComponent(file).path
            try savePNG(img, to: path)
        }
    }
    print("Rendered \(totalFrames) 2x Retina 3D Metal frames to \(directory)")
}

// MARK: - Interactive window

/// Main-thread controller for drag-to-orbit, click-to-focus and keyboard toggles. Engine callbacks arrive on
/// the main thread (AppKit event delivery), so every mutation below stays on the main actor.
@MainActor
final class Demo3DController {
    weak var host: SwiftalHostView?
    private var yaw: Float = 0
    private var pitch: Float = 0
    private var orbitBase: Camera3D?
    private var debugDepth = false
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var strataDeclared: Camera3D? {
        host?.engine.latestScene?.viewports3D.first { $0.id == "strata" }?.camera
    }

    private var strataViewport: Size2D {
        host?.engine.latestScene?.viewports3D.first { $0.id == "strata" }?.frame.size ?? Strata.snapshotViewport
    }

    func focus(_ index: Int) {
        guard let host, Strata.layers.indices.contains(index),
              let from = host.camera(forViewport: "strata") else { return }
        let to = Strata.focusCamera(Strata.layers[index], viewport: strataViewport)
        yaw = 0
        pitch = 0
        orbitBase = to
        host.playCameraTransition(CameraTransition(viewportID: "strata", from: from, to: to,
                                                   timeline: GPUTimeline(duration: reduceMotion ? 0 : 0.75,
                                                                         curve: .easeInOut)))
    }

    func orbit(_ event: PointerEvent) {
        guard let host else { return }
        switch event.phase {
        case .began:
            orbitBase = orbitBase ?? strataDeclared
        case .changed:
            yaw = max(-1.1, min(1.1, yaw + event.delta.x * 0.006))
            pitch = max(-0.7, min(0.7, pitch - event.delta.y * 0.006))
            if let base = orbitBase { host.setCamera3D(base.orbited(yaw: yaw, pitch: pitch), forViewport: "strata") }
        default:
            break
        }
    }

    func reset() {
        guard let host, let declared = strataDeclared, let from = host.camera(forViewport: "strata") else { return }
        yaw = 0
        pitch = 0
        orbitBase = declared
        host.playCameraTransition(CameraTransition(viewportID: "strata", from: from, to: declared,
                                                   timeline: GPUTimeline(duration: reduceMotion ? 0 : 0.6,
                                                                         curve: .easeInOut)))
    }

    func toggleDebugDepth() {
        debugDepth.toggle()
        host?.setDebugDepthBuffer(debugDepth, forViewport: "mesh")
    }

    func startChassisSpin() {
        guard !reduceMotion else { return }
        // GPU-timeline flight that repeats forever: zero layout passes, the display link ticks only for it.
        host?.playSpatialTransition(SpatialTransition(
            id: "chassis", from: .identity,
            to: Transform3D(rotationEuler: SIMD3(0, 2 * .pi, 0)),
            timeline: GPUTimeline(duration: 14, repeats: true)))
    }
}

struct Demo3DRoot: SwiftalView {
    let model: Demo3DModel
    let onFocus: @Sendable (Int) -> Void
    let onOrbit: @Sendable (PointerEvent) -> Void

    var body: some SwiftalView {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("SWIFTAL 0.8 // FULL 3D SPATIAL METAL")
                    .font(FontSpec(size: 13, weight: .heavy, monospaced: true))
                    .foregroundColor(.yellow)
                Spacer()
                Text("DRAG = ORBIT · CLICK STRATUM = FOCUS · R = RESET · D = DEPTH DEBUG")
                    .font(FontSpec(size: 10, weight: .medium, monospaced: true))
                    .foregroundColor(.muted)
            }
            .padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            HStack(alignment: .top, spacing: 0) {
                StrataScene(model: model, onFocus: onFocus, onOrbit: onOrbit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                MeshScene()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

@MainActor
func make3DHost(model: Demo3DModel, controller: Demo3DController) throws -> SwiftalHostView {
    let host = try SwiftalHostView(root: Demo3DRoot(
        model: model,
        onFocus: { index in MainActor.assumeIsolated { controller.focus(index) } },
        onOrbit: { event in MainActor.assumeIsolated { controller.orbit(event) } }))
    controller.host = host
    host.onKeyDown = { event in
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "r": controller.reset(); return true
        case "d": controller.toggleDebugDepth(); return true
        default: return false
        }
    }
    host.allowsKeyboardFocus = true
    for stream in model.streams { host.metalView.registerStream(stream) }
    return host
}

// MARK: - Top-view hologram cutaway (`--topview-3d-video`)

/// Cydeck-proportioned top-down cutaway (420 × 680 pt). The camera never tilts (pitch 0): depth reads purely
/// from the off-axis `Camera3D.parallaxOffset`, real inner / side walls and `Transform3D.depthBrightness`.
enum TopView {
    struct Slot: Sendable {
        let title: String
        let value: String
        let detail: String
        let accent: ColorRGBA
        let fraction: Float
    }

    static let viewport = Size2D(width: 420, height: 680)
    /// Wide lens: a short focal distance (≈ 420 pt) turns tens of points of depth into visible parallax.
    static let fovDegrees: Float = 78
    static var camera: Camera3D { .standard2D(viewport: viewport, fovDegrees: fovDegrees) }

    // Depth strata (points; the focal plane is z = 0).
    static let floorZ: Float = -58, fanZ: Float = -38, dieZ: Float = -20, ledZ: Float = -4
    static let dieHeight: Float = 14
    static let recessZ: Float = -170, recessBrightness: Float = 0.62, implantsStartZ: Float = 110

    // Cutaway geometry (viewport points).
    static let chassis = Rect2D(x: 24, y: 136, width: 372, height: 400)
    static let opening = Rect2D(x: 36, y: 148, width: 348, height: 376)
    static let fan = Rect2D(x: 58, y: 172, width: 116, height: 116)
    static let soc = Rect2D(x: 200, y: 174, width: 164, height: 116)
    static let pwr = Rect2D(x: 56, y: 320, width: 120, height: 72)
    static let mem = Rect2D(x: 200, y: 320, width: 74, height: 72)
    static let ssd = Rect2D(x: 290, y: 320, width: 74, height: 72)
    static let ports = Rect2D(x: 64, y: 446, width: 292, height: 28)

    static let internalSlots: [Slot] = [
        Slot(title: "FAN", value: "2140 RPM", detail: "", accent: .cyan, fraction: 0.48),
        Slot(title: "P-CLUSTER", value: "71% 4.1G", detail: "", accent: .amber, fraction: 0.71),
        Slot(title: "GPU", value: "64% 1.4G", detail: "", accent: .magenta, fraction: 0.64),
        Slot(title: "PWR", value: "38.4 W", detail: "", accent: .yellow, fraction: 0.52),
        Slot(title: "MEM", value: "21.7 GB", detail: "", accent: .green, fraction: 0.68),
        Slot(title: "SSD", value: "3.1 GB/s", detail: "", accent: .cyan, fraction: 0.31),
    ]
    static let implantSlots: [Slot] = [
        Slot(title: "OPTIC", value: "98%", detail: "KIROSHI MK.4", accent: .cyan, fraction: 0.98),
        Slot(title: "NEURAL", value: "41%", detail: "LINK v7 BUS", accent: .magenta, fraction: 0.41),
        Slot(title: "REFLEX", value: "12ms", detail: "SANDEVISTAN", accent: .yellow, fraction: 0.77),
        Slot(title: "CYBERDECK", value: "6/8", detail: "RAM SLOTS", accent: .green, fraction: 0.75),
        Slot(title: "ARM", value: "OK", detail: "MANTIS BLADE", accent: .amber, fraction: 0.58),
        Slot(title: "SKIN", value: "88%", detail: "SUBDERMAL", accent: .danger, fraction: 0.88),
    ]

    /// 2 × 3 rows around the cutaway: top row above the chassis, bottom row below it.
    static func internalCard(_ k: Int) -> Rect2D {
        Rect2D(x: 12 + Float(k % 3) * 136, y: k < 3 ? 44 : 548, width: 128, height: 80)
    }

    /// Two columns of three framing the (recessed) cutaway.
    static func implantCard(_ k: Int) -> Rect2D {
        Rect2D(x: k < 3 ? 8 : 320, y: 64 + Float(k % 3) * 188, width: 92, height: 172)
    }

    static func port(_ k: Int) -> SIMD2<Float> {
        SIMD2(ports.x + ports.width * (Float(k) + 0.5) / 5, ports.midY)
    }

    /// Opaque Pass 1 hardware: chassis well, fan shroud well, dies on sockets, port bar riser, heat pipe.
    static var hardware: Mesh3D {
        var mesh = Mesh3D.recessedWell(rect: opening, topZ: ledZ, depth: ledZ - floorZ,
                                       wallColor: ColorRGBA(hex: 0x3A4A78), floorColor: ColorRGBA(hex: 0x0C1A24),
                                       lip: 12, lipColor: ColorRGBA(hex: 0x1B2244))
        // Fan: a shroud plate at z -22 with a circular well down to the rotor plane, on a skirt to the floor.
        mesh.append(.recessedWell(rect: fan, topZ: -22, depth: -22 - fanZ, wallColor: ColorRGBA(hex: 0x4D5C8C),
                                  floorColor: ColorRGBA(hex: 0x070A14), circular: true, segments: 40,
                                  lip: 8, lipColor: ColorRGBA(hex: 0x262F5A)))
        mesh.append(.extrudedDie(rect: grown(fan, 8), baseZ: floorZ, height: floorZ.magnitude - 22,
                                 topColor: .clear, sideColor: ColorRGBA(hex: 0x262F5A), capped: false))
        // Dies on wider sockets (the socket ledge shows around each die).
        let dies: [(Rect2D, ColorRGBA, ColorRGBA, Float)] = [
            (soc, ColorRGBA(hex: 0x2A2440), ColorRGBA(hex: 0xFF8A3D), 0.08),
            (pwr, ColorRGBA(hex: 0x262A1A), ColorRGBA(hex: 0xC9B640), 0.04),
            (mem, ColorRGBA(hex: 0x16302A), ColorRGBA(hex: 0x39FFAA), 0.04),
            (ssd, ColorRGBA(hex: 0x14283A), ColorRGBA(hex: 0x35C8FF), 0.04),
        ]
        for (rect, top, side, emissive) in dies {
            mesh.append(.extrudedDie(rect: grown(rect, 6), baseZ: floorZ, height: (dieZ - dieHeight) - floorZ,
                                     topColor: ColorRGBA(hex: 0x10142A), sideColor: ColorRGBA(hex: 0x1E2448)))
            mesh.append(.extrudedDie(rect: rect, baseZ: dieZ - dieHeight, height: dieHeight, topColor: top,
                                     sideColor: side, emissive: emissive))
        }
        // Port bar: a riser from the floor up to the LED plane.
        mesh.append(.extrudedDie(rect: ports, baseZ: floorZ, height: ledZ - floorZ, topColor: ColorRGBA(hex: 0x141A33),
                                 sideColor: ColorRGBA(hex: 0x39FFAA).opacity(1), emissive: 0.15))
        // Copper heat pipe from the fan shroud under the SoC socket.
        mesh.append(.bezierTube(p0: SIMD3(fan.maxX + 4, fan.midY + 20, -46), p1: SIMD3(soc.minX - 10, soc.maxY + 30, -46),
                                p2: SIMD3(soc.midX, soc.maxY + 22, -44), p3: SIMD3(soc.maxX - 10, soc.maxY + 8, -44),
                                steps: 32, radius: 5, sides: 12, color: ColorRGBA(hex: 0xC8743A), emissive: 0.1))
        return mesh
    }

    /// Glowing thermal rims on the die tops (Pass 2 lines, painted above the die labels).
    static var rims: Mesh3D {
        let rims: [(Rect2D, ColorRGBA)] = [(soc, .amber), (pwr, .yellow), (mem, .green), (ssd, .cyan)]
        var mesh = Mesh3D()
        for (r, color) in rims {
            let z = dieZ + 0.2
            mesh.append(.polyline([SIMD3(r.minX, r.minY, z), SIMD3(r.maxX, r.minY, z), SIMD3(r.maxX, r.maxY, z),
                                   SIMD3(r.minX, r.maxY, z), SIMD3(r.minX, r.minY, z)], color: color, width: 1.6))
        }
        return mesh
    }

    /// Vertical Z-traces from the dies (z -18) up to the focal-plane INTERNAL cards.
    static var internalLinks: [Link3D] {
        func top(_ k: Int) -> SIMD3<Float> { let r = internalCard(k); return SIMD3(r.midX, r.maxY, 0) }
        func bottom(_ k: Int) -> SIMD3<Float> { let r = internalCard(k); return SIMD3(r.midX, r.minY, 0) }
        let rise = dieZ + 2
        return [
            Link3D(from: SIMD3(fan.midX, fan.midY, fanZ + 1), to: top(0), color: .cyan, width: 1.8, lift: 26),
            Link3D(from: SIMD3(soc.minX + 40, soc.midY, rise), to: top(1), color: .amber, width: 1.8, lift: 26),
            Link3D(from: SIMD3(soc.maxX - 30, soc.midY, rise), to: top(2), color: .magenta, width: 1.8, lift: 26),
            Link3D(from: SIMD3(pwr.midX, pwr.midY, rise), to: bottom(3), color: .yellow, width: 1.8, lift: 26),
            Link3D(from: SIMD3(mem.midX, mem.midY, rise), to: bottom(4), color: .green, width: 1.8, lift: 26),
            Link3D(from: SIMD3(ssd.midX, ssd.midY, rise), to: bottom(5), color: .cyan, width: 1.8, lift: 26),
        ]
    }

    /// Z-bus cables from the recessed port bar (top at `ledZ + recessZ` ≈ -174) up to the IMPLANTS cards.
    /// Their layer scales them along Z with the zoom, so they always start on the receding port bar.
    static var busLinks: [Link3D] {
        let portZ = ledZ + recessZ
        func edge(_ k: Int) -> SIMD3<Float> {
            let r = implantCard(k)
            return SIMD3(k < 3 ? r.maxX : r.minX, r.midY, 0)
        }
        let routes: [(Int, Int, ColorRGBA)] = [(0, 0, .cyan), (1, 1, .magenta), (2, 2, .yellow),
                                               (2, 5, .danger), (3, 4, .amber), (4, 3, .green)]
        return routes.map { port, card, color in
            Link3D(from: SIMD3(TopView.port(port), portZ), to: edge(card), color: color, width: 2.2, lift: 60)
        }
    }

    static func grown(_ r: Rect2D, _ d: Float) -> Rect2D {
        Rect2D(x: r.x - d, y: r.y - d, width: r.width + 2 * d, height: r.height + 2 * d)
    }

    // Declared (rest) placements.
    static let implantsRest = Transform3D(translation: SIMD3(0, 0, implantsStartZ), opacity: 0, interactive: false)
    static let busRest = Transform3D(scale: SIMD3(1, 1, 0.001), anchor: SIMD3(0.5, 0.5, 0), opacity: 0, interactive: false)
    static let overdriveRest = Transform3D(translation: SIMD3(0, 0, dieZ + 3), opacity: 0, interactive: false)

    /// One video frame's runtime state: camera head shift and layer placements (no relayout).
    struct Pose {
        var parallax: SIMD2<Float>
        var zoom: Float
        var burst: Float
        var transforms: [String: Transform3D] {
            [
                "internal": Transform3D(translation: SIMD3(0, 0, recessZ * zoom), interactive: zoom < 0.5,
                                        depthBrightness: 1 - (1 - recessBrightness) * zoom),
                "implants": Transform3D(translation: SIMD3(0, 0, implantsStartZ * (1 - zoom)),
                                        opacity: smooth((zoom - 0.1) / 0.6), interactive: zoom > 0.5),
                "implants.bus": Transform3D(scale: SIMD3(1, 1, max(zoom, 0.001)), anchor: SIMD3(0.5, 0.5, 0),
                                            opacity: smooth((zoom - 0.55) / 0.45), interactive: false),
                "overdrive": Transform3D(translation: SIMD3(0, 0, dieZ + 3), opacity: burst, interactive: false),
            ]
        }
    }

    static func smooth(_ x: Float) -> Float {
        let t = max(0, min(1, x))
        return t * t * t * (t * (t * 6 - 15) + 10)
    }

    /// 300 frames @ 30 fps: 0-104 top-view hover sweep, 105-209 INTERNAL → IMPLANTS Z-zoom + sweep,
    /// 210-299 zoom back, overdrive burst, exact rest pose.
    static func pose(frame f: Int) -> Pose {
        let tau = 2 * Float.pi
        if f < 105 {
            let s = Float(f) / 105
            return Pose(parallax: SIMD2(55 * sin(tau * s), 38 * sin(2 * tau * s)), zoom: 0, burst: 0)
        }
        if f < 210 {
            let s = Float(f - 105) / 105
            let zoom = smooth(s / 0.45)
            var parallax = SIMD2<Float>.zero
            if s > 0.45 {
                let u = (s - 0.45) / 0.55
                parallax = SIMD2(55 * sin(tau * u), 32 * sin(2 * tau * u))
            }
            return Pose(parallax: parallax, zoom: zoom, burst: 0)
        }
        let s = Float(f - 210) / 90
        let burst: Float = s > 0.45 && s < 0.85 ? sin(.pi * (s - 0.45) / 0.4) : 0
        return Pose(parallax: .zero, zoom: 1 - smooth(s / 0.5), burst: burst)
    }
}

final class TopViewModel: Sendable {
    let streams: [GPURingStream] = (0..<6).map { _ in GPURingStream(capacity: 48, minValue: 0, maxValue: 100) }

    init() {
        for i in 0..<48 { tick(Float(i)) }
    }

    func tick(_ t: Float) {
        for (k, stream) in streams.enumerated() {
            let p = t * 0.21 + Float(k) * 1.3
            stream.push(50 + sin(p) * 24 + cos(p * 2.7) * 9)
        }
    }
}

private struct TopViewCard: SwiftalView {
    let slot: TopView.Slot
    let stream: GPURingStream
    let size: Size2D
    let sparkHeight: Float

    var body: some SwiftalView {
        ChamferCard(cut: 9, fill: ColorRGBA.surface.opacity(0.94), border: slot.accent, borderWidth: 1.2, glow: 6) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 5) {
                    Circle(fill: slot.accent).frame(width: 6, height: 6)
                    Text(slot.title)
                        .font(FontSpec(size: 9, weight: .bold, monospaced: true))
                        .foregroundColor(slot.accent)
                    Spacer()
                }
                Text(slot.value)
                    .font(FontSpec(size: 16, weight: .heavy, monospaced: true, monospacedDigits: true))
                    .foregroundColor(.text)
                Sparkline(stream: stream, color: slot.accent, strokeWidth: 1.5, fillAlpha: 0.22)
                    .frame(height: sparkHeight)
                HeatBar(fraction: slot.fraction, segments: 10, gap: 2, fill: slot.accent, track: .track)
                    .frame(height: 4)
                Text(slot.detail)
                    .font(FontSpec(size: 8, weight: .medium, monospaced: true))
                    .foregroundColor(.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(8)
        }
        .frame(width: size.width, height: size.height)
    }
}

/// Everything of the INTERNAL stratum. Nested surfaces sit at their hardware depths; the cards are the
/// stratum's own z = 0 content (pixel-locked under parallax while the stratum rests).
private struct InternalStratum: SwiftalView {
    let model: TopViewModel

    var body: some SwiftalView {
        ZStack(alignment: .topLeading) {
            Scene3D(id: "internal.hardware") { _ in TopView.hardware }
            Surface3D(id: "pcb.grid", transform: Transform3D(translation: SIMD3(0, 0, TopView.floorZ + 0.5),
                                                              interactive: false)) {
                Canvas { frame, out in
                    out.effect(GPUEffectDescriptor(kind: .grid, parameters: SIMD4(12, 1, 0, 0), speed: 0),
                               in: frame, color: ColorRGBA.cyan.opacity(0.2))
                    let trace = ColorRGBA.green.opacity(0.45)
                    for k in 0..<6 {
                        let y = frame.y + 130 + Float(k) * 9
                        out.line(from: Point2D(x: frame.x + 150, y: y), to: Point2D(x: frame.x + 330, y: y + 40),
                                 color: trace, width: 1, glow: 2)
                    }
                    out.text("PCB-07 // 8L HDI // TOP-VIEW CUTAWAY",
                             frame: Rect2D(x: frame.x + 10, y: frame.maxY - 22, width: frame.width - 20, height: 14),
                             font: FontSpec(size: 8, weight: .bold, monospaced: true), color: ColorRGBA.cyan.opacity(0.7))
                }
                .frame(width: TopView.opening.width, height: TopView.opening.height)
            }
            .padding(EdgeInsets(top: TopView.opening.y, leading: TopView.opening.x))
            Surface3D(id: "fan.rotor", transform: Transform3D(translation: SIMD3(0, 0, TopView.fanZ + 0.5),
                                                               interactive: false)) {
                Canvas { frame, out in
                    let c = Point2D(x: frame.midX, y: frame.midY)
                    out.circle(frame, fill: ColorRGBA.cyan.opacity(0.35), ringWidth: 1.5)
                    out.rotating(about: c, rotor: GPURotor(rate: 1.6)) { e in
                        for k in 0..<7 {
                            let a = Float(k) / 7 * 2 * .pi
                            let b = a + 0.5
                            e.line(from: Point2D(x: c.x + cos(a) * 12, y: c.y + sin(a) * 12),
                                   to: Point2D(x: c.x + cos(b) * 50, y: c.y + sin(b) * 50),
                                   color: ColorRGBA(hex: 0x7FA6FF), width: 9, glow: 2)
                            e.line(from: Point2D(x: c.x + cos(a) * 12, y: c.y + sin(a) * 12),
                                   to: Point2D(x: c.x + cos(b) * 50, y: c.y + sin(b) * 50),
                                   color: .cyan, width: 1.5, glow: 4)
                        }
                    }
                    out.circle(Rect2D(x: c.x - 13, y: c.y - 13, width: 26, height: 26), fill: ColorRGBA(hex: 0x1B2244))
                    out.circle(Rect2D(x: c.x - 13, y: c.y - 13, width: 26, height: 26), fill: .cyan, ringWidth: 1.5)
                }
                .frame(width: 112, height: 112)
            }
            .padding(EdgeInsets(top: TopView.fan.midY - 56, leading: TopView.fan.midX - 56))
            Surface3D(id: "die.labels", transform: Transform3D(translation: SIMD3(0, 0, TopView.dieZ + 0.5),
                                                                interactive: false)) {
                Canvas { _, out in
                    let soc = TopView.soc
                    let clusters: [(String, Float, Float, ColorRGBA)] = [
                        ("P-CORE", 0, 0.42, .amber), ("E", 0.44, 0.16, .yellow), ("GPU", 0.62, 0.38, .magenta),
                    ]
                    for (name, x, w, color) in clusters {
                        let r = Rect2D(x: soc.x + 8 + (soc.width - 16) * x, y: soc.y + 22,
                                       width: (soc.width - 16) * w, height: soc.height - 30)
                        out.roundedRect(r, fill: color.opacity(0.16), cornerRadius: 2, border: color.opacity(0.8),
                                        borderWidth: 1)
                        out.text(name, frame: Rect2D(x: r.x + 4, y: r.y + 4, width: r.width - 6, height: 12),
                                 font: FontSpec(size: 8, weight: .bold, monospaced: true), color: color)
                    }
                    out.text("M-SoC // 3nm", frame: Rect2D(x: soc.x + 8, y: soc.y + 5, width: 120, height: 12),
                             font: FontSpec(size: 9, weight: .heavy, monospaced: true), color: .text)
                    out.effect(GPUEffectDescriptor(kind: .arc, parameters: SIMD4(-60, 10, 60, -12), speed: 0.8, seed: 5),
                               in: Rect2D(x: soc.x, y: soc.y + 20, width: soc.width, height: soc.height - 20),
                               color: .cyan, secondary: .magenta, glow: 4, intensity: 0.8)
                    out.effect(GPUEffectDescriptor(kind: .ember, parameters: SIMD4(soc.width * 0.5, soc.height * 0.5, 0, 0),
                                                   speed: 0.5, seed: 9),
                               in: TopView.grown(soc, 18), color: .amber, secondary: .danger, glow: 2, intensity: 0.9)
                    for (rect, name, color) in [(TopView.pwr, "PWR // VRM", ColorRGBA.yellow),
                                                (TopView.mem, "MEM", .green), (TopView.ssd, "SSD", .cyan)] {
                        out.text(name, frame: Rect2D(x: rect.x + 6, y: rect.y + 6, width: rect.width - 8, height: 12),
                                 font: FontSpec(size: 9, weight: .heavy, monospaced: true), color: color)
                        for k in 0..<3 {
                            out.roundedRect(Rect2D(x: rect.x + 6, y: rect.y + 26 + Float(k) * 13, width: rect.width - 12,
                                                   height: 8), fill: color.opacity(0.22), cornerRadius: 1)
                        }
                    }
                }
                .frame(width: TopView.viewport.width, height: TopView.viewport.height)
            }
            Surface3D(id: "port.leds", transform: Transform3D(translation: SIMD3(0, 0, TopView.ledZ + 0.5),
                                                               interactive: false)) {
                Canvas { _, out in
                    let colors: [ColorRGBA] = [.cyan, .magenta, .yellow, .amber, .green]
                    for k in 0..<5 {
                        let p = TopView.port(k)
                        out.effect(GPUEffectDescriptor(kind: .pulse, speed: 1.1, phase: Float(k) * 0.2),
                                   in: Rect2D(x: p.x - 16, y: p.y - 11, width: 32, height: 22), color: colors[k].opacity(0.55),
                                   cornerRadius: 6)
                        out.circle(Rect2D(x: p.x - 5, y: p.y - 5, width: 10, height: 10), fill: colors[k])
                    }
                }
                .frame(width: TopView.viewport.width, height: TopView.viewport.height)
            }
            Scene3D(id: "internal.rims") { _ in TopView.rims }
            Links3D(id: "internal.links", links: TopView.internalLinks)
            Surface3D(id: "overdrive", transform: TopView.overdriveRest) {
                Canvas { _, out in
                    let soc = TopView.soc
                    out.effect(GPUEffectDescriptor(kind: .shockwave, speed: 0.9, seed: 3), in: TopView.grown(soc, 60),
                               color: .cyan, secondary: .magenta, glow: 6, intensity: 1.6)
                    out.effect(GPUEffectDescriptor(kind: .arc, parameters: SIMD4(-150, 40, 40, -30), speed: 1.4, seed: 21),
                               in: TopView.grown(soc, 40), color: .white, secondary: .cyan, glow: 7, intensity: 1.8)
                    out.effect(GPUEffectDescriptor(kind: .ember, parameters: SIMD4(soc.width * 0.55, soc.height * 0.55, 0, 0),
                                                   speed: 1.2, seed: 13),
                               in: TopView.grown(soc, 50), color: .amber, secondary: .danger, glow: 3, intensity: 1.8)
                }
                .frame(width: TopView.viewport.width, height: TopView.viewport.height)
            }
            Text("INTERNAL // TOP-VIEW CUTAWAY")
                .font(FontSpec(size: 13, weight: .heavy, monospaced: true))
                .foregroundColor(.yellow)
                .padding(EdgeInsets(top: 14, leading: 14))
            Text("PITCH 0 · Z0 LOCKED")
                .font(FontSpec(size: 9, weight: .medium, monospaced: true))
                .foregroundColor(.muted)
                .padding(EdgeInsets(top: 18, leading: 300))
            ForEach(0..<6, id: \.self) { k in
                TopViewCard(slot: TopView.internalSlots[k], stream: model.streams[k],
                            size: TopView.internalCard(k).size, sparkHeight: 14)
                    .padding(EdgeInsets(top: TopView.internalCard(k).y, leading: TopView.internalCard(k).x))
            }
            Text("Z 0 FOCAL · -4 LED · -20 DIE · -38 FAN · -58 PCB")
                .font(FontSpec(size: 9, weight: .bold, monospaced: true))
                .foregroundColor(ColorRGBA.cyan.opacity(0.8))
                .padding(EdgeInsets(top: 646, leading: 14))
        }
        .frame(width: TopView.viewport.width, height: TopView.viewport.height, alignment: .topLeading)
    }
}

private struct ImplantsStratum: SwiftalView {
    let model: TopViewModel

    var body: some SwiftalView {
        ZStack(alignment: .topLeading) {
            Text("IMPLANTS // NEURAL BUS")
                .font(FontSpec(size: 13, weight: .heavy, monospaced: true))
                .foregroundColor(.magenta)
                .padding(EdgeInsets(top: 14, leading: 14))
            Text("INTERNAL recessed z -170")
                .font(FontSpec(size: 9, weight: .medium, monospaced: true))
                .foregroundColor(.muted)
                .padding(EdgeInsets(top: 18, leading: 254))
            ForEach(0..<6, id: \.self) { k in
                TopViewCard(slot: TopView.implantSlots[k], stream: model.streams[(k + 2) % 6],
                            size: TopView.implantCard(k).size, sparkHeight: 70)
                    .padding(EdgeInsets(top: TopView.implantCard(k).y, leading: TopView.implantCard(k).x))
            }
        }
        .frame(width: TopView.viewport.width, height: TopView.viewport.height, alignment: .topLeading)
    }
}

/// INTERNAL (rest: focal plane) → Z-bus → IMPLANTS (rest: lifted above the glass, invisible). Declared far to near.
struct TopViewCutawayScene: SwiftalView {
    let model: TopViewModel

    var body: some SwiftalView {
        Viewport3D(id: "topview", camera: TopView.camera) {
            ZStack(alignment: .topLeading) {
                Surface3D(id: "internal") { InternalStratum(model: model) }
                Surface3D(id: "implants.bus", transform: TopView.busRest) {
                    Links3D(id: "implants.links", links: TopView.busLinks)
                        .frame(width: TopView.viewport.width, height: TopView.viewport.height)
                }
                Surface3D(id: "implants", transform: TopView.implantsRest) { ImplantsStratum(model: model) }
            }
        }
    }
}

/// Renders the 10 s top-view sequence (300 PNG frames @ 30 fps, 840 × 1360 px) from ONE layout pass: every
/// frame only changes the camera's off-axis head shift and the strata transforms.
func renderTopViewVideo(to directory: String) throws {
    let model = TopViewModel()
    let renderer = try MetalBackgroundRenderer()
    for stream in model.streams { renderer.registerStream(stream) }
    let engine = SwiftalEngine(root: TopViewCutawayScene(model: model), consumer: renderer,
                               viewport: TopView.viewport, scale: 2, clearColor: .ground)
    let scene = engine.buildSceneSync()
    let camera = TopView.camera
    var gpu = [Double]()
    for f in 0..<300 {
        if f % 2 == 0 { model.tick(Float(48 + f / 2)) }
        let pose = TopView.pose(frame: f)
        let image = try renderer.renderOffscreen(scene: scene, streams: model.streams, animationClock: Double(f) / 30,
                                                 cameras: ["topview": camera.withParallax(pose.parallax)],
                                                 spatialTransforms: pose.transforms)
        gpu.append(renderer.metrics.gpuMS)
        let path = URL(fileURLWithPath: directory).appendingPathComponent(String(format: "frame_%04d.png", f)).path
        try savePNG(image, to: path)
    }
    let resources = renderer.resourceSnapshot()
    let sorted = gpu.sorted()
    print(String(format: "topview: 300 frames %dx%d px | layout passes %d | surfaces %d | meshes %d (%d tris, %d segs) | GPU median %.3f ms p95 %.3f ms | depth %d B mesh %d B | precompiled %@",
                 Int(TopView.viewport.width * 2), Int(TopView.viewport.height * 2), engine.layoutPassCount,
                 scene.spatialLayers.count, scene.meshes3D.count,
                 scene.meshes3D.reduce(0) { $0 + $1.mesh.triangleCount }, scene.meshes3D.reduce(0) { $0 + $1.mesh.segmentCount },
                 sorted[sorted.count / 2], sorted[sorted.count * 95 / 100], resources.depthTextureBytes,
                 resources.meshBufferBytes, renderer.context.resourceSnapshot().usedPrecompiledLibrary ? "yes" : "no"))
}
