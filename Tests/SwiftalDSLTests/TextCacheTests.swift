import CoreGraphics
import CoreText
import SwiftalCore
import SwiftalDSL
import Testing

/// The size cache of an engine follows what the engine shows.
struct TextCacheTests {
    @Test @MainActor func textShrinksToItsLines() async throws {
        let font = FontSpec(size: 20), name = "A name that needs a lot of room", least: Float = 10
        func size(_ font: FontSpec, _ width: Float? = nil, _ limit: Int? = nil) -> Size2D {
            CoreTextMeasurer.shared.measure(name, font: font, maxWidth: width, lineLimit: limit)
        }
        let natural = size(font).width
        #expect(font.width(of: name) == natural)
        #expect(font.scaled(toFit: name, width: natural, minimumScaleFactor: 0.5) == font)
        #expect(font.scaled(toFit: name, width: natural * 0.8, minimumScaleFactor: 1) == font)
        #expect(font.scaled(toFit: name, width: 5, minimumScaleFactor: 0.5).size == least)
        for part: Float in [0.95, 0.8, 0.66] {
            let fitted = font.scaled(toFit: name, width: natural * part, minimumScaleFactor: 0.5)
            #expect(size(fitted).width <= natural * part && fitted.size >= least)
            var larger = fitted
            larger.size += 0.25
            #expect(size(larger).width > natural * part, "\(part)")
        }

        let width = (natural * 0.7).rounded()
        let engine = SwiftalEngine {
            VStack(alignment: .leading) {
                Text(name, lineLimit: 1)
                Text(name, lineLimit: 2).minimumScaleFactor(1)
                Text(name)
                Canvas(size: Size2D(width: width, height: 30)) { frame, out in
                    out.text(name, frame: frame, font: font, lineLimit: 1, minimumScaleFactor: 0.5)
                    out.text(name, frame: frame, font: font, lineLimit: 1)
                }
                Text(name, lineLimit: 2).frame(width: (width / 2).rounded())
            }
            .font(font).minimumScaleFactor(0.5).frame(width: width)
        }
        let runs = await engine.buildScene(viewport: Size2D(width: 600, height: 600)).textRuns
        try #require(runs.count == 6)
        let fitted = font.scaled(toFit: name, width: width, minimumScaleFactor: 0.5)
        #expect(fitted.size < 20 && fitted.size > least)
        #expect(runs.map(\.font)[0..<5] == [fitted, font, font, fitted, font])
        #expect(runs[0].frame.width <= width && runs[0].frame.height == size(fitted).height)
        #expect(runs.map(\.lineLimit)[3...4] == [1, 1])
        // Two lines hold more than one, so this text needs less than half the size.
        #expect(runs[5].font.size > least && runs[5].font.size < 20)
        #expect(size(runs[5].font, runs[5].frame.width).height == runs[5].frame.height)
        #expect(runs[0].glyphs.shaped != nil && runs[5].glyphs.shaped != nil)
    }

    /// A frame narrower than a character. The size of the text stays inside the frame, so it does not show the problem.
    @Test func textShrinksToItsWidestCharacter() {
        let font = FontSpec(family: "Menlo", size: 20)
        func fits(_ size: Float, _ width: Float) -> Bool { FontSpec(family: "Menlo", size: size).width(of: "M") <= width }
        func scaled(_ text: String, _ width: Float, _ factor: Float = 0.5) -> Float {
            var out = PrimitiveEmitter(bounds: Rect2D(width: width, height: 60))
            out.text(text, frame: out.bounds, font: font, lineLimit: 2, minimumScaleFactor: factor)
            return out.textRuns[0].font.size
        }
        #expect(!fits(20, 9))
        for text in ["M", "M\nM"] {
            let size = scaled(text, 9)
            #expect(size < 20 && fits(size, 9) && !fits(size + 0.5, 9), "\(text) at \(size)")
        }
        #expect(scaled("M", 3) == 10)
        // Spaces at the end of a line may stand outside the frame.
        #expect(scaled("M   \nM", 13) == 20)

        // Widths are whole points. The largest quarter point that fits is the first step here.
        #expect(!fits(20, 12) && fits(19.75, 12))
        #expect(font.scaled(toFit: "M", width: 12, minimumScaleFactor: 0.5).size == 19.75)
        #expect(FontSpec(size: .greatestFiniteMagnitude).scaled(toFit: "", width: 10, minimumScaleFactor: 0.5).size == .greatestFiniteMagnitude)
    }

