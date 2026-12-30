#if os(Windows)
import CSwiftalWin32
import Foundation
import SwiftalCore

private typealias V4 = SIMD4<Float>
private typealias V2 = SIMD2<Float>

private extension SWVertex {
    init(_ p: V4, _ color: V4, _ uv: V2 = .zero) {
        self.init(x: p.x, y: p.y, z: p.z, w: p.w, r: color.x, g: color.y,
                  b: color.z, a: color.w, u: uv.x, v: uv.y)
    }
}

// Text layout and rasterization use GDI. Retain only the last two frames'
// bounded masks, so moving or tinting text can reuse the glyph coverage.
final class WindowsTextMasks {
    private struct Key: Hashable {
        let text: String
        let font: FontSpec
        let width, height: Int32
        let alignment: TextAlignment
        let limit: Int?
        let mode: TextTruncationMode
    }

    private var previous = [Key: [UInt8]]()
    private var current = [Key: [UInt8]]()
    private var bytes = 0

    func beginFrame() {
        swap(&previous, &current)
        current.removeAll(keepingCapacity: true)
        bytes = 0
    }

    func mask(for run: TextRun, width: Int32, height: Int32) -> [UInt8] {
        let key = Key(text: run.text, font: run.font, width: width, height: height,
                      alignment: run.alignment, limit: run.lineLimit, mode: run.truncationMode)
        if let hit = current[key] { return hit }
        let count = Int(width * height) * 4
        let mask: [UInt8]
        if let hit = previous[key] {
            mask = hit
        } else {
            var pixels = [UInt8](repeating: 0, count: count)
            _ = WindowsTextMeasurer.shared.layout(run.text, font: run.font, width: Float(width),
                                                  height: Float(height), limit: run.lineLimit,
                                                  alignment: run.alignment, mode: run.truncationMode, mask: &pixels)
            mask = pixels
        }
        if bytes + count <= 8 * 1024 * 1024, current.count < 512, run.text.utf8.count <= 4096 {
            current[key] = mask
            bytes += count
        }
        return mask
    }
}

struct WindowsFrame {
    let textMasks: WindowsTextMasks
    let renderer: UnsafeMutableRawPointer
    let size: Size2D
    let spaces: [SpaceTransform]
    let textures: [UInt32: WindowsTextureStore.Bitmap]

    private func submit(_ vertices: [SWVertex], clip: Rect2D, depth: Bool, lines: Bool = false,
                        mask: UnsafePointer<UInt8>? = nil, width: Int32 = 0, height: Int32 = 0,
                        material: WindowsMaterial? = nil) {
        let r = clip.intersected(with: Rect2D(origin: .zero, size: size))
        guard r.width > 0, r.height > 0, !vertices.isEmpty else { return }
        let x = Int32(floor(r.x)), y = Int32(floor(r.y))
        if let material, !material.bind(to: renderer) { return }
        swDraw(renderer, vertices, Int32(vertices.count), lines ? 1 : 0, depth ? 1 : 0,
               x, y, Int32(ceil(r.maxX)) - x, Int32(ceil(r.maxY)) - y, mask, width, height, material == nil ? 0 : 1)
    }

