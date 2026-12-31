import CoreText
import SwiftalCore
import SwiftalDSL
import Testing

@Suite("GPU-native primitives & modifiers")
struct PrimitiveTests {
    @Test func miniatureLabelsRespectPointSize() {
        let font = FontSpec(family: "Menlo-Bold", size: 3)
        #expect(CTFontGetSize(CoreTextMeasurer.makeCTFont(font)) == 3)
        let width = CoreTextMeasurer.shared.measure("MEM", font: font).width
        #expect(width > 0 && width <= 6)
    }

    @Test func aPassReusesItsFonts() async {
        let same = BodyLog<Bool>()
        let font = FontSpec(family: "Menlo-Bold", size: 12)
        _ = await render(Canvas(size: Size2D(width: 8, height: 8)) { _, _ in
            same.append(CoreTextMeasurer.makeCTFont(font) === CoreTextMeasurer.makeCTFont(font))
        })
        #expect(await same.finish() == [true])
    }

    @Test func namedFaceAndTracking() async throws {
        let text = "CPU 0123"
        let font = FontSpec(family: "Menlo-Bold", size: 16, monospacedDigits: true)
        let face = CoreTextMeasurer.makeCTFont(font)
        #expect(CTFontCopyPostScriptName(face) as String == "Menlo-Bold")
        let run = try #require(await render(Text(text).font(font).tracking(0.7)).textRuns.first)
        var tracked = font
        tracked.tracking = 0.7
        #expect(run.font == tracked)
        let measurer = CoreTextMeasurer.shared
        for limit: Float? in [nil, 500] {
            let plain = measurer.measure(text, font: font, maxWidth: limit)
            let spaced = measurer.measure(text, font: tracked, maxWidth: limit)
            #expect(spaced.width > plain.width)
        }
    }

    @Test @MainActor func sparklineEmitsSlotAndRegistersStreamOnce() async throws {
        let stream = GPURingStream(capacity: 64, minValue: 0, maxValue: 100)
        let consumer = MockConsumer()
        let engine = makeEngine(
            VStack { Sparkline(stream: stream, color: .magenta, strokeWidth: 3, fillAlpha: 0.4).frame(width: 120, height: 32) },
            consumer: consumer
        )
        let scene = await engine.buildScene()
        engine.invalidate()
        await engine.waitUntilIdle()

        let slot = try #require(scene.primitives.first)
        #expect(slot.kind == .sparklineSlot)
        #expect(slot.streamID == stream.id)
        #expect(slot.frame == rect(0, 0, 120, 32))
        #expect(slot.param0 == 3)
        #expect(slot.param1 == 0.4)
        #expect(slot.fill == .magenta)

        #expect(consumer.streamIDs == [stream.id])
        #expect(consumer.scenes.count == 2)
        #expect(consumer.scenes.last?.primitives.first?.streamID == stream.id)
    }

    @Test @MainActor func streamsRegisterWithLateAttachedConsumer() async {
        let stream = GPURingStream()
        let engine = makeEngine(Sparkline(stream: stream))
        _ = await engine.buildScene()
        let consumer = MockConsumer()
        engine.attach(consumer: consumer)
        await engine.waitUntilIdle()
        #expect(consumer.streamIDs == [stream.id])
    }

    @Test func chamferCardDrawsBackgroundBehindContent() async {
        let scene = await render(ChamferCard(cut: 12, glow: 6) {
            Text("ok").padding(10)
        })
        let card = scene.primitives[0]
        #expect(card.kind == .chamferRect)
        #expect(card.frame == rect(0, 0, 36, 36))
        #expect(card.cornerRadius == 12)
        #expect(card.glowRadius == 6)
        #expect(card.borderColor == .cyan)
        #expect(card.borderWidth == 1)
        #expect(card.fill == .surface)
        #expect(scene.textRuns[0].frame == rect(10, 10, 16, 16))
    }