    /// A line ends in a space where it breaks. That space may stand outside, but it must not move the line out of its frame.
    @Test(arguments: ["M   ", "MM MM", "MM   \nMM", "سلام سلام", "שלום  \nשלום"]) func spacesOutsideDoNotMoveALine(_ text: String) {
        let font = FontSpec(family: "Menlo", size: 20), words = text.split(whereSeparator: \.isWhitespace)
        let width = CGFloat(font.width(of: String(words[0])))
        let rows = caches.layout(text, font: font, width: Float(width), limit: nil, mode: .tail).rows
        #expect(rows.count == words.count)
        for row in rows {
            let glyphs = CTLineGetBoundsWithOptions(row.line, .useGlyphPathBounds)
            #expect(row.width <= width && glyphs.minX >= 0 && glyphs.maxX <= row.width, "\(glyphs) in \(row.width) of \(width)")
        }
    }

    private let caches = TextCaches()

    /// One pass that shows `texts`. Returns the number of sizes in the cache after it.
    @discardableResult
    private func pass(_ texts: [String], known: TextSizes = TextSizes(), room: Int = TextCaches.capacity) -> TextSizes {
        caches.beginPass(known: known, room: room)
        for text in texts { _ = size(text) }
        caches.endPass()
        return caches.sizes
    }

    private func size(_ text: String, font: FontSpec = .body, width: Float? = nil, limit: Int? = nil) -> Size2D {
        caches.measure(text, font: font, maxWidth: width, lineLimit: limit, truncationMode: .tail)
    }

    private func labels(_ range: Range<Int>, _ name: String = "Item") -> [String] { range.map { "\(name) \($0)" } }

    @Test(arguments: [50, 1000])
    func newTextsInEveryPassDoNotFillTheCache(count: Int) {
        for round in 0..<100 {
            #expect(pass(labels(round * count..<(round + 1) * count)).count <= TextCaches.capacity + count)
        }
    }

    @Test func theCacheShrinksWithALargeView() {
        pass(labels(0..<5000))
        for _ in 0..<2 { pass(labels(0..<20)) }
        #expect(pass(labels(0..<20)).count == 20)
    }

    /// Other engines hold the rest of the capacity.
    @Test func theCacheShrinksToTheRoomThatOthersLeave() {
        pass(labels(0..<1000))
        for _ in 0..<3 { pass(labels(0..<20), room: 1000) }
        #expect(caches.sizes.count == 1000)
        #expect(pass(labels(0..<20), room: 900).count == 20)
    }

    @Test func longTextsThatAreGoneDoNotStay() {
        let page = String(repeating: "page ", count: 4000)
        pass(labels(0..<300, page))
        for _ in 0..<2 { pass(labels(0..<20)) }
        #expect(pass(labels(0..<20)).count == 20)
    }

    /// The labels on screen outnumber the long texts that are gone.
    @Test func longTextsThatAreGoneDoNotStayNextToManyLabels() {
        let page = String(repeating: "page ", count: 4000)
        pass(labels(0..<400) + labels(0..<300, page))
        for _ in 0..<3 { pass(labels(0..<400)) }
        #expect(caches.sizes.count == 400)
        #expect(caches.shapeCount == 700)
    }

    @Test func longTextsThatTakeTurnsAreShapedOnce() {
        let page = String(repeating: "page ", count: 4000)
        for round in 0..<6 { pass(labels(0..<20) + labels(0..<250, "\(round % 2) \(page)")) }
        #expect(caches.shapeCount == 520)
    }

    @Test func longTextsOnScreenAreShapedOnce() {
        let page = String(repeating: "page ", count: 4000)
        for _ in 0..<4 { pass(labels(0..<300, page)) }
        #expect(caches.shapeCount == 300)
    }

    @Test func stableTextsAreShapedOnce() {
        for _ in 0..<5 { pass(labels(0..<1000)) }
        #expect(caches.shapeCount == 1000)
    }

    /// More sizes than `TextCaches.capacity`.
    @Test func twoSetsThatTakeTurnsAreShapedOnce() {
        for _ in 0..<5 {
            pass(labels(0..<3000, "First"))
            pass(labels(0..<3000, "Second"))
        }
        #expect(caches.shapeCount == 6000)
    }

    @Test func twoLargeSetsStayWhenOneTextChanges() {
        for round in 0..<8 { pass(labels(0..<3000, "Set \(round % 2)") + ["Update \(round)"]) }
        #expect(caches.shapeCount == 6008)
    }

