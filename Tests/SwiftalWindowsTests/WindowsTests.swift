import Swiftal
import Testing

@Suite("Windows Direct3D")
struct WindowsTests {
    @Test func windowsTextLayoutPreservesSourceAndReservesNumericCells() throws {
        let source = "**한글**"
        let stream = GPUNumericStream(initial: "42", maxSlots: 4)
        let engine = SwiftalEngine {
            VStack {
                Text(markdown: source)
                NumericText(stream)
            }
        }
        let scene = engine.buildSceneSync()
        #expect(scene.textRuns.first?.text == source)
        let slot = try #require(scene.numericTextSlots.first)
        let digit = WindowsTextMeasurer.shared.measure("0", font: slot.font)
        #expect(slot.frame.width == digit.width * 4)
        #expect(slot.frame.height == digit.height)
    }

    @Test func particleTextUsesTopDownGlyphMask() throws {
        let points = ParticleCloud(text: "L").points
        let foot = points.filter { $0.x > 0 }
        try #require(!foot.isEmpty)
        #expect(foot.allSatisfy { $0.y > 0 })
        #expect(ParticleCloud(text: " ").points.isEmpty)
        #expect(ParticleCloud(text: "L", spacing: 0).points.isEmpty)
        #expect(ParticleCloud(text: "Swiftal", spacing: 0.001).points.count <= 1024 * 384)
    }

    @Test func diffuseLightKeepsDoublePrecisionForLargeVectors() {
        let light = ParticleAttraction.OrbitLight(ambient: .black, emission: .white)
        let color = light.diffuseColor(at: .zero, normal: [0, 0, 1e30],
                                       source: [0, 0, 1e30], radius: 2e30, strength: 1)
        #expect(abs(color.r - 0.75) < 1e-6)
    }

    @Test func projectionRoundTrip() {
        let size = Size2D(width: 640, height: 360)
        let camera = Camera3D.standard2D(viewport: size).orbited(yaw: 0.35, pitch: -0.2)
        let point = SIMD3<Float>(275, 112, 0)
        let screen = camera.project(point, viewport: size)
        let ray = camera.unprojectRay(screenPoint: Point2D(x: screen.x, y: screen.y), viewport: size)
        let hit = ray.point(at: -ray.origin.z / ray.direction.z)
        #expect(abs(hit.x - point.x) < 0.2)
        #expect(abs(hit.y - point.y) < 0.2)
    }

    @Test func projectedButtonReceivesTap() throws {
        let tapped = Signal(false)
        let engine = SwiftalEngine(viewport: Size2D(width: 240, height: 160)) {
            Viewport3D(id: "view") {
                Surface3D(id: "panel", transform: Transform3D(rotationEuler: SIMD3(0, 0.35, 0))) {
                    Button("Press") { tapped.value = true }
                }
            }
        }
        let scene = engine.buildSceneSync()
        let region = try #require(scene.hitRegions.first)
        let bounds = engine.viewRect(for: region.frame, group: region.scrollGroup)
        #expect(engine.handleTap(at: Point2D(x: bounds.midX, y: bounds.midY)))
        #expect(tapped.value)
    }

    @MainActor @Test func meshDepthAndCameraState() throws {
        let engine = SwiftalEngine(viewport: Size2D(width: 160, height: 120)) {
            Viewport3D(id: "stage", depthBuffer: .enabled) {
                Scene3D(id: "near") { _ in
                    Mesh3D.box(center: SIMD3(80, 60, 15), size: SIMD3(repeating: 24),
                               color: ColorRGBA(hex: 0xFF0000))
                }
                Scene3D(id: "far") { _ in
                    Mesh3D.box(center: SIMD3(80, 60, -25), size: SIMD3(repeating: 40),
                               color: ColorRGBA(hex: 0x00FF00))
                }
            }
        }
        let host = SwiftalWindowsHost(engine: engine)
        let first = try host.renderOffscreen()
        let center = (60 * 160 + 80) * 4
        #expect(first[center + 2] > first[center + 1])
        let count = engine.layoutPassCount
        engine.setSpatialTransform(Transform3D(translation: SIMD3(45, 0, 0)), forLayer: "near")
        let second = try host.renderOffscreen()
        #expect(second[center + 1] > second[center + 2])
        #expect(engine.layoutPassCount == count)
    }