    @Test func glassPanelParameters() async {
        let scene = await render(GlassPanel { Text("g").padding(4) })
        let panel = scene.primitives[0]
        #expect(panel.kind == .glassPanel)
        #expect(panel.cornerRadius == 14)
        #expect(panel.param0 == 0.7)
        #expect(panel.param2 == 8 && panel.param3 == 4)
        #expect(panel.glassGroup == 0)
        let grouped = await render(GlassPanel(glassGroup: 42) { Text("g") })
        #expect(grouped.primitives.first?.glassGroup == 42)
        for profile in GlassProfile.allCases {
            var glass = await render(GlassPanel(profile: profile, appearance: .dark, glassGroup: 7) { Text("g") }).primitives[0]
            #expect(glass.glassProfile == profile && glass.glassGroup == 7)
            #expect(glass.requiresBackdrop && glass.glassAppearance == .dark)
            glass.glassProfile = nil
            #expect(!glass.requiresBackdrop)
        }
        let flat = await render(GlassPanel(blurRadius: 0, refraction: 0) { Text("g") })
        #expect(!flat.primitives[0].requiresBackdrop)
        let stacked = await render(ZStack {
            Text("behind")
            GlassPanel { Text("inside") }
        })
        #expect(stacked.textRuns[0].paintSegment < stacked.primitives[0].paintSegment)
        #expect(stacked.textRuns[1].paintSegment == stacked.primitives[0].paintSegment)
        #expect(panel.param1 == ColorRGBA.ground.opacity(0.6).a)
        #expect(panel.fill == ColorRGBA.ground.opacity(0.6))
        #expect(panel.borderColor == ColorRGBA.cyan.opacity(0.45))
        #expect(panel.frame == rect(0, 0, 16, 24))
    }

    @Test func circleHeatBarAndLineTrace() async {
        let scene = await render(VStack(alignment: .leading, spacing: 0) {
            Circle(fill: .green, ringWidth: 3, sweep: 0.75).frame(width: 100, height: 50)
            HeatBar(fraction: 0.5).frame(width: 120)
            LineTrace(from: Point2D(x: 0, y: 0), to: Point2D(x: 100, y: 50), color: .amber).padding(10)
        })
        let circle = scene.primitives[0]
        #expect(circle.kind == .circle)
        #expect(circle.frame == rect(25, 0, 50, 50))
        #expect(circle.param0 == 3)
        #expect(circle.param1 == 0.75)

        let heat = scene.primitives[1]
        #expect(heat.kind == .heatBar)
        #expect(heat.frame == rect(0, 50, 120, 8))
        #expect([heat.param0, heat.param1, heat.param2] == [0.5, 12, 2])
        #expect(heat.fill == .cyan)
        #expect(heat.borderColor == .track)

        let line = scene.primitives[2]
        #expect(line.kind == .lineSegment)
        #expect([line.param0, line.param1, line.param2, line.param3] == [10, 68, 110, 118])
        #expect(line.borderWidth == 1.5)
        #expect(line.glowRadius == 4)
        #expect(line.frame == rect(5.25, 63.25, 109.5, 59.5))
    }

    @Test func canvasEmitsIntoLayoutWithInheritedState() async {
        let scene = await render(
            Canvas(size: Size2D(width: 40, height: 20)) { bounds, emitter in
                emitter.roundedRect(bounds, fill: .yellow, cornerRadius: 2)
                emitter.text("hi", frame: bounds)
            }
            .padding(5)
            .clipped()
            .zIndex(3)
            .opacity(0.5)
        )
        let primitive = scene.primitives[0]
        #expect(primitive.frame == rect(5, 5, 40, 20))
        #expect(primitive.clipRect == rect(0, 0, 50, 30))
        #expect(primitive.zIndex == 3)
        #expect(primitive.opacity == 0.5)
        #expect(primitive.nodeID != 0)
        #expect(scene.textRuns[0].clipRect == rect(0, 0, 50, 30))
        #expect(scene.textRuns[0].nodeID == primitive.nodeID)
    }