    @Test func fourSetsThatTakeTurnsAreShapedOnce() {
        for round in 0..<20 { pass(labels(0..<400, "State \(round % 4)")) }
        #expect(caches.shapeCount == 1600)
    }

    @Test func aLargeAndASmallSetThatTakeTurnsAreShapedOnce() {
        for _ in 0..<5 {
            pass(labels(0..<3000, "Large"))
            pass(labels(0..<20, "Small"))
        }
        #expect(caches.shapeCount == 3020)
    }

    /// A list that builds only its visible rows.
    @Test func rowsThatScrollBackAreShapedOnce() {
        for start in Array(stride(from: 0, through: 900, by: 10)) + stride(from: 900, through: 0, by: -10) {
            pass(labels(start..<(start + 40)))
        }
        #expect(caches.shapeCount == 940)
    }

    @Test func changingTextsDoNotEvictStableOnes() {
        for round in 0..<30 { pass(labels(0..<900) + labels(round * 100..<(round + 1) * 100, "Changing")) }
        #expect(caches.shapeCount == 900 + 30 * 100)
    }

    /// Also when its first pass showed something else, such as a placeholder.
    @Test func anEngineTakesOnlyTheSizesItNeedsFromAnotherOne() {
        let other = TextCaches()
        for text in labels(0..<1000) {
            _ = other.measure(text, font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail)
        }
        let known = other.share()!
        pass(["Loading"], known: known)
        #expect(pass(labels(0..<100), known: known).count == 101)
        #expect(caches.shapeCount == 1)
    }

    /// The next change copies a shared table.
    @Test func sizesAreSharedRarely() {
        var shares = 0
        for round in 0..<100 {
            caches.beginPass()
            for text in labels(round * 10..<(round + 1) * 10) { _ = size(text) }
            if caches.share() != nil { shares += 1 }
            caches.endPass()
        }
        #expect(shares == 7)
    }

    /// A shared table stays in memory when its view is gone.
    @Test func aLargeTableIsNotShared() {
        pass(labels(0..<5000))
        #expect(caches.share() == nil)
        let long = TextCaches(), page = String(repeating: "page ", count: 800)
        for text in labels(0..<300, page) {
            _ = long.measure(text, font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail)
        }
        #expect(long.share() == nil)
    }

    /// Glyphs from another engine are the same objects, and a long text brings none.
    @Test func anEngineTakesTheGlyphsOfAnotherOne() {
        let other = TextCaches(), long = String(repeating: "long ", count: 80)
        for text in ["Item", long] {
            _ = other.measure(text, font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail)
        }
        caches.beginPass(known: other.share()!)
        #expect(caches.measured("Item", font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail).shaped != nil)
        #expect(caches.measured(long, font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail).shaped == nil)
        #expect(caches.shapeCount == 0)
    }

    @Test func theBytesOfATextCountItsLines() {
        func bytes(_ text: String) -> Int {
            caches.measured(text, font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail).shaped?.bytes ?? 0
        }
        #expect(bytes("a") > 0)
        #expect(bytes(String(repeating: "a\n", count: 100)) - bytes(String(repeating: "ab", count: 100)) >= 99 * MemoryLayout<ShapedText.Line>.stride)
    }

    /// `Float` has no room for the odd widths above 2^24, so the text does not fit into its own size.
    @Test func aWidthThatRoundsDownKeepsNoGlyphs() throws {
        let font = FontSpec(family: "Menlo", size: 2048, tracking: 131_072), text = String(repeating: "0", count: 129)
        let layout = caches.layout(text, font: font, width: 20_000_000, limit: 1, mode: .tail)
        try #require(layout.rows[0].width > CGFloat(layout.size.width))
        let measured = caches.measured(text, font: font, maxWidth: 20_000_000, lineLimit: 1, truncationMode: .tail)
        #expect(measured.shaped?.fits(measured.size.width) == false)
        #expect(measured.shaped?.fits(20_000_000) == true)
    }

    /// The width of the frame rounds down here too, and the text is shaped once more for it.
    @MainActor
    @Test func aTextWithoutAProposedWidthBringsItsGlyphs() async throws {
        for font in [FontSpec(size: 12), FontSpec(family: "Menlo", size: 2048, tracking: 131_072)] {
            let scene = await SwiftalEngine(viewport: Size2D(width: 400, height: 400), scale: 1) {
                HStack { Text(String(repeating: "0", count: 129)); Text("ABC", lineLimit: 1) }.font(font)
            }.buildScene()
            #expect(scene.textRuns.count == 2 && scene.textRuns.allSatisfy { $0.glyphs.shaped?.fits($0.frame.width) == true })
        }
    }

