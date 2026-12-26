import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import SwiftalDSL
import SwiftalMetal
import Testing

@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
@MainActor struct TouchSurfaceTests {
    @Test @MainActor func completedFramesReplaceTheTextureDuringTwoFingerCapture() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let context = try SwiftalMetalContext(device: device)
        let renderer = try MetalBackgroundRenderer(context: context)
        let queue = try #require(device.makeCommandQueue())
        let key: TextureKey = "dynamic-surface"
        let contacts = Signal<[TouchEvent]>([])
        let canvas = Canvas { rect, out in
            out.image(rect: rect, textureKey: key)
        }.onTouches { events in contacts.value = events }
        let engine = SwiftalEngine(root: canvas, viewport: .init(width: 80, height: 60), scale: 1)
        let scene = await engine.buildScene()
        let passes = engine.layoutPassCount

        func frame(_ color: MTLClearColor) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                       width: 160, height: 120, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            let texture = try #require(device.makeTexture(descriptor: descriptor))
            let pass = MTLRenderPassDescriptor()
            let attachment = pass.colorAttachments[0]!
            attachment.texture = texture
            attachment.loadAction = .clear
            attachment.clearColor = color
            attachment.storeAction = .store
            let command = try #require(queue.makeCommandBuffer())
            let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            return texture
        }

        func center() async throws -> UInt32 {
            let image = try await renderer.renderOffscreen(scene: scene)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            return withExtendedLifetime(data) {
                UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: 30 * image.bytesPerRow + 40 * 4, as: UInt32.self)
            }
        }

        let red = try frame(MTLClearColorMake(1, 0, 0, 1))
        #expect(context.textures.register(red, for: key))
        #expect(try await center() == 0xffff0000)
        engine.handleTouches([.init(id: 1, phase: .began, location: .init(x: 10, y: 20), timestamp: 1),
                              .init(id: 2, phase: .began, location: .init(x: 60, y: 30), timestamp: 1)])
        #expect(contacts.value.map(\.id) == [1, 2])
        let blue = try frame(MTLClearColorMake(0, 0, 1, 1))
        #expect(context.textures.register(blue, for: TextureKey(key.name, revision: 1)))
        #expect(!context.textures.register(red, for: key))
        #expect(try await center() == 0xff0000ff)
        engine.handleTouches([.init(id: 2, phase: .changed, location: .init(x: 65, y: 35), timestamp: 2)])
        #expect(contacts.value.map(\.id) == [2])
        #expect(contacts.value.first?.nodeSize == .init(width: 80, height: 60))
        #expect(contacts.value.first?.delta == .init(x: 5, y: 5))
        #expect(engine.layoutPassCount == passes)
    }
}

extension TouchSurfaceTests {
    @Test @MainActor func crtTouchTracksScrollAndScaleDuringCapture() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalBackgroundRenderer(context: SwiftalMetalContext(device: device))
        let events = Signal<[TouchEvent]>([])
        let surface = ScrollView(.vertical, id: "scroll") {
            TransformGroup(id: "zoom", scale: 2) {
                Canvas { _, _ in }.onTouches { events.value = $0 }
            }.frame(width: 200, height: 400)
        }.frame(width: 200, height: 200)
        let engine = SwiftalEngine(root: surface, consumer: renderer, viewport: .init(width: 200, height: 200))
        _ = await engine.buildScene()
        renderer.setScreenEffect(.init(curvature: 0.04))
        engine.setScrollOffset(.init(x: 0, y: 30), forRegion: "scroll")
        func finger(_ id: UInt64, _ phase: PointerPhase, _ x: Float) -> TouchEvent {
            let scene = renderer.scenePoint(fromDisplay: .init(x: x, y: 100))
            return .init(id: id, phase: phase, location: scene, timestamp: 1)
        }
        #expect(engine.handleTouches([finger(1, .began, 50), finger(2, .began, 150)]) == [1, 2])
        #expect(events.value.map(\.localLocation.x) == [24.75, 75.25])
        #expect(events.value.map(\.localLocation.y) == [65, 65])
        engine.handleTouches([finger(2, .ended, 150)])
        engine.setScrollOffset(.init(x: 0, y: 50), forRegion: "scroll")
        engine.handleTouches([finger(1, .changed, 150)])
        #expect(events.value.first?.localLocation == .init(x: 75.25, y: 75))
        #expect(events.value.first?.delta.x == 101)
    }
}
