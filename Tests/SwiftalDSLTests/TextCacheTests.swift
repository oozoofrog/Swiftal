import SwiftalCore
import SwiftalDSL
import Testing

/// The size cache of an engine follows what the engine shows.
struct TextCacheTests {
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

    /// More sizes than one cache of 4,096 entries can hold.
    @Test func twoSetsThatTakeTurnsAreShapedOnce() {
        for _ in 0..<5 {
            pass(labels(0..<3000, "First"))
            pass(labels(0..<3000, "Second"))
        }
        #expect(caches.shapeCount == 6000)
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
