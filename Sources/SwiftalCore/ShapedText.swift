import CoreGraphics
import CoreText

/// The glyphs of a text at the places that Core Text gave them. The layout pass shapes a text to learn its size, and the
/// renderer draws the same glyphs. Nothing changes them, and fonts are immutable. A short text takes one block of memory.
package struct ShapedText: @unchecked Sendable {
    package struct Line {
        package let width: CGFloat
        /// Distance from the middle of the text.
        package let baseline: CGFloat
        /// Number of glyphs up to the end of this line.
        package let end: Int
    }

    package struct Glyph {
        package let x, y: CGFloat
        package let glyph: CGGlyph
        package let face: UInt32
    }

    package struct Face {
        package let font: CTFont
        package let hasColor: Bool
    }

    /// The first line and the first face have their own place, because most texts have no other.
    private struct Header {
        let glyphCount: Int
        let line: Line, otherLines: [Line]
        let face: Face?, otherFaces: [Face]
        let minWidth, maxWidth: Float
    }

    private let storage: ManagedBuffer<Header, Glyph>

    /// `rows` hold for every frame from `minWidth` to `maxWidth`.
    package init(_ rows: [TextCaches.Row], height: Float, minWidth: Float, maxWidth: Float) {
        var lines = [Line](), faces = [Face]()
        let glyphCount = rows.reduce(0) { $0 + CTLineGetGlyphCount($1.line) }
        storage = withUnsafeTemporaryAllocation(of: Glyph.self, capacity: glyphCount) { glyphs in
            var end = 0
            for row in rows {
                // Plain CF calls: the bridges to Swift arrays and dictionaries cost more than the rest of this loop.
                let runs = CTLineGetGlyphRuns(row.line)
                for index in 0..<CFArrayGetCount(runs) {
                    let run = Unmanaged<CTRun>.fromOpaque(CFArrayGetValueAtIndex(runs, index)!).takeUnretainedValue()
                    let count = CTRunGetGlyphCount(run)
                    guard count > 0 else { continue }
                    let key = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()
                    let font = Unmanaged<CTFont>.fromOpaque(CFDictionaryGetValue(CTRunGetAttributes(run), key)!)
                        .takeUnretainedValue()
                    let face: Int
                    if let known = faces.lastIndex(where: { $0.font === font }) {
                        face = known
                    } else {
                        face = faces.count
                        faces.append(Face(font: font, hasColor: CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)))
                    }
                    withUnsafeTemporaryAllocation(of: CGGlyph.self, capacity: count) { ids in
                        withUnsafeTemporaryAllocation(of: CGPoint.self, capacity: count) { positions in
                            CTRunGetGlyphs(run, CFRange(), ids.baseAddress!)
                            CTRunGetPositions(run, CFRange(), positions.baseAddress!)
                            for i in 0..<count {
                                glyphs.initializeElement(at: end + i, to: Glyph(x: positions[i].x, y: positions[i].y,
                                                                               glyph: ids[i], face: UInt32(face)))
                            }
                        }
                    }
                    end += count
                }
                lines.append(Line(width: row.width, baseline: row.baseline - CGFloat(height) / 2, end: end))
            }
            let header = Header(glyphCount: end, line: lines[0], otherLines: Array(lines.dropFirst()),
                                face: faces.first, otherFaces: Array(faces.dropFirst()), minWidth: minWidth, maxWidth: maxWidth)
            let storage = ManagedBuffer<Header, Glyph>.create(minimumCapacity: end) { _ in header }
            storage.withUnsafeMutablePointerToElements { $0.initialize(from: glyphs.baseAddress!, count: end) }
            return storage
        }
    }

    /// A text has the same lines in each frame of this width. False for a NaN.
    package func fits(_ width: Float) -> Bool {
        storage.withUnsafeMutablePointerToHeader { width >= $0.pointee.minWidth && width <= $0.pointee.maxWidth }
    }

    /// Memory of the blocks that belong to the text.
    package var bytes: Int {
        storage.withUnsafeMutablePointerToHeader {
            MemoryLayout<Header>.size + 16 + $0.pointee.glyphCount * MemoryLayout<Glyph>.stride
                + $0.pointee.otherLines.count * MemoryLayout<Line>.stride + $0.pointee.otherFaces.count * MemoryLayout<Face>.stride
        }
    }

    package var lineCount: Int { storage.withUnsafeMutablePointerToHeader { $0.pointee.otherLines.count + 1 } }

    package func line(_ index: Int) -> Line {
        storage.withUnsafeMutablePointerToHeader { index == 0 ? $0.pointee.line : $0.pointee.otherLines[index - 1] }
    }

    /// The `face` of a glyph.
    package func face(_ index: UInt32) -> Face {
        storage.withUnsafeMutablePointerToHeader { index == 0 ? $0.pointee.face! : $0.pointee.otherFaces[Int(index) - 1] }
    }

    package func withGlyphs<Result>(_ body: (UnsafeBufferPointer<Glyph>) throws -> Result) rethrows -> Result {
        try storage.withUnsafeMutablePointers {
            try body(UnsafeBufferPointer(start: $1, count: $0.pointee.glyphCount))
        }
    }
}

/// The glyphs that a text run brings from the layout pass. They follow from its other fields, so a comparison skips them.
package struct RunGlyphs: Equatable, Sendable {
    package var shaped: ShapedText?

    package static func == (a: Self, b: Self) -> Bool { true }
}