    @MainActor @Test func bitmapRegistrationAndPaintOrder() throws {
        let key = TextureKey("two-colors", revision: 2)
        let engine = SwiftalEngine(viewport: Size2D(width: 160, height: 120), clearColor: .black) {
            Canvas { _, e in
                let frame = Rect2D(x: 0, y: 0, width: 80, height: 80)
                e.image(rect: frame, textureKey: key, contentMode: .fit)
                e.image(rect: Rect2D(x: 80, y: 0, width: 80, height: 80), textureKey: key,
                        uvRect: Rect2D(x: 0.5, y: 0, width: 0.5, height: 1), cornerRadius: 25)
                e.roundedRect(Rect2D(x: 34, y: 34, width: 12, height: 12), fill: .white)
                e.image(rect: Rect2D(x: 0, y: 80, width: 160, height: 40), textureKey: "absent")
            }
        }
        let host = SwiftalWindowsHost(engine: engine)
        let data: [UInt8] = [0, 0, 255, 255, 255, 0, 0, 255]
        #expect(!host.textures.register([], width: 2, height: 1, for: key))
        #expect(!host.textures.register(data, width: Int.max, height: 1, for: key))
        #expect(host.textures.register(data, width: 2, height: 1, for: key))
        #expect(!host.textures.register(data, width: 2, height: 1, for: "two-colors"))
        let pixels = try host.renderOffscreen()
        func rgb(_ x: Int, _ y: Int) -> [UInt8] {
            let p = (y * 160 + x) * 4
            return [pixels[p+2], pixels[p+1], pixels[p]]
        }
        #expect(rgb(5, 7) == [0, 0, 0])
        #expect(rgb(8, 40) == [255, 0, 0])
        #expect(rgb(71, 40) == [0, 0, 255])
        #expect(rgb(40, 40) == [255, 255, 255])
        #expect(rgb(81, 1) == [0, 0, 0])
        #expect(rgb(125, 40) == [0, 0, 255])
        #expect(rgb(70, 100) == [0, 0, 0])
        #expect(host.textures.register([0, 255, 0, 255], width: 1, height: 1, for: key))
        let newer = try host.renderOffscreen()
        #expect(newer[(40 * 160 + 8) * 4 + 1] == 255)
    }

    @MainActor @Test func programmableImageReusesInputsAcrossFrames() throws {
        let source = """
            Texture2D left : register(t0);
            Texture2D right : register(t1);
            SamplerState surface : register(s1);
            cbuffer Settings : register(b1) { float4 weights; };
            float4 psMain(float4 position: SV_POSITION, float4 tint: COLOR,
                          float2 uv: TEXCOORD0) : SV_TARGET {
                return float4(left.Sample(surface,uv).r * weights.x,
                              right.Sample(surface,uv).g * weights.y,0,1) * tint;
            }
            """
        let program = try WindowsPixelProgram(source: source)
        #expect(throws: (any Error).self) { _ = try WindowsPixelProgram(source: "invalid") }
        #expect(WindowsTexturePlane([1], width: 1, height: 1, channels: 3) == nil)
        #expect(WindowsTexturePlane([1], width: Int.max, height: 1, channels: 1) == nil)
        #expect(WindowsTexturePlane([1], width: 1, height: 1, channels: 2) == nil)
        let a = try #require(WindowsTexturePlane([255], width: 1, height: 1, channels: 1))
        let b = try #require(WindowsTexturePlane([0, 255], width: 1, height: 1, channels: 2))
        let key = TextureKey("procedural", revision: 2)
        let engine = SwiftalEngine(viewport: Size2D(width: 80, height: 80), clearColor: .black) {
            Canvas { r, e in
                e.image(rect: r, textureKey: key)
                e.roundedRect(Rect2D(x: 16, y: 16, width: 20, height: 20), fill: .white)
            }
        }
        let host = SwiftalWindowsHost(engine: engine)
        let store = host.textures
        let red: [SIMD4<Float>] = [SIMD4(1, 0, 0, 1)]
        #expect(!store.register(program, planes: [a], uniforms: [], width: 1, height: 1, for: key))
        #expect(!store.register(program, planes: [a,b,a,b,a], uniforms: red, width: 1, height: 1, for: key))
        #expect(store.register(program, planes: [a,b], uniforms: red, width: 1, height: 1, for: key))
        #expect(!store.register(program, planes: [a,b], uniforms: red, width: 1, height: 1, for: "procedural"))
        var result = [[UInt8]]()
        try host.renderOffscreen { pixels in
            let j = (25 * 80 + 25) * 4
            #expect(pixels[j] == 255 && pixels[j+1] == 255 && pixels[j+2] == 255)
            result.append(Array(pixels.prefix(3)))
            guard result.count == 1 else { return false }
            return store.register(program, planes: [a,b], uniforms: [SIMD4(0, 1, 0, 1)],
                                  width: 1, height: 1, for: key)
        }
        #expect(result == [[0, 0, 255], [0, 255, 0]])
    }

    @MainActor @Test func unicodeTextRasterization() throws {
        let engine = SwiftalEngine(viewport: Size2D(width: 256, height: 80), clearColor: .black) {
            Text("Swiftal 한글").foregroundColor(.white).font(FontSpec(size: 22))
        }
        let pixels = try SwiftalWindowsHost(engine: engine).renderOffscreen()
        #expect(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] > 128 })
        let font = FontSpec(size: 18)
        let measurer = WindowsTextMeasurer.shared
        let line = measurer.measure("one two three", font: font)
        let wrapped = measurer.measure("one two three", font: font, maxWidth: line.width / 2)
        #expect(wrapped.height > line.height)
    }
}