    /// The first engine can close before the second one, which only used its texts, ends its first pass.
    @Test func anEngineSharesTheTextsThatItTook() {
        #expect(caches.share() == nil)
        let known = pass(labels(0..<20)), other = TextCaches()
        other.beginPass(known: known)
        _ = other.measure("Item 3", font: .body, maxWidth: nil, lineLimit: nil, truncationMode: .tail)
        #expect(other.shapeCount == 0 && other.share()?.count == 1 && other.share() == nil)
    }

    /// The renderer shapes such a text for each frame, and the layout pass must not add more than its own measuring.
    @MainActor
    @Test func aFontThatIsNotThereIsMeasuredOnce() async {
        let round = Signal(0), counts = BodyLog<Int>()
        let engine = SwiftalEngine(viewport: Size2D(width: 400, height: 400), scale: 1) {
            let _ = LayoutDomain.current.map { domain in counts.append(domain.assumeIsolated { $0.text.shapeCount }) }
            let _ = round.value
            HStack { Text("ABC", lineLimit: 1) }.font(FontSpec(family: "NoSuchFont-Regular", size: 12))
        }
        #expect(await engine.buildScene().textRuns.first?.glyphs.shaped == nil)
        round.value = 1
        await engine.buildScene()
        #expect(await counts.finish() == [0, 1])
    }

    /// A word cloud, or a body that looks for the font size that fits.
    @Test func textsWithAFontSizeOfTheirOwnAreShapedOnce() {
        for _ in 0..<3 {
            caches.beginPass()
            for step in 0..<1000 { _ = size("Word \(step)", font: FontSpec(size: 8 + Float(step) / 100)) }
            caches.endPass()
        }
        #expect(caches.shapeCount == 1000)
    }

    /// Such a font does not equal itself, so its sizes would only fill the cache.
    @Test func aFontWithANaNIsNotCached() {
        for _ in 0..<3 { _ = size("Label", font: FontSpec(size: .nan)) }
        #expect(caches.sizes.count == 0)
    }

    @Test func aCachedSizeEqualsTheShapedOneInEveryStyle() {
        let text = "The size of a label\nthat wraps, 한글 and 🙂"
        caches.beginPass()
        for _ in 0..<2 {
            for step in 0..<300 {
                let font = FontSpec(size: 6 + Float(step) / 8, weight: step % 2 == 0 ? .regular : .bold, lineSpacing: 2)
                for (width, limit) in [(nil, nil), (90, nil), (90, 1), (200.5, 2)] as [(Float?, Int?)] {
                    let shaped = TextCaches().layout(text, font: font, width: width, limit: limit, mode: .tail).size
                    #expect(size(text, font: font, width: width, limit: limit) == shaped)
                    #expect(size(text, font: font, width: width, limit: limit) == shaped)
                }
            }
        }
    }

    @MainActor
    @Test func anEngineWithChangingLabelsKeepsFewSizes() async {
        let round = Signal(0), counts = BodyLog<Int>()
        let engine = SwiftalEngine(viewport: Size2D(width: 400, height: 400), scale: 1) {
            let _ = LayoutDomain.current.map { domain in counts.append(domain.assumeIsolated { $0.text.sizes.count }) }
            let first = round.value * 50
            VStack { ForEach(first..<(first + 50), id: \.self) { Text("Reading \($0)") } }
        }
        for _ in 0..<100 {
            round.value += 1
            await engine.buildScene()
        }
        let seen = await counts.finish()
        #expect(seen.count >= 100)
        #expect(seen.max()! <= TextCaches.capacity + 50)
    }

    /// Else the room of all other engines would shrink with every engine that comes and goes.
    @MainActor
    @Test func anEngineThatIsGoneLeavesItsRoom() async {
        let texts = labels(0..<500, "Gone")
        var engine: SwiftalEngine? = SwiftalEngine { VStack { ForEach(0..<500, id: \.self) { Text(texts[$0]) } } }
        await engine?.buildScene()
        // No other test can run between these lines.
        let before = SwiftalEngine.textSizeCount
        engine = nil
        #expect(SwiftalEngine.textSizeCount == before - 500)
    }
}
