import SwiftalCore
import SwiftalDSL
import Testing

@Suite("Layout math")
struct LayoutTests {
    @Test(arguments: [
        (VerticalAlignment.top, Float(0)),
        (.center, 5),
        (.bottom, 10),
    ])
    func hstackSpacingAndAlignment(alignment: VerticalAlignment, expectedY: Float) async {
        let scene = await render(HStack(alignment: alignment, spacing: 10) {
            block(20, 10)
            block(30, 20)
        })
        #expect(scene.primitives.map(\.frame) == [rect(0, expectedY, 20, 10), rect(30, 0, 30, 20)])
    }

    @Test(arguments: [
        (HorizontalAlignment.leading, Float(0)),
        (.center, 15),
        (.trailing, 30),
    ])
    func vstackSpacingAndAlignment(alignment: HorizontalAlignment, expectedX: Float) async {
        let scene = await render(VStack(alignment: alignment, spacing: 4) {
            block(50, 10)
            block(20, 10)
        })
        #expect(scene.primitives.map(\.frame) == [rect(0, 0, 50, 10), rect(expectedX, 14, 20, 10)])
    }

    @Test func defaultStackSpacingIsEight() async {
        let scene = await render(HStack {
            block(10, 10)
            block(10, 10)
        })
        #expect(scene.primitives[1].frame.x == 18)
    }

    @Test func spacerAbsorbsRemainingSpace() async {
        let scene = await render(HStack(spacing: 0) {
            block(20, 10)
            Spacer()
            block(30, 10)
        }.frame(width: 200))
        #expect(scene.primitives.map(\.frame) == [rect(0, 0, 20, 10), rect(170, 0, 30, 10)])
    }

    @Test func spacersSplitEvenlyAndRespectSpacing() async {
        let even = await render(HStack(spacing: 0) {
            Spacer()
            block(20, 10)
            Spacer()
            block(30, 10)
            Spacer()
        }.frame(width: 200))
        #expect(even.primitives.map(\.frame.x) == [50, 120])

        let spaced = await render(HStack {
            block(20, 10)
            Spacer()
            block(30, 10)
        }.frame(width: 200))
        #expect(spaced.primitives.map(\.frame.x) == [0, 170])
    }

    @Test func spacerInVStackAndMinLength() async {
        let vertical = await render(VStack(spacing: 0) {
            block(10, 20)
            Spacer()
            block(10, 30)
        }.frame(height: 300))
        #expect(vertical.primitives.map(\.frame) == [rect(0, 0, 10, 20), rect(0, 270, 10, 30)])

        let overflow = await render(HStack(spacing: 0) {
            block(100, 10)
            Spacer(minLength: 40)
            block(100, 10)
        }.frame(width: 200, alignment: .leading))
        #expect(overflow.primitives[1].frame.x == 140)
    }

    @Test func flexibleChildrenShareWithCaps() async {
        let scene = await render(HStack(spacing: 0) {
            RoundedRect(fill: .white).frame(maxWidth: 50)
            Spacer()
            RoundedRect(fill: .black)
        }.frame(width: 250, height: 10))
        // Cap-50 rect first; the spacer and the free rect split the remaining 200.
        #expect(scene.primitives.map(\.frame) == [rect(0, 0, 50, 10), rect(150, 0, 100, 10)])
    }

    @Test(arguments: [
        (Alignment.topLeading, Float(0), Float(0)),
        (.center, 40, 25),
        (.bottomTrailing, 80, 50),
        (.top, 40, 0),
        (.trailing, 80, 25),
    ])
    func zstackAlignment(alignment: Alignment, x: Float, y: Float) async {
        let scene = await render(ZStack(alignment: alignment) {
            block(100, 60)
            block(20, 10)
        })
        #expect(scene.primitives[0].frame == rect(0, 0, 100, 60))
        #expect(scene.primitives[1].frame == rect(x, y, 20, 10))
    }

    @Test func paddingInsetsAndBackground() async {
        let scene = await render(block(20, 10)
            .padding(EdgeInsets(top: 1, leading: 2, bottom: 3, trailing: 4))
            .background(.black))
        #expect(scene.primitives.map(\.frame) == [rect(0, 0, 26, 14), rect(2, 1, 20, 10)])

        let uniform = await render(block(10, 10).padding(5).background(.black))
        #expect(uniform.primitives[0].frame == rect(0, 0, 20, 20))

        let axes = await render(block(10, 10).padding(horizontal: 5, vertical: 2).background(.black))
        #expect(axes.primitives[0].frame == rect(0, 0, 20, 14))
    }

    @Test func frameMaxWidthInfinityFillsProposal() async {
        let centered = await render(
            Text("abc").frame(maxWidth: .infinity).background(.black),
            viewport: Size2D(width: 300, height: 200)
        )
        #expect(centered.primitives[0].frame == rect(0, 0, 300, 16))
        #expect(centered.textRuns[0].frame == rect(138, 0, 24, 16))

        let leading = await render(
            Text("abc").frame(maxWidth: .infinity, alignment: .leading),
            viewport: Size2D(width: 300, height: 200)
        )
        #expect(leading.textRuns[0].frame.x == 0)

        let inStack = await render(HStack(spacing: 0) {
            Text("ab").frame(maxWidth: .infinity).background(.black)
            block(40, 16)
        }.frame(width: 200))
        #expect(inStack.primitives.map(\.frame) == [rect(0, 0, 160, 16), rect(160, 0, 40, 16)])
        #expect(inStack.textRuns[0].frame.x == 72)
    }