    func draw(_ scene: RenderScene, _ meshes: [ResolvedMesh3D]) {
        textMasks.beginFrame()
        for placement in meshes {
            let mesh = scene.meshes3D[placement.index].mesh
            let vertices = mesh.vertices.map { vertex -> SWVertex in
                let p = placement.mvp * V4(vertex.position, 1)
                let n = placement.model * V4(vertex.normal, 0)
                let diffuse = max(0, -0.35 * n.x - 0.5 * n.y + 0.78 * n.z)
                let light = (0.38 + 0.62 * diffuse) * (1 - vertex.emissive) + vertex.emissive
                let intensity = light * placement.brightness
                var color = vertex.color * V4(intensity, intensity, intensity, placement.opacity)
                if placement.debugDepth && p.w > 0 {
                    color = V4(repeating: 1 - p.z / p.w)
                    color.w = 1
                }
                return SWVertex(p, color)
            }
            guard mesh.indices.allSatisfy({ Int($0) < vertices.count }) else { continue }
            submit(mesh.indices.map { vertices[Int($0)] }, clip: placement.scissor,
                   depth: placement.depthBuffer != .off)
        }

        // Keep the same z-index and surface boundaries as the DSL emitter.
        typealias Item = (z: Int32, segment: UInt32, kind: Int, index: Int)
        var items = [Item]()
        for (i, p) in scene.primitives.enumerated() { items.append((p.zIndex, p.paintSegment, 0, i)) }
        for (i, t) in scene.textRuns.enumerated() { items.append((t.zIndex, t.paintSegment, 2, i)) }
        for (i, m) in meshes.enumerated() {
            let instance = scene.meshes3D[m.index]
            if !instance.mesh.lines.isEmpty { items.append((instance.zIndex, instance.paintSegment, 1, i)) }
        }
        items.sort { ($0.z, $0.segment, $0.kind) < ($1.z, $1.segment, $1.kind) }
        // Consecutive shapes sharing a clip and depth state can use a single GPU upload.
        var batch = [SWVertex]()
        var clip = Rect2D.zero
        var depth = false
        func flush() {
            guard !batch.isEmpty else { return }
            submit(batch, clip: clip, depth: depth)
            batch.removeAll(keepingCapacity: true)
        }
        for item in items {
            if item.kind != 0 { flush() }
            switch item.kind {
            case 0:
                let p = scene.primitives[item.index]
                let s = space(p.scrollGroup)
                let visible = s.visible(p.frame.intersected(with: p.clipRect))
                guard visible.width > 0, visible.height > 0, p.opacity > 0 else { continue }
                let projected = s.projection != nil
                let scissor = projected ? visible : s.flatVisible(p.clipRect)
                if scissor != clip || projected != depth || batch.count >= 65536 {
                    flush()
                    clip = scissor
                    depth = projected
                }
                if p.kind == .image {
                    flush()
                    if let bitmap = textures[p.streamID] { drawImage(p, bitmap, s, clip) }
                } else {
                    appendShape(p, space: s, to: &batch)
                }
            case 1:
                let m = meshes[item.index]
                let lines = scene.meshes3D[m.index].mesh.lines.map {
                    SWVertex(m.mvp * V4($0.position, 1), $0.color * V4(1, 1, 1, m.opacity))
                }
                submit(lines, clip: m.scissor, depth: m.depthBuffer != .off, lines: true)
            default: drawText(scene.textRuns[item.index])
            }
        }
        flush()
    }

    private func space(_ group: UInt32) -> SpaceTransform {
        Int(group) < spaces.count ? spaces[Int(group)] : .identity
    }

    private func vertex(_ point: V2, _ color: V4, _ space: SpaceTransform, _ uv: V2 = .zero) -> SWVertex {
        let p = space.toFlat(Point2D(x: point.x, y: point.y))
        if let projection = space.projection {
            let b = projection.brightness
            return SWVertex(projection.mvp * V4(p.x, p.y, 0, 1), color * V4(b, b, b, projection.opacity), uv)
        }
        return SWVertex(V4(2 * p.x / size.width - 1, 1 - 2 * p.y / size.height, 0, 1), color, uv)
    }

    private func drawImage(_ p: RenderPrimitive, _ bitmap: WindowsTextureStore.Bitmap,
                           _ s: SpaceTransform, _ clip: Rect2D) {
        let r = p.frame
        let size = V2(r.width, r.height)
        let uvSize = V2(max(p.param2, 1e-6), max(p.param3, 1e-6))
        let source = uvSize * V2(Float(bitmap.width), Float(bitmap.height))
        var extent = size
        let scale = size / source
        switch p.contentMode {
        case .fit: extent = source * min(scale.x, scale.y)
        case .fill: extent = source * max(scale.x, scale.y)
        case .stretch: break
        }
        let center = V2(r.midX, r.midY)
        let color = p.fill.simd * V4(1, 1, 1, p.opacity)
        func corner(_ offset: V2) -> SWVertex {
            let uv = V2(p.param0, p.param1) + uvSize * (offset / extent + V2(repeating: 0.5))
            return vertex(center + offset, color, s, uv)
        }
        let half = V2(min(size.x, extent.x), min(size.y, extent.y)) / 2
        let radius = max(0, min(p.cornerRadius, min(size.x, size.y) / 2))
        var vertices = [SWVertex]()
        if radius == 0 {
            let a = corner(-half), b = corner(V2(half.x, -half.y))
            let c = corner(half), d = corner(V2(-half.x, half.y))
            vertices = [a, b, c, a, c, d]
        } else {
            let middle = corner(.zero)
            var edge = [SWVertex]()
            for i in 0..<4 {
                let sign = V2(i == 0 || i == 3 ? 1 : -1, i < 2 ? 1 : -1)
                for j in 0...8 {
                    let angle = Float(i * 8 + j) * .pi / 16
                    let pos = sign * (size / 2 - V2(repeating: radius)) + V2(cos(angle), sin(angle)) * radius
                    edge.append(corner(V2(max(-half.x, min(half.x, pos.x)), max(-half.y, min(half.y, pos.y)))))
                }
            }
            for i in edge.indices { vertices += [middle, edge[i], edge[(i + 1) % edge.count]] }
        }
        if let material = bitmap.material {
            submit(vertices, clip: clip, depth: s.projection != nil, material: material)
        } else {
            submit(vertices, clip: clip, depth: s.projection != nil, mask: bitmap.pixels,
                   width: bitmap.width, height: bitmap.height)
        }
    }

