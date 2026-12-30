#if os(Windows)
import CSwiftalWin32
import SwiftalCore
import SwiftalDSL

/// A pixel program and its immutable inputs are owned by the client. Device
/// objects stay on the presentation thread and can be rebuilt after device loss.
package final class WindowsPixelProgram: @unchecked Sendable {
    fileprivate let code: UnsafeMutableRawPointer
    package init(source: String) throws {
        var errors = [CChar](repeating: 0, count: 4096)
        guard let blob = source.withCString({ swCompileProgram($0, &errors, 4096) }) else {
            throw CompilationError(message: errors.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
        }
        code = blob
    }
    deinit { swReleaseProgram(code) }
    private struct CompilationError: Error { let message: String }
}

package struct WindowsTexturePlane: Sendable {
    private static let next = OSAllocatedUnfairLock(initialState: UInt64(0))
    fileprivate let token: UInt64
    fileprivate let pixels: [UInt8]
    fileprivate let width, height, channels: Int32

    package init?(_ pixels: [UInt8], width: Int, height: Int, channels: Int) {
        guard [1, 2, 4].contains(channels), (1...16384).contains(width), (1...16384).contains(height),
              pixels.count == width * height * channels else { return nil }
        token = Self.next.withLock { $0 &+= 1; return $0 }
        self.pixels = pixels
        self.width = Int32(width)
        self.height = Int32(height)
        self.channels = Int32(channels)
    }
}

struct WindowsMaterial: Sendable {
    let program: WindowsPixelProgram
    let planes: [WindowsTexturePlane]
    let uniforms: [SIMD4<Float>]

    func bind(to renderer: UnsafeMutableRawPointer) -> Bool {
        for (slot, p) in planes.enumerated() {
            guard swBindPlane(renderer, Int32(slot), p.token, p.pixels, p.width, p.height, p.channels) != 0 else {
                return false
            }
        }
        return uniforms.withUnsafeBytes { bytes in
            swBindProgram(renderer, program.code, Int32(planes.count), bytes.baseAddress, Int32(bytes.count)) != 0
        }
    }
}

/// A scene is built on a worker while the window draws an immutable snapshot.
/// Bytes are top-down, tightly packed BGRA8 with straight alpha.
package final class WindowsTextureStore: Sendable {
    struct Bitmap: Sendable {
        let pixels: [UInt8]
        let width, height: Int32
        let revision: UInt64
        let material: WindowsMaterial?
    }

    struct Snapshot: Sendable {
        var images = [UInt32: Bitmap]()
        var generation: UInt64 = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: Snapshot())
    var snapshot: Snapshot { state.withLock { $0 } }

    @discardableResult
    package func register(_ pixels: [UInt8], width: Int, height: Int, for key: TextureKey) -> Bool {
        guard (1...16384).contains(width), (1...16384).contains(height),
              pixels.count == width * height * 4 else { return false }
        return store(Bitmap(pixels: pixels, width: Int32(width), height: Int32(height),
                            revision: key.revision, material: nil), for: key)
    }

    package func register(_ program: WindowsPixelProgram, planes: [WindowsTexturePlane],
                          uniforms: [SIMD4<Float>], width: Int, height: Int, for key: TextureKey) -> Bool {
        guard (1...16384).contains(width), (1...16384).contains(height),
              (1...16).contains(uniforms.count), planes.count <= 4 else { return false }
        let material = WindowsMaterial(program: program, planes: planes, uniforms: uniforms)
        return store(Bitmap(pixels: [], width: Int32(width), height: Int32(height),
                            revision: key.revision, material: material), for: key)
    }

    private func store(_ image: Bitmap, for key: TextureKey) -> Bool {
        let id = key.id
        return state.withLock {
            if let previous = $0.images[id], previous.revision > key.revision { return false }
            $0.images[id] = image
            $0.generation &+= 1
            return true
        }
    }
}

/// Owns a Win32 window and presents Swiftal scenes through Direct3D 11.
public final class SwiftalWindowsHost {
    public let engine: SwiftalEngine
    package let textures = WindowsTextureStore()
    // Invoked by the native window loop only. A rate above one requests
    // timed frames. A negative result ends the run (e.g. a benchmark).
    package var displayTick: (() -> Int)?
    package var didPresent: ((_ time: Double, _ revision: UInt64, _ presentCount: UInt32,
                              _ refreshCount: UInt32) -> Void)?
    private let textMasks = WindowsTextMasks()
    private var offscreen = false
    private var textureGeneration: UInt64 = 0
    private var readback = [UInt8]()
    private var nextFrame: (([UInt8]) -> Bool)?
    private var pressed: UInt64?
    private var revision: UInt64?
    private var spaces = [SpaceTransform]()
    private var meshes = [ResolvedMesh3D]()

    public init(engine: SwiftalEngine) {
        self.engine = engine
    }

    /// Runs the window message loop on the calling thread until the window closes.
    @MainActor
    public func run(title: String = "Swiftal") throws {
        try present(title: title, singleFrame: false)
    }

    /// Draws one frame in a hidden window and returns top-down, tightly packed BGRA8 pixels.
    @MainActor
    public func renderOffscreen() throws -> [UInt8] {
        defer { readback = [] }
        try present(title: "Swiftal", singleFrame: true)
        return readback
    }

    /// Use one device and fixed-size back buffer for a sequence of snapshots.
    /// Return true after preparing the next scene, false after the final frame.
    @MainActor
    package func renderOffscreen(advance: @escaping ([UInt8]) -> Bool) throws {
        nextFrame = advance
        defer { nextFrame = nil; readback = [] }
        try present(title: "Swiftal", singleFrame: true)
    }

    @MainActor
    private func present(title: String, singleFrame: Bool) throws {
        offscreen = singleFrame
        defer { offscreen = false }
        let size = engine.viewport
        let w = Int32(min(16384, max(1, size.width)))
        let h = Int32(min(16384, max(1, size.height)))
        if singleFrame { readback = [UInt8](repeating: 0, count: Int(w) * Int(h) * 4) }
        if engine.latestScene?.scale != 1 || engine.latestScene?.viewport != size {
            _ = engine.buildSceneSync(scale: 1)
        }
        let success = title.withCString(encodedAs: UTF16.self) {
            swRunWindow($0, w, h, singleFrame ? 1 : 0, Unmanaged.passUnretained(self).toOpaque()) {
                context, renderer, event, x, y, value in
                guard let context, let renderer else { return 0 }
                let host = Unmanaged<SwiftalWindowsHost>.fromOpaque(context).takeUnretainedValue()
                if !host.offscreen && (event == SW_PAINT || event == SW_TICK), let tick = host.displayTick {
                    let hz = tick()
                    if hz < 0 { return -1 }
                    _ = host.handle(renderer, event, x, y, value)
                    return Int32(min(hz, 240))
                }
                repeat {
                    guard host.handle(renderer, event, x, y, value) else { return 0 }
                } while host.offscreen && event == SW_PAINT && host.nextFrame?(host.readback) == true
                return 1
            }
        }
        if success == 0 { throw WindowError.presentationFailed }
    }

    public enum WindowError: Error { case presentationFailed }

    private func handle(_ renderer: UnsafeMutableRawPointer, _ event: SWEvent,
                        _ x: Int32, _ y: Int32, _ value: Int32) -> Bool {
        let point = Point2D(x: Float(x), y: Float(y))
        switch event {
        case SW_PAINT, SW_TICK:
            let size = Size2D(width: point.x, height: point.y)
            if size != engine.viewport { engine.setViewport(size, scale: 1) }
            guard let (scene, currentSpaces, currentMeshes) = engine.windowsFrame() else { return false }
            let snapshot = textures.snapshot
            if event == SW_TICK && scene.revision == revision && textureGeneration == snapshot.generation &&
                currentSpaces == spaces && currentMeshes == meshes { return true }
            let color = scene.clearColor
            guard swBeginFrame(renderer, x, y, color.r, color.g, color.b, color.a) != 0 else {
                revision = nil
                return false
            }
            spaces = currentSpaces
            meshes = currentMeshes
            revision = scene.revision
            textureGeneration = snapshot.generation
            WindowsFrame(textMasks: textMasks, renderer: renderer, size: size,
                         spaces: spaces, textures: snapshot.images).draw(scene, meshes)
            let success = readback.isEmpty || swReadFrame(renderer, &readback, x, y) != 0
            let displayed = swEndFrame(renderer) != 0
            if displayed && !offscreen, let didPresent {
                var count: UInt32 = 0, refreshes: UInt32 = 0
                _ = swDisplayStatistics(renderer, &count, &refreshes)
                didPresent(GPUMotionClock.now(), scene.revision, count, refreshes)
            }
            return success
        case SW_DOWN:
            pressed = engine.hitRegion(at: point)?.nodeID
            _ = engine.handlePointer(PointerEvent(phase: .began, location: point))
        case SW_DRAG:
            _ = engine.handlePointer(PointerEvent(phase: .changed, location: point))
        case SW_UP:
            let captured = engine.handlePointer(PointerEvent(phase: .ended, location: point))
            if !captured, let pressed, engine.hitRegion(at: point)?.nodeID == pressed {
                _ = engine.handleTap(at: point)
            }
            pressed = nil
        case SW_CANCEL:
            pressed = nil
            _ = engine.handlePointer(PointerEvent(phase: .cancelled, location: point))
        case SW_HOVER: _ = engine.handleHover(at: point)
        case SW_LEAVE: _ = engine.handleHover(at: nil)
        case SW_RIGHT: _ = engine.handleRightClick(at: point)
        case SW_WHEEL:
            _ = engine.handleScroll(ScrollEvent(location: point, deltaY: Float(value) / 3, isPrecise: false))
        case SW_KEY:
            switch value {
            case 9, -9: _ = engine.moveFocus(backwards: value < 0)
            case 13, 32: _ = engine.activateFocus()
            case 37, 40: _ = engine.adjustFocus(-1)
            case 38, 39: _ = engine.adjustFocus(1)
            default: break
            }
        default: break
        }
        return true
    }
}
#endif
