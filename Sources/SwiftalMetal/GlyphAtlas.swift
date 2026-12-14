import CoreText
import Foundation
import Metal
import SwiftalCore

struct GlyphQuad {
    var frame, clip, color, uv: SIMD4<Float>
}

/// Owned by a single flight slot. CPU writes only after the slot's previous GPU completion.
final class GlyphAtlas {
    private struct Key: Hashable {
        let font: CTFont
        let glyph: CGGlyph
    }
    private struct Entry {
        let offset, uv: SIMD4<Float>
    }
    private enum Packing: Error { case full }

    private(set) var texture: MTLTexture?
    private var entries = [Key: Entry]()
    private var side = 1024
    private var x = 0, y = 0, shelf = 0
    private var scale: CGFloat = 0
    private var quads = [GlyphQuad]()

    private func clear() {
        entries.removeAll(keepingCapacity: true)
        x = 0
        y = 0
        shelf = 0
    }

    func prepare(_ runs: [TextRun], scale: Float, device: MTLDevice) throws -> [GlyphQuad] {
        if self.scale != CGFloat(scale) {
            clear()
            self.scale = CGFloat(scale)
        }
        var retryEmpty = !entries.isEmpty
        while true {
            if texture == nil {
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
                    width: side, height: side, mipmapped: false)
                desc.storageMode = .shared
                desc.usage = .shaderRead
                texture = device.makeTexture(descriptor: desc)
                guard texture != nil else { throw MetalRenderError.allocation }
            }
            quads.removeAll(keepingCapacity: true)
            do {
                for run in runs { try append(run) }
                return quads
            } catch Packing.full {
                // Rebuild the entire batch so no previously emitted UVs become stale.
                clear()
                if !retryEmpty {
                    guard side < 8192 else { throw MetalRenderError.allocation }
                    side *= 2
                    texture = nil
                }
                retryEmpty = false
            }
        }
    }

    private func append(_ run: TextRun) throws {
        let font = CoreTextMeasurer.makeCTFont(run.font)
        let attrs = [kCTFontAttributeName: font] as CFDictionary
        let string = CFAttributedStringCreate(nil, run.text as CFString, attrs)!
        let line = CTLineCreateWithAttributedString(string)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let slack = CGFloat(run.frame.width) - width
        let alignment: CGFloat = switch run.alignment {
        case .leading: 0
        case .center: slack / 2
        case .trailing: slack
        }
        let left = CGFloat(run.frame.x) + alignment
        let baseline = CGFloat(run.frame.midY) + (ascent - descent) / 2
        for shaped in CTLineGetGlyphRuns(line) as! [CTRun] {
            let attributes = CTRunGetAttributes(shaped) as NSDictionary
            let actual = attributes[kCTFontAttributeName] as! CTFont
            let count = CTRunGetGlyphCount(shaped)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(shaped, CFRange(), &glyphs)
            CTRunGetPositions(shaped, CFRange(), &positions)
            for i in glyphs.indices {
                let entry = try rasterize(Key(font: actual, glyph: glyphs[i]))
                guard entry.offset.z > 0 else { continue }
                let px = ((left + positions[i].x) * scale).rounded()
                let py = ((baseline - positions[i].y) * scale).rounded()
                let frame = (entry.offset + SIMD4(Float(px), Float(py), 0, 0)) / Float(scale)
                quads.append(GlyphQuad(frame: frame, clip: run.clipRect.vector,
                    color: run.color.opacity(run.opacity).simd, uv: entry.uv))
            }
        }
    }

    private func rasterize(_ key: Key) throws -> Entry {
        if let hit = entries[key] { return hit }
        var glyph = key.glyph
        let box = CTFontGetBoundingRectsForGlyphs(key.font, .horizontal, &glyph, nil, 1)
        if box.isEmpty { return Entry(offset: .zero, uv: .zero) }
        let left = floor(box.minX * scale) - 1
        let top = ceil(box.maxY * scale) + 1
        let bottom = floor(box.minY * scale) - 1
        let w = Int(ceil(box.maxX * scale) + 1 - left), h = Int(top - bottom)
        if x + w > side {
            x = 0
            y += shelf
            shelf = 0
        }
        guard w <= side, y + h <= side else { throw Packing.full }
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
            let bytes = ctx.data else { throw MetalRenderError.allocation }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setAllowsFontSmoothing(false)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.translateBy(x: -left, y: -bottom)
        ctx.scaleBy(x: scale, y: scale)
        var origin = CGPoint.zero
        CTFontDrawGlyphs(key.font, &glyph, &origin, 1, ctx)
        texture!.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0,
                         withBytes: bytes, bytesPerRow: w)
        let entry = Entry(offset: SIMD4(Float(left), -Float(top), Float(w), Float(h)),
                          uv: SIMD4(Float(x), Float(y), Float(w), Float(h)) / Float(side))
        x += w
        shelf = max(h, shelf)
        entries[key] = entry
        return entry
    }
}