    /// Draws one of everything that has a position, around `origin`.
    private static func drawAll(_ out: inout PrimitiveEmitter, _ origin: Point2D) {
        func at(_ x: Float, _ y: Float) -> Point2D { Point2D(x: origin.x + x, y: origin.y + y) }
        func box(_ x: Float, _ y: Float, _ width: Float, _ height: Float) -> Rect2D {
            Rect2D(origin: at(x, y), size: Size2D(width: width, height: height))
        }
        out.roundedRect(box(0, 0, 40, 20), fill: .yellow)
        out.emit(RenderPrimitive(frame: box(1, 1, 30, 10), kind: .circle, clipRect: box(2, 2, 5, 5)))
        out.line(from: at(1, 2), to: at(30, 12), color: .cyan)
        out.flowPoint(at: at(8, 8), travel: [4, 0], rate: 1, phase: 0.25, color: .cyan, diameter: 2)
        out.spinningPoint([3, 4, 5], about: at(20, 10), axis: [0, 1, 0], rate: 1, focalDistance: 100, color: .cyan,
                          diameter: 2)
        out.spinningPoint([3, 4, 5], about: at(0, 0), axis: [0, 1, 0], rate: 0, focalDistance: 100, color: .cyan, diameter: 2)
        out.image(rect: box(0, 0, 8, 8), textureKey: TextureKey("fit"), contentMode: .fit)
        out.rotating(about: at(10, 10), rate: 0.5) { $0.line(from: at(10, 10), to: at(10, 2), color: .green) }
        out.particleMorph(morph, in: box(4, 4, 8, 8))
        out.sparkline(samples, frame: box(0, 12, 40, 8))
        out.numericText(number, frame: box(0, 0, 40, 10))
        out.text("hi", frame: box(2, 3, 20, 10))
        out.transformed(id: "outer", scale: 2, clip: box(0, 0, 30, 15)) { out in
            out.text("in", frame: box(5, 5, 20, 10))
            out.transformed(id: "inner", offset: Point2D(x: 1, y: 2), clip: box(3, 3, 10, 10)) {
                $0.circle(box(4, 4, 6, 6), fill: .magenta)
            }
        }
        var pull = ParticleAttraction(center: at(20, 10), protectedRadius: 4, strength: 1)
        pull.region = box(0, 0, 40, 20)
        pull.protectedRegion = box(30, 0, 10, 5)
        out.attractParticles(pull)
    }

    private static let morph = ParticleMorph(from: ParticleCloud(points: [[0, 0]]), to: ParticleCloud(points: [[1, 1]]),
                                              startTime: 0)
    private static let samples = GPURingStream(capacity: 8)
    private static let number = GPUNumericStream()

    /// The scene without its revision and time.
    private func content(_ draw: @escaping @Sendable (Rect2D, inout PrimitiveEmitter) -> Void) async -> RenderScene {
        var scene = await render(VStack {
            Canvas(size: Size2D(width: 40, height: 20), draw: draw)
        }.padding(16).clipped())
        scene.revision = 0
        scene.layoutDurationUs = 0
        return scene
    }

    @Test func polylineJoinsItsPoints() {
        let points = [Point2D(x: 0, y: 0), Point2D(x: 10, y: 0), Point2D(x: 10, y: 5)]
        var joined = PrimitiveEmitter(bounds: rect(0, 0, 20, 20)), single = joined
        joined.polyline(points, color: .cyan, width: 2, glow: 0)
        single.line(from: points[0], to: points[1], color: .cyan, width: 2, glow: 0)
        single.line(from: points[1], to: points[2], color: .cyan, width: 2, glow: 0)
        #expect(joined.primitives == single.primitives && joined.primitives.count == 2)
        joined.polyline([points[0]], color: .cyan)
        joined.polyline([], color: .cyan)
        #expect(joined.primitives.count == 2)
    }

    @Test func movedDrawingEqualsOneDrawnInPlace() async {
        let direct = await content { frame, out in
            out.roundedRect(frame, fill: .surface)
            Self.drawAll(&out, frame.origin)
        }
        #expect(direct.primitives.count == 12)
        #expect(direct.transformRegions.map(\.id) == ["outer", "inner"])
        #expect(direct.particleAttraction?.center == Point2D(x: 36, y: 26))

        let translated = await content { frame, out in
            out.roundedRect(frame, fill: .surface)
            out.translated(by: frame.origin) { out in
                #expect(out.bounds == rect(0, 0, 40, 20))
                Self.drawAll(&out, .zero)
            }
            #expect(out.bounds == frame)
        }
        #expect(translated == direct)

        var recording = PrimitiveEmitter(bounds: rect(0, 0, 40, 20))
        Self.drawAll(&recording, .zero)
        let placed = await content { [recording] frame, out in
            out.roundedRect(frame, fill: .surface)
            out.emit(recording, at: frame.origin)
        }
        #expect(placed == direct)
    }

