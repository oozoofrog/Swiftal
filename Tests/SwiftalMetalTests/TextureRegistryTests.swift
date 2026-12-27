import CoreGraphics
import Metal
import SwiftalCore
import SwiftalDSL
import SwiftalMetal
import Testing

@MainActor struct TextureRegistryTests {
    // Known 32-bit FNV-1a collision.
    private let first: TextureKey = "costarring"
    private let second: TextureKey = "liquid"

    @Test func idsAreStableHashesOfTheName() {
        #expect(TextureKey.id(for: "") == 0x811c9dc5)
        #expect(TextureKey.id(for: "foobar") == 0xbf9cf968)
        #expect(TextureKey("a", revision: 1).id == TextureKey("a", revision: 2).id)
        #expect(first.id == second.id)
        #expect(first.check != second.check)
        // Equal keys must share an id, however their letters are composed.
        let composed: TextureKey = "caf\u{e9}", decomposed: TextureKey = "cafe\u{301}"
        #expect(composed == decomposed)
        #expect(composed.id == decomposed.id && composed.check == decomposed.check)
    }

    private func texture(_ red: UInt8, _ blue: UInt8, _ device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1,
                                                                  mipmapped: false)
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [red, 0, blue, 255],
                        bytesPerRow: 4)
        return texture
    }

    private let bounds = Rect2D(width: 8, height: 8)
    private let red: UInt32 = 0xffff0000, blue: UInt32 = 0xff0000ff, black: UInt32 = 0xff000000

    /// BGRA of the left and right halves.
    private func pixels(_ renderer: MetalBackgroundRenderer,
                        _ draw: (inout PrimitiveEmitter) -> Void) async throws -> [UInt32] {
        var out = PrimitiveEmitter(bounds: bounds)
        draw(&out)
        let image = try await renderer.renderOffscreen(scene: RenderScene(viewport: bounds.size, scale: 1,
                                                                    clearColor: .black, primitives: out.primitives))
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        return withExtendedLifetime(data) {
            [1, 6].map { x in
                UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: 4 * image.bytesPerRow + x * 4, as: UInt32.self)
            }
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
    func aSecondNameWithTheSameIdNeverShowsTheFirstImage() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let context = try SwiftalMetalContext(device: device)
        let renderer = try MetalBackgroundRenderer(context: context)
        func both(_ out: inout PrimitiveEmitter) {
            out.image(rect: Rect2D(width: 4, height: 8), textureKey: first)
            out.image(rect: Rect2D(x: 4, width: 4, height: 8), textureKey: second)
        }

        #expect(context.textures.register(try texture(255, 0, device), for: first))
        #expect(try await pixels(renderer, both) == [red, black])
        #expect(!context.textures.register(try texture(0, 255, device), for: TextureKey(second.name, revision: 9)))
        #expect(try await pixels(renderer, both) == [red, black])
        #expect(context.textures.revision(for: second) == nil && context.textures.texture(for: second) == nil)

        // Window glass draws its backdrop through the same lookup.
        #expect(try await pixels(renderer) {
            $0.windowGlass(WindowGlass(strength: 0), in: bounds, cornerRadius: 0,
                           backdrop: WindowBackdrop(key: second, frame: bounds))
        } == [black, black])

        context.textures.remove(second)
        #expect(context.textures.count == 1)
        context.textures.remove(first)
        #expect(context.textures.register(try texture(0, 255, device), for: second))
        #expect(try await pixels(renderer, both) == [black, blue])
    }

    /// The upload runs outside the main actor. An older revision that arrives later changes nothing.
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
    func anUploadedImageReachesOpenRenderers() async throws {
        let context = try SwiftalMetalContext(device: #require(MTLCreateSystemDefaultDevice()))
        let renderer = try MetalBackgroundRenderer(context: context)
        func image(_ color: ColorRGBA) async throws -> CGImage {
            try await renderer.renderOffscreen(scene: RenderScene(viewport: Size2D(width: 4, height: 4), scale: 1, clearColor: color))
        }
        func shown(_ renderer: MetalBackgroundRenderer) async throws -> [UInt32] {
            try await pixels(renderer) { $0.image(rect: bounds, textureKey: first) }
        }
        let white = try await image(.white), next = try await image(ColorRGBA(r: 1, g: 0, b: 0))
        #expect(try await context.textures.upload(white, for: TextureKey(first.name, revision: 2)))
        let before = try await shown(renderer)
        #expect(before == [0xFFFF_FFFF, 0xFFFF_FFFF])
        #expect(try await !context.textures.upload(next, for: TextureKey(first.name, revision: 1)))
        #expect(try await shown(renderer) == before)
        #expect(try await context.textures.upload(next, for: TextureKey(first.name, revision: 3)))
        #expect(try await shown(renderer) == [red, red])
        #expect(try await shown(MetalBackgroundRenderer(context: context)) == [red, red])
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires a Metal device"))
    func streamIDSelectsTheTextureAfterEdits() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let context = try SwiftalMetalContext(device: device)
        let renderer = try MetalBackgroundRenderer(context: context)
        let other: TextureKey = "other"
        #expect(context.textures.register(try texture(255, 0, device), for: first))
        #expect(context.textures.register(try texture(0, 255, device), for: other))

        func edited(_ key: TextureKey, _ edit: (inout RenderPrimitive) -> Void) async throws -> [UInt32] {
            var source = PrimitiveEmitter(bounds: bounds)
            source.image(rect: bounds, textureKey: key)
            var image = source.primitives[0]
            edit(&image)
            return try await pixels(renderer) { $0.emit(image) }
        }
        #expect(try await pixels(renderer) {
            $0.emit(RenderPrimitive(frame: bounds, kind: .image, fill: .white, streamID: first.id))
        } == [red, red])
        #expect(try await edited(first) { $0.streamID = other.id } == [blue, blue])
        #expect(try await edited("missing") { $0.streamID = first.id } == [red, red])

        // Images ignore a gradient, whether it is set or removed again.
        let gradient = LinearGradient(startColor: .white, endColor: .cyan, angleRadians: 1)
        #expect(try await edited(first) { $0.gradient = gradient } == [red, red])
        #expect(try await edited(first) { $0.gradient = gradient; $0.gradient = nil } == [red, red])
        #expect(try await edited(first) { $0.gradient = gradient; $0.gradient = nil; $0.streamID = other.id } == [blue, blue])

        // An edit that leaves the name in place keeps the refusal.
        #expect(try await edited(second) { $0.gradient = nil; $0.streamID = second.id } == [black, black])
    }
}