    @Test func frameMinMaxClamp() async {
        let minimum = await render(Text("a").frame(minWidth: 50).background(.black))
        #expect(minimum.primitives[0].frame.width == 50)
        let maximum = await render(Text("abcdefghij").frame(maxWidth: 40).background(.black))
        #expect(maximum.primitives[0].frame.width == 40)
        #expect(maximum.textRuns[0].frame == rect(0, 0, 40, 32))
    }

    @Test func textWrapsToProposedWidth() async {
        let scene = await render(VStack(alignment: .leading) {
            Text("0123456789")
        }.frame(width: 40, alignment: .topLeading))
        #expect(scene.textRuns[0].frame == rect(0, 0, 40, 32))
    }

    @Test func clippedIntersectsNestedClipRects() async {
        let scene = await render(
            RoundedRect(fill: .white).frame(width: 100, height: 100)
                .frame(width: 40, height: 40).clipped()
                .padding(30)
                .frame(width: 50, height: 50, alignment: .topLeading).clipped()
        )
        #expect(scene.primitives.count == 1)
        #expect(scene.primitives[0].frame == rect(0, 0, 100, 100))
        #expect(scene.primitives[0].clipRect == rect(30, 30, 20, 20))
    }

    @Test func clippedPropagatesToTextAndUnclippedSiblingsStayInfinite() async {
        let scene = await render(VStack(alignment: .leading, spacing: 0) {
            Text("inside").frame(width: 16, height: 16).clipped()
            Text("free")
        })
        #expect(scene.textRuns[0].clipRect == rect(0, 0, 16, 16))
        #expect(scene.textRuns[1].clipRect == .infinite)
    }

    @Test func zIndexSortsPrimitivesAndTextStably() async {
        let scene = await render(ZStack {
            RoundedRect(fill: .magenta).frame(width: 10, height: 10).zIndex(2)
            RoundedRect(fill: .cyan).frame(width: 10, height: 10)
            RoundedRect(fill: .yellow).frame(width: 10, height: 10).zIndex(-1)
            RoundedRect(fill: .green).frame(width: 10, height: 10)
            Text("top").zIndex(5)
            Text("base")
        })
        #expect(scene.primitives.map(\.fill) == [.yellow, .cyan, .green, .magenta])
        #expect(scene.primitives.map(\.zIndex) == [-1, 0, 0, 2])
        #expect(scene.textRuns.map(\.text) == ["base", "top"])
    }

    @Test func backgroundAndOverlayViews() async {
        let scene = await render(block(20, 20, .white)
            .background { RoundedRect(cornerRadius: 0, fill: .black) }
            .overlay { Text("o") })
        #expect(scene.primitives.map(\.fill) == [.black, .white])
        #expect(scene.primitives[0].frame == rect(0, 0, 20, 20))
        #expect(scene.textRuns[0].frame == rect(6, 2, 8, 16))
    }

    @Test func rootLayoutIsTopLeadingAtMeasuredSize() async {
        let fill = await render(
            RoundedRect().frame(maxWidth: .infinity, maxHeight: .infinity),
            viewport: Size2D(width: 320, height: 240)
        )
        #expect(fill.primitives[0].frame == rect(0, 0, 320, 240))
        #expect(fill.viewport == Size2D(width: 320, height: 240))
    }

    /// `TextNode` keeps such a size and does not measure again.
    @Test(arguments: ["Layout pass", "two\nlines", "ends with a newline\n", "tail  ", "한글 문장 🙂 1,234.5", "", " "])
    func aSizeNarrowerThanItsProposalHoldsForEveryWiderOne(text: String) {
        let measurer = CoreTextMeasurer.shared
        for font in [FontSpec.body, .caption, FontSpec(size: 17.3, tracking: 0.4, italic: true, lineSpacing: 3)] {
            let natural = measurer.measure(text, font: font)
            for width in [natural.width, natural.width.nextUp, natural.width + 0.5, natural.width * 2, 10_000] {
                #expect(measurer.measure(text, font: font, maxWidth: width) == natural)
            }
        }
    }

    /// The two overloads of a client's measurer can differ. A text input has no line limit, so it uses the short one.
    @Test @MainActor func aTextInputAsksItsMeasurerWithoutALineLimit() async {
        struct TwoHeights: TextMeasurer {
            func measure(_ text: String, font: FontSpec, maxWidth: Float?) -> Size2D { Size2D(width: 8, height: 10) }
            func measure(_ text: String, font: FontSpec, maxWidth: Float?, lineLimit: Int?,
                         truncationMode: TextTruncationMode) -> Size2D { Size2D(width: 8, height: 20) }
        }
        let engine = SwiftalEngine(root: VStack { TextField(id: "x", text: "a"); Text("a") }, measurer: TwoHeights())
        let scene = await engine.buildScene()
        #expect(scene.textInputRegions.first?.frame.height == 22)
        #expect(scene.textRuns.last?.frame.height == 20)
    }
}
