import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import os

/// Texture an image primitive asks for. `check` is 0 when the primitive carries only the id.
struct TextureReference: Hashable {
    let id: UInt32
    let check: UInt16
}

/// The textures that a frame can draw. A value, so a frame reads it without a wait.
struct TextureTable: Sendable {
    struct Entry: @unchecked Sendable {
        let texture: MTLTexture
        let name: String
        let check: UInt16
        let revision: UInt64
    }
    fileprivate(set) var entries = [UInt32: Entry]()

    func textures(for references: Set<TextureReference>) -> [TextureReference: MTLTexture] {
        var result = [TextureReference: MTLTexture](minimumCapacity: references.count)
        for reference in references {
            guard let entry = entries[reference.id], reference.check == 0 || reference.check == entry.check else { continue }
            result[reference] = entry.texture
        }
        return result
    }
}

/// Registry of RGBA textures drawn by `ImageView` / `PrimitiveEmitter.image`.
///
/// Textures are keyed by `TextureKey.name`; a registration whose `revision` is older than the stored one is
/// ignored, so out-of-order asynchronous decodes never replace a newer image. Every renderer using the owning
/// `SwiftalMetalContext` draws a frame when a texture changes.
///
/// `TextureKey.id` is a hash. While one name holds an id, a different name with the same id is refused and
/// logged as a fault, and images that ask for the refused name draw nothing. The fault shows both names in
/// the system log.
@MainActor
public final class SwiftalTextureRegistry {
    private struct Viewer {
        weak var renderer: MetalBackgroundRenderer?
    }

    nonisolated public let device: MTLDevice
    private(set) var table = TextureTable()
    private var viewers = [Viewer]()

    nonisolated public init(device: MTLDevice) {
        self.device = device
    }

    func add(_ renderer: MetalBackgroundRenderer) {
        viewers.removeAll { $0.renderer == nil }
        viewers.append(Viewer(renderer: renderer))
    }

    /// Registers `texture` under `key`. Returns false when a newer revision is already registered or when
    /// another name holds the same `TextureKey.id`.
    @discardableResult
    public func register(_ texture: MTLTexture, for key: TextureKey) -> Bool {
        register(TextureTable.Entry(texture: texture, name: key.name, check: key.check, revision: key.revision), id: key.id)
    }

    /// Uploads `image` as a premultiplied sRGB RGBA8 texture and registers it under `key`.
    @discardableResult
    public func register(_ image: CGImage, for key: TextureKey) throws -> Bool {
        if let current = revision(for: key), current > key.revision { return false }
        return register(try makeTexture(image), for: key)
    }

    /// Like `register(_:for:)`, but uploads outside the main actor. Use it for large images and after a decode in the
    /// background.
    @concurrent @discardableResult
    nonisolated public func upload(_ image: CGImage, for key: TextureKey) async throws -> Bool {
        if let current = await revision(for: key), current > key.revision { return false }
        let entry = TextureTable.Entry(texture: try makeTexture(image), name: key.name, check: key.check, revision: key.revision)
        return await register(entry, id: key.id)
    }

    private func register(_ entry: TextureTable.Entry, id: UInt32) -> Bool {
        if let current = table.entries[id] {
            guard current.name == entry.name else {
                Logger(subsystem: "Swiftal", category: "Metal").fault("""
                    Texture \(entry.name, privacy: .public) refused: \(current.name, privacy: .public) already holds its id \(id). \
                    Rename one of them
                    """)
                return false
            }
            guard current.revision <= entry.revision else { return false }
        }
        table.entries[id] = entry
        tellViewers()
        return true
    }

    /// Removes the texture for `key.name` regardless of revision.
    public func remove(_ key: TextureKey) {
        guard entry(for: key) != nil else { return }
        table.entries[key.id] = nil
        tellViewers()
    }

    private func tellViewers() {
        for viewer in viewers { viewer.renderer?.show(table) }
    }

    public func revision(for key: TextureKey) -> UInt64? { entry(for: key)?.revision }

    public func texture(for key: TextureKey) -> MTLTexture? { entry(for: key)?.texture }

    private func entry(for key: TextureKey) -> TextureTable.Entry? {
        guard let entry = table.entries[key.id], entry.name == key.name else { return nil }
        return entry
    }

    public var count: Int { table.entries.count }

    var byteCount: Int { table.entries.values.reduce(0) { $0 + $1.texture.allocatedSize } }

    nonisolated private func makeTexture(_ image: CGImage) throws -> MTLTexture {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { throw MetalRenderError.invalidDimensions }
        let rowBytes = w * 4
        var bytes = [UInt8](repeating: 0, count: rowBytes * h)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: rowBytes, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: info) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw MetalRenderError.allocation }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h,
                                                            mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { throw MetalRenderError.allocation }
        bytes.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: rowBytes)
        }
        return texture
    }
}
