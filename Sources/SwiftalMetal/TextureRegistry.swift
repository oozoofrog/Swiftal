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

/// Thread-safe registry of RGBA textures drawn by `ImageView` / `PrimitiveEmitter.image`.
///
/// Textures are keyed by `TextureKey.name`; a registration whose `revision` is older than the stored one is
/// ignored, so out-of-order asynchronous decodes never replace a newer image. Every renderer using the owning
/// `SwiftalMetalContext` wakes when a texture changes. Registration may happen on any thread.
///
/// `TextureKey.id` is a hash. While one name holds an id, a different name with the same id is refused and
/// logged as a fault, and images that ask for the refused name draw nothing. The fault shows both names in
/// the system log.
public final class SwiftalTextureRegistry: @unchecked Sendable {
    private struct Entry {
        var texture: MTLTexture
        let name: String
        let check: UInt16
        var revision: UInt64
    }
    private struct State {
        var entries = [UInt32: Entry]()
        var observers = [UUID: @Sendable () -> Void]()
    }

    public let device: MTLDevice
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init(device: MTLDevice) {
        self.device = device
    }

    /// Registers `texture` under `key`. Returns false when a newer revision is already registered or when
    /// another name holds the same `TextureKey.id`.
    @discardableResult
    public func register(_ texture: MTLTexture, for key: TextureKey) -> Bool {
        let id = key.id
        let entry = Entry(texture: texture, name: key.name, check: key.check, revision: key.revision)
        let (holder, observers): (String?, [@Sendable () -> Void]?) = state.withLockUnchecked { state in
            if let current = state.entries[id] {
                if current.name != key.name { return (current.name, nil) }
                if current.revision > key.revision { return (nil, nil) }
            }
            state.entries[id] = entry
            return (nil, Array(state.observers.values))
        }
        if let holder {
            Logger(subsystem: "Swiftal", category: "Metal").fault("""
                Texture \(key.name, privacy: .public) refused: \(holder, privacy: .public) already holds its id \(id). \
                Rename one of them
                """)
        }
        guard let observers else { return false }
        for wake in observers { wake() }
        return true
    }

    /// Uploads `image` as a premultiplied sRGB RGBA8 texture and registers it under `key`.
    @discardableResult
    public func register(_ image: CGImage, for key: TextureKey) throws -> Bool {
        if let current = revision(for: key), current > key.revision { return false }
        return register(try makeTexture(image), for: key)
    }

    /// Removes the texture for `key.name` regardless of revision.
    public func remove(_ key: TextureKey) {
        let id = key.id
        let observers = state.withLockUnchecked { state -> [@Sendable () -> Void] in
            guard state.entries[id]?.name == key.name else { return [] }
            state.entries[id] = nil
            return Array(state.observers.values)
        }
        for wake in observers { wake() }
    }

    public func revision(for key: TextureKey) -> UInt64? { entry(for: key)?.revision }

    public func texture(for key: TextureKey) -> MTLTexture? { entry(for: key)?.texture }

    private func entry(for key: TextureKey) -> Entry? {
        let id = key.id
        let entry = state.withLockUnchecked { $0.entries[id] }
        return entry?.name == key.name ? entry : nil
    }

    /// Snapshot of the textures for `references`, taken under one lock acquisition per frame.
    func textures(for references: Set<TextureReference>) -> [TextureReference: MTLTexture] {
        guard !references.isEmpty else { return [:] }
        return state.withLockUnchecked { state in
            var result = [TextureReference: MTLTexture](minimumCapacity: references.count)
            for reference in references {
                guard let entry = state.entries[reference.id],
                      reference.check == 0 || reference.check == entry.check else { continue }
                result[reference] = entry.texture
            }
            return result
        }
    }

    public var count: Int { state.withLockUnchecked { $0.entries.count } }

    var byteCount: Int {
        state.withLockUnchecked { $0.entries.values.reduce(0) { $0 + $1.texture.allocatedSize } }
    }

    func addObserver(_ wake: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        state.withLockUnchecked { $0.observers[token] = wake }
        return token
    }

    func removeObserver(_ token: UUID) {
        _ = state.withLockUnchecked { $0.observers.removeValue(forKey: token) }
    }

    private func makeTexture(_ image: CGImage) throws -> MTLTexture {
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