    private func drawText(_ run: TextRun) {
        let r = run.frame, s = space(run.scrollGroup)
        let clip = s.visible(r.intersected(with: run.clipRect))
        guard clip.width > 0, clip.height > 0, r.width > 0, r.height > 0,
              r.width <= 16384, r.height <= 16384, r.width * r.height <= 8_388_608 else { return }
        let width = Int32(ceil(r.width)), height = Int32(ceil(r.height))
        let mask = textMasks.mask(for: run, width: width, height: height)
        let color = run.color.simd * V4(1, 1, 1, run.opacity)
        let a = vertex(V2(r.x, r.y), color, s), b = vertex(V2(r.maxX, r.y), color, s, V2(1,0))
        let c = vertex(V2(r.maxX, r.maxY), color, s, V2(1,1)), d = vertex(V2(r.x, r.maxY), color, s, V2(0,1))
        submit([a,b,c,a,c,d], clip: clip, depth: s.projection != nil, mask: mask, width: width, height: height)
    }

    private func appendShape(_ p: RenderPrimitive, space s: SpaceTransform, to vertices: inout [SWVertex]) {
        var r = p.frame
        let color = p.fill.simd * V4(1, 1, 1, p.opacity)
        func triangle(_ a: V2, _ b: V2, _ c: V2, _ tint: V4) {
            vertices.append(vertex(a, tint, s))
            vertices.append(vertex(b, tint, s))
            vertices.append(vertex(c, tint, s))
        }
        switch p.kind {
        case .image, .sparklineSlot: return
        case .lineSegment:
            let a = V2(p.param0, p.param1), b = V2(p.param2, p.param3)
            let d = b - a
            let n = V2(-d.y, d.x) * (max(1, p.borderWidth) / (2 * max(0.001, sqrt((d*d).sum()))))
            triangle(a+n, b+n, b-n, color)
            triangle(a+n, b-n, a-n, color)
        case .circle:
            let center = V2(r.midX, r.midY)
            let radius = min(r.width, r.height) / 2
            let inner = p.param0 > 0 ? max(0, radius - p.param0) : 0
            var prev = V2(0, -1)
            for i in 1...64 {
                let angle = Float(i) * Float.pi * p.param1 / 32
                let next = V2(sin(angle), -cos(angle))
                triangle(center + inner*prev, center + radius*prev, center + radius*next, color)
                if inner > 0 { triangle(center + inner*prev, center + radius*next, center + inner*next, color) }
                prev = next
            }
        default:
            if p.kind == .heatBar { r.width *= max(0, min(1, p.param0)) }
            if p.cornerRadius <= 0 && p.borderWidth <= 0 {
                let a = V2(r.x, r.y), c = V2(r.maxX, r.maxY)
                triangle(a, V2(r.maxX, r.y), c, color)
                triangle(a, c, V2(r.x, r.maxY), color)
                return
            }
            let center = V2(r.midX, r.midY)
            let half = V2(r.width, r.height) / 2
            let radius = min(max(0, p.cornerRadius), min(half.x, half.y))
            let border = min(max(0, p.borderWidth), min(half.x, half.y))
            let stroke = p.borderColor.simd * V4(1, 1, 1, p.opacity)
            let steps = radius == 0 || p.kind == .chamferRect ? 1 : 6
            var perimeter = [(V2, V2)]()
            for corner in 0..<4 {
                let sign = V2(corner == 0 || corner == 3 ? 1 : -1, corner < 2 ? 1 : -1)
                for i in 0...steps {
                    let angle = (Float(corner) + Float(i) / Float(steps)) * Float.pi / 2
                    let dir = V2(cos(angle), sin(angle))
                    let outer = center + sign * (half - radius) + dir * radius
                    let inner = center + sign * (half - max(border, radius)) + dir * max(0, radius - border)
                    perimeter.append((outer, inner))
                }
            }
            for i in perimeter.indices {
                let (a, b) = perimeter[i], (c, d) = perimeter[(i+1) % perimeter.count]
                if color.w > 0 { triangle(center, b, d, color) }
                if border > 0 { triangle(a, b, c, stroke); triangle(c, b, d, stroke) }
            }
        }
    }
}
#endif
