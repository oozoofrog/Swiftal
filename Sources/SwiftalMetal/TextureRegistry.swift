import CoreGraphics
import Foundation
import Metal
import SwiftalCore
import os

/// Thread-safe registry of RGBA textures drawn by `ImageView` / `PrimitiveEmitter.image`.
///
/// Textures are keyed by `TextureKey.name`; a registration whose `revision` is older than the stored one is
/// ignored, so out-of-order asynchronous decodes never replace a newer image. Every renderer using the owning
/// `SwiftalMetalContext` wakes when a texture changes. Registration may happen on any thread.
public final class SwiftalTextureRegistry: @unchecked Sendable {
    private struct Entry {
        var texture: MTLTexture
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

    /// Registers `texture` under `key`. Returns false when a newer revision is already registered.
    @discardableResult
    public func register(_ texture: MTLTexture, for key: TextureKey) -> Bool {
        let id = key.id
        let observers: [@Sendable () -> Void]? = state.withLockUnchecked { state in
            if let current = state.entries[id], current.revision > key.revision { return nil }
            state.entries[id] = Entry(texture: texture, revision: key.revision)
            return Array(state.observers.values)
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
        let observers = state.withLockUnchecked { state -> [@Sendable () -> Void] in
            state.entries.removeValue(forKey: key.id) == nil ? [] : Array(state.observers.values)
        }
        for wake in observers { wake() }
    }

    public func revision(for key: TextureKey) -> UInt64? {
        let id = key.id
        return state.withLockUnchecked { $0.entries[id]?.revision }
    }

    public func texture(for key: TextureKey) -> MTLTexture? { texture(id: key.id) }

    func texture(id: UInt32) -> MTLTexture? {
        state.withLockUnchecked { $0.entries[id]?.texture }
    }

    /// Snapshot of the textures for `ids`, taken under one lock acquisition per frame.
    func textures(for ids: Set<UInt32>) -> [UInt32: MTLTexture] {
        guard !ids.isEmpty else { return [:] }
        return state.withLockUnchecked { state in
            var result = [UInt32: MTLTexture](minimumCapacity: ids.count)
            for id in ids { result[id] = state.entries[id]?.texture }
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
