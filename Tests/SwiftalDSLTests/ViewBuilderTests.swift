import SwiftalCore
import SwiftalDSL
import Testing

private struct Conditional: SwiftalView {
    let flag: Bool
    let detail: String?

    var body: some SwiftalView {
        VStack {
            if flag {
                Text("yes")
            } else {
                Text("no")
            }
            if let detail {
                Text(detail)
            }
        }
    }
}

private enum Mode: Sendable { case a, b, c }

private struct Switching: SwiftalView {
    let mode: Mode

    var body: some SwiftalView {
        HStack {
            switch mode {
            case .a: Text("A")
            case .b: Text("B")
            case .c: RoundedRect()
            }
        }
    }
}

private struct Item: Identifiable, Sendable {
    let id: String
}

@Suite("ViewBuilder & structural views")
struct ViewBuilderTests {
    @Test func ifElseAndOptional() async {
        #expect(await render(Conditional(flag: true, detail: nil)).textRuns.map(\.text) == ["yes"])
        #expect(await render(Conditional(flag: false, detail: "info")).textRuns.map(\.text) == ["no", "info"])
    }

    @Test func switchUsesNestedEither() async {
        #expect(await render(Switching(mode: .a)).textRuns.map(\.text) == ["A"])
        #expect(await render(Switching(mode: .b)).textRuns.map(\.text) == ["B"])
        let scene = await render(Switching(mode: .c))
        #expect(scene.textRuns.isEmpty)
        #expect(scene.primitives.map(\.kind) == [.roundedRect])
    }

    @Test func forLoopUsesBuildArray() async {
        let scene = await render(VStack {
            for index in 0..<4 {
                Text("row\(index)")
            }
        })
        #expect(scene.textRuns.map(\.text) == ["row0", "row1", "row2", "row3"])
    }

    @Test func buildBlockProducesTupleView() {
        let tuple = ViewBuilder.buildBlock(Text("a"), Text("b"), RoundedRect())
        #expect(type(of: tuple) == TupleView<Text, Text, RoundedRect>.self)
        let single = ViewBuilder.buildBlock(Text("solo"))
        #expect(type(of: single) == Text.self)
        #expect(type(of: ViewBuilder.buildBlock()) == EmptyView.self)
    }

    @Test func moreThanTenChildren() async {
        let scene = await render(VStack(spacing: 0) {
            Text("0"); Text("1"); Text("2"); Text("3"); Text("4"); Text("5")
            Text("6"); Text("7"); Text("8"); Text("9"); Text("10"); Text("11")
        })
        #expect(scene.textRuns.count == 12)
        #expect(scene.textRuns.last?.frame.y == 176) // 11 rows × 16 pt
    }

    @Test func emptyViewTakesNoSlotOrSpacing() async {
        let scene = await render(VStack(spacing: 10) {
            block(10, 10)
            EmptyView()
            block(10, 10)
        })
        #expect(scene.primitives.map(\.frame) == [rect(0, 0, 10, 10), rect(0, 20, 10, 10)])
    }

    @Test func forEachVariants() async {
        let items = [Item(id: "x"), Item(id: "y")]
        let scene = await render(VStack {
            ForEach(items) { item in Text(item.id) }
            ForEach(["p", "q"], id: \.self) { value in Text(value) }
            ForEach(0..<3) { index in Text("\(index)") }
        })
        #expect(scene.textRuns.map(\.text) == ["x", "y", "p", "q", "0", "1", "2"])
        #expect(Set(scene.textRuns.map(\.nodeID)).count == 7)
    }

    @Test func forEachIdentityFollowsDataNotPosition() async {
        func scene(_ ids: [String]) async -> RenderScene {
            await render(VStack { ForEach(ids.map(Item.init(id:))) { Text($0.id) } })
        }
        let first = await scene(["a", "b"])
        let again = await scene(["a", "b"])
        let swapped = await scene(["b", "a"])
        #expect(first.textRuns.map(\.nodeID) == again.textRuns.map(\.nodeID))
        let idOfB = first.textRuns.first { $0.text == "b" }?.nodeID
        #expect(swapped.textRuns.first { $0.text == "b" }?.nodeID == idOfB)
        #expect(swapped.textRuns.first?.frame.y == 0)
    }

    @Test func explicitIDChangesNodeID() async {
        let plain = await render(Text("t")).textRuns[0].nodeID
        let one = await render(Text("t").id(1)).textRuns[0].nodeID
        let oneAgain = await render(Text("t").id(1)).textRuns[0].nodeID
        let two = await render(Text("t").id("two")).textRuns[0].nodeID
        #expect(one == oneAgain)
        #expect(Set([plain, one, two]).count == 3)
    }

    @Test func anySwiftalViewErasesHeterogeneousViews() async {
        let views: [AnySwiftalView] = [AnySwiftalView(Text("a")), AnySwiftalView(block(5, 5)), AnySwiftalView(AnySwiftalView(Text("b")))]
        let scene = await render(HStack {
            ForEach(views.indices, id: \.self) { views[$0] }
        })
        #expect(scene.textRuns.map(\.text) == ["a", "b"])
        #expect(scene.primitives.count == 1)
    }

    @Test func nestedStacks() async {
        let scene = await render(VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                block(10, 10)
                block(20, 20)
            }
            HStack(alignment: .top, spacing: 0) {
                block(5, 5)
                VStack(spacing: 1) {
                    block(3, 3)
                    block(3, 3)
                }
            }
        })
        #expect(scene.primitives.map(\.frame) == [
            rect(0, 5, 10, 10), rect(12, 0, 20, 20),
            rect(0, 24, 5, 5), rect(5, 24, 3, 3), rect(5, 28, 3, 3),
        ])
    }
}