    @Test func recordingsKeepTheirOwnGroupsAndMorphs() async {
        var recording = PrimitiveEmitter(bounds: rect(0, 0, 20, 20))
        recording.particleMorph(Self.morph, in: rect(0, 0, 5, 5))
        recording.transformed(id: "own") { $0.circle(rect(0, 0, 4, 4), fill: .cyan) }
        recording.circle(rect(1, 1, 4, 4), fill: .cyan)
        let scene = await render(Canvas(size: Size2D(width: 40, height: 40)) { [recording] frame, out in
            out.transformed(id: "first") { $0.emit(recording) }
            out.emit(recording, at: Point2D(x: 10, y: 0))
        })
        #expect(scene.transformRegions.map(\.id) == ["first", "own", "own"])
        let groups = scene.transformRegions.map { UInt32($0.groupId) }
        #expect(scene.transformRegions.map { UInt32($0.parentGroup) } == [0, groups[0], 0])
        #expect(scene.primitives.map(\.scrollGroup) == [groups[0], groups[1], groups[0], 0, groups[2], 0])
        #expect([scene.primitives[0].streamID, scene.primitives[3].streamID] == [0, 1])
    }

    @Test func movedDrawingClipsInItsOwnCoordinates() async {
        let scene = await render(Canvas(size: Size2D(width: 100, height: 50)) { _, out in
            out.translated(by: Point2D(x: 50, y: 0), clip: rect(0, 0, 10, 10)) { out in
                out.circle(rect(0, 0, 40, 40), fill: .cyan)
                out.emit(RenderPrimitive(frame: rect(0, 0, 40, 40), kind: .circle, clipRect: rect(5, 5, 40, 40)))
                out.text("hi", frame: rect(0, 0, 40, 40))
                out.transformed(id: "zoom", scale: 2) { $0.circle(rect(0, 0, 40, 40), fill: .cyan) }
            }
        })
        #expect(scene.primitives.map(\.clipRect) == [rect(50, 0, 10, 10), rect(55, 5, 5, 5), .infinite])
        #expect(scene.textRuns[0].clipRect == rect(50, 0, 10, 10))
        // The group zooms around the origin of the canvas. Only its window gets smaller.
        #expect(scene.transformRegions[0].clipRect == rect(50, 0, 10, 10))
        #expect(scene.transformRegions[0].frame == rect(0, 0, 100, 50))
    }

    @Test func textEnvironmentPropagates() async {
        let scene = await render(VStack {
            Text("a")
            Text("b").foregroundColor(.green)
            Text("c").multilineTextAlignment(.center)
        }
        .foregroundColor(.yellow)
        .font(.headline))
        #expect(scene.textRuns.map(\.color) == [.yellow, .green, .yellow])
        #expect(scene.textRuns.allSatisfy { $0.font == .headline })
        #expect(scene.textRuns.map(\.alignment) == [.leading, .leading, .center])
    }

    @Test func chamferReshapesOwnBackgroundOrDrawsOutline() async {
        let reshaped = await render(Text("x").padding(4).background(.surface).chamfer(6, border: .cyan, borderWidth: 1))
        let background = reshaped.primitives[0]
        #expect(background.kind == .chamferRect)
        #expect(background.frame == rect(0, 0, 16, 24))
        #expect(background.cornerRadius == 6)
        #expect(background.borderColor == .cyan)
        #expect(background.fill == .surface)

        let outline = await render(block(20, 20).padding(2).chamfer(8, border: .magenta, borderWidth: 2))
        #expect(outline.primitives.map(\.kind) == [.roundedRect, .chamferRect])
        #expect(outline.primitives[1].frame == rect(0, 0, 24, 24))
        #expect(outline.primitives[1].fill == .clear)
    }

    @Test func borderGlowAndOpacity() async {
        let scene = await render(block(10, 10)
            .border(.cyan, width: 2, cornerRadius: 3)
            .glow(.magenta, radius: 12)
            .opacity(0.5)
            .opacity(0.5))
        #expect(scene.primitives.map(\.kind) == [.roundedRect, .roundedRect, .roundedRect])
        let glow = scene.primitives[0]
        #expect(glow.glowRadius == 12 && glow.borderColor == .magenta && glow.fill == .clear)
        let border = scene.primitives[2]
        #expect(border.borderWidth == 2 && border.borderColor == .cyan && border.cornerRadius == 3)
        #expect(scene.primitives.allSatisfy { $0.opacity == 0.25 })
    }
}
