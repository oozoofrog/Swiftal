#if os(Windows) || os(macOS)
import Foundation
import Swiftal
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@MainActor
func smokeCheck() throws {
    let model = Expedition()
    #if os(Windows)
    let host = model.makeHost()
    let engine = host.engine
    #else
    let engine = model.makeEngine()
    let renderer = try MetalBackgroundRenderer()
    #endif

    func render(_ name: String, into folder: String? = nil) throws {
        let scene = engine.buildSceneSync()
        precondition(!scene.hitRegions.isEmpty)
        if model.state.peek().listEra == nil {
            precondition(scene.primitives.contains { $0.kind == .image }, "Missing map")
        }
        #if os(Windows)
        let pixels = try host.renderOffscreen()
        #else
        let image = try renderer.renderOffscreen(scene: scene)
        guard let data = image.dataProvider?.data else { fatalError("Missing Metal pixels") }
        let pixels = [UInt8](data as Data)
        #endif
        let w = Int(scene.viewport.width), h = Int(scene.viewport.height)
        precondition(pixels.count == w*h*4)
        precondition(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] > 150 })
        if let dir = folder ?? ProcessInfo.processInfo.environment["EARTH_FRAMES"] {
            let path = URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(w)x\(h).bgra")
            try Data(pixels).write(to: path)
        }
        print("Verified \(name) at \(w)x\(h), \(scene.hitRegions.count) controls")
    }


    // Real hit regions, coordinate transforms and pointer capture on both desktop hosts.
    func bounds(_ id: String) -> Rect2D {
        let scene = engine.buildSceneSync()
        guard let node = scene.accessibilityNodes.first(where: { $0.identifier == id }) else {
            fatalError("Control not found: \(id)")
        }
        if node.scrollGroup != 0, let key = node.focusID { engine.setFocus(id: key) }
        let r = engine.viewRect(for: node.frame, group: node.scrollGroup)
        precondition(r.width > 0 && r.height > 0, "Hidden control \(id)")
        return r
    }
    func tap(_ id: String) {
        let r = bounds(id)
        let p = Point2D(x: r.midX, y: r.midY)
        precondition(engine.handleTap(at: p), "Tap failed: \(id)")
    }
    func point(_ phase: PointerPhase, _ p: Point2D) {
        precondition(engine.handlePointer(PointerEvent(phase: phase, location: p)), "Lost pointer \(phase)")
    }

    // Opt in to a full native frame sequence for reviewing all model ages
    // (roughly 650 MiB). Follow the guide between regions, then let the
    // ordinary Play control advance each consecutive frame at fixed bearing.
    if let directory = ProcessInfo.processInfo.environment["EARTH_TERRAIN_FRAMES"] {
        tap("explore")
        var region = ""
        for (i, map) in Relief.timeline.enumerated() {
            if map.guide.region != region {
                tap("region")
                if i < Journey.lastMap { tap("play") }
                region = map.guide.region
            }
            let state = model.state.peek()
            precondition(state.position == i && state.visibleMap.age == map.age)
            precondition(state.globe.center == map.guide.center)
            try render("earth-\(i)", into: directory)
            model.tick(seconds: state.interval)
        }
        precondition(!model.state.peek().playing)
        tap("explore")
    }

    try render("origin")
    let frame = bounds("globe")
    let center = Point2D(x: frame.midX, y: frame.midY)
    precondition(model.state.peek().visibleMap.molten)
    point(.began, center); point(.ended, center)
    precondition(model.state.peek().detail)
    try render("meteor")
    tap("macro")
    // The terrain toolbar, temporal scrubber and map cache must agree even
    // when only the age changes. All pins disappear during free exploration.
    tap("explore")
    precondition(model.state.peek().exploring && model.state.peek().markers == .hidden)
    tap("chapter-4")
    let atlasRail = bounds("timeline")
    func terrainMark(_ age: Double) -> Point2D {
        let i = Relief.closest(to: age)
        let x = Journey.mark(i, width: atlasRail.width, last: Journey.lastMap)
        return Point2D(x: atlasRail.x + x, y: atlasRail.midY)
    }
    point(.began, terrainMark(300_000_000))
    point(.changed, terrainMark(250_000_000))
    point(.ended, terrainMark(250_000_000))
    let pangea = model.state.peek()
    precondition(pangea.visibleMap.age == 250_000_000)
    try render("pangea")
    func mapKey() -> UInt32? {
        engine.buildSceneSync().primitives.first { $0.kind == .image }?.streamID
    }
    let original = mapKey()
    tap("compare")
    precondition(model.state.peek().visibleMap.age == 0 && mapKey() != original)
    precondition(model.state.peek().globe == pangea.globe)
    try render("today")
    tap("compare")
    tap("fps")
    tap("speed")
    precondition(model.state.peek().fps == 30 && model.state.peek().rate == 2)
    tap("follow")
    precondition(model.state.peek().following)
    tap("play")
    model.tick(seconds: pangea.interval/4)
    let halfway = model.state.peek().currentFrame
    precondition(halfway.age == 247_500_000 && halfway.fraction == 0.5)
    try render("drifting")
    tap("play")
    tap("compare")
    precondition(model.state.peek().displayedFrame.age == 0)
    tap("compare")
    precondition(model.state.peek().displayedFrame.age == halfway.age)
    tap("fps")
    tap("speed")
    tap("speed")
    precondition(model.state.peek().fps == 60 && model.state.peek().rate == 1)
    tap("play")
    model.tick(seconds: pangea.interval/2)
    precondition(model.state.peek().visibleMap.age == 245_000_000)
    tap("play")
    tap("follow")
    precondition(!model.state.peek().following)
    tap("chapter-5")
    tap("region")
    try render("rift")
    for (age, name) in [(1_000_000_000, "rodinia"), (635_000_000, "snowball"), (65_000_000, "india"),
                        (20_000, "ice"), (10_000, "sunda")] {
        point(.began, terrainMark(Double(age)))
        point(.ended, terrainMark(Double(age)))
        tap("region")
        precondition(model.state.peek().visibleMap.age == age)
        try render(name)
    }
    tap("explore")
    precondition(model.state.peek().index == 0 && !model.state.peek().exploring)
    tap("compare")
    precondition(model.state.peek().markers == .modern)
    tap("center")
    let camera = Projection(model.state.peek().globe, in: frame)
    let pin = camera.pins(selected: 0).first { $0.index != 0 }!
    point(.began, pin.point); point(.ended, pin.point)
    precondition(model.state.peek().index == pin.index)
    point(.began, center)
    let stop = Point2D(x: center.x + 142, y: center.y + 63)
    point(.changed, stop)
    try render("drag")
    point(.ended, stop)
    precondition(model.state.peek().globe.center != model.state.peek().target)
    tap("plus")
    precondition(model.state.peek().globe.zoom > 1)
    tap("minus")
    precondition(model.state.peek().globe.zoom == 1)
    precondition(engine.handleScroll(ScrollEvent(location: center, deltaY: 40)))
    try render("zoom")
    tap("center")
    precondition(model.state.peek().globe == Globe(center: model.state.peek().target))

    let rail = bounds("timeline")
    func mark(_ i: Int) -> Point2D {
        Point2D(x: rail.x + Journey.mark(i, width: rail.width), y: rail.midY)
    }
    point(.began, mark(0))
    point(.changed, mark(9))
    point(.ended, mark(7))
    precondition(model.state.peek().index == 7)
    tap("play")
    model.tick(seconds: Journey.secondsPerSide)
    precondition(model.state.peek().playing && model.state.peek().detail)
    try render("opabinia")
    model.tick(seconds: Journey.secondsPerSide)
    model.tick(seconds: 0.5)
    precondition(model.state.peek().inFlight)
    try render("flight")
    model.tick(seconds: 0.5)
    precondition(model.state.peek().globe.center == model.state.peek().target)
    tap("play")
    let version = model.state.version
    model.tick()
    precondition(!model.state.peek().playing && version == model.state.version)
    tap("prev")
    precondition(model.state.peek().index == 7 && !model.state.peek().detail)
    tap("end")
    tap("micro")
    precondition(model.state.peek().index == Journey.last && model.state.peek().detail)
    try render("seoul")
    tap("related")
    precondition(model.state.peek().index == 1)
    tap("related")
    precondition(model.state.peek().index == 47)
    tap("contents")
    try render("index")
    tap("page--1")
    tap("visit-40")
    precondition(model.state.peek().index == 40)
    tap("random")
    precondition(model.state.peek().index != 40)
    tap("start")

    // Exercise all stories through the same controls used in the app.
    for (i, moment) in Moment.all.enumerated() {
        if i % Moment.perEra == 0 { tap("chapter-\(i / Moment.perEra)") }
        else { tap("next") }
        let state = model.state.peek()
        precondition(state.index == i && !state.detail)
        let first = engine.buildSceneSync()
        precondition(first.textRuns.contains { $0.text == moment.overview })
        let key = first.primitives.first { $0.kind == .image }?.streamID
        precondition(key != nil)
        tap("answer-\(1 - state.correctChoice)")
        let detailed = engine.buildSceneSync()
        precondition(model.state.peek().detail)
        precondition(detailed.textRuns.contains { $0.text == moment.detail })
        precondition(detailed.textRuns.contains { $0.text == moment.clue })
        precondition(detailed.primitives.first { $0.kind == .image }?.streamID == key)
        tap("answer-\(state.correctChoice)")
        precondition(model.state.peek().solved.count == i + 1)
    }
    try render("complete")
    print("Verified all \(Moment.all.count) stories, lenses and quizzes")

    for size in [Size2D(width: 390, height: 844), Size2D(width: 320, height: 568),
                 Size2D(width: 844, height: 390), Size2D(width: 820, height: 1180),
                 Size2D(width: 1024, height: 768), Size2D(width: 1920, height: 1080)] {
        _ = engine.buildSceneSync(viewport: size)
        engine.setScrollOffsetY(0)
        model.state.update { $0.visit(7) }
        try render("fossil")
        tap("explore")
        tap("compare")
        precondition(model.state.peek().exploring && model.state.peek().comparing)
        tap("compare")
        try render("atlas")
        tap("explore")
        if size.width < 980 {
            tap("read")
            let offset = engine.scrollOffset(forRegion: "journey").y
            precondition(offset > 0, "Cannot reach story")
            tap("micro")
            try render("detail")
            tap("map")
            precondition(engine.scrollOffset(forRegion: "journey").y == 0)
            try render("lens")
            tap("contents")
            tap("page-1")
            tap("visit-16")
            precondition(model.state.peek().index == 16)
        }
    }
    print("EarthStory smoke test passed")
}
#if os(Windows)
private func beginPlayback(_ model: Expedition) {
    let options = ProcessInfo.processInfo.environment
    let age = Double(options["EARTH_AGE"] ?? "") ?? 250_000_000
    model.state.update {
        $0 = Journey()
        $0.explore(yearsAgo: age)
        if options["EARTH_CAMERA"] != "fixed" { $0.toggleFollowing() }
        if options["EARTH_SPEED"] == "2" { $0.changeRate() }
        if options["EARTH_FPS"] == "30" { $0.changeFPS() }
        $0.toggleTravel()
    }
}

/// Pipe consecutive 1280 × 840 BGRA frames to an encoder. A fixed simulation
/// step makes captures repeatable even when a slow consumer blocks the pipe.
@MainActor
func recordPlayback(_ host: SwiftalWindowsHost, model: Expedition) throws {
    beginPlayback(model)
    let fps = model.state.peek().fps
    let output = FileHandle.standardOutput
    var error: Error?
    _ = host.engine.buildSceneSync()
    try host.renderOffscreen { pixels in
        do { try output.write(contentsOf: Data(pixels)) }
        catch let writeError { error = writeError; return false }
        guard model.state.peek().playing else { return false }
        model.tick(seconds: 1 / Double(fps))
        _ = host.engine.buildSceneSync()
        return true
    }
    if let error { throw error }
}

/// Measure submitted frames in the real window. DXGI also reports the
/// number of display refreshes spanned by the presentation sequence when
/// flip-model frame statistics are available on the driver.
@MainActor
func measurePlayback(_ host: SwiftalWindowsHost, model: Expedition) throws {
    let environment = ProcessInfo.processInfo.environment
    let seconds = min(150, max(3, Double(environment["EARTH_SECONDS"] ?? "") ?? 10))
    if environment["EARTH_SIZE"] == "1080p" {
        host.engine.setViewport(Size2D(width: 1920, height: 1080), scale: 1)
    }
    beginPlayback(model)
    var times = [Double]()
    var stats = [(UInt32, UInt32)]()
    var revisions = Set<UInt64>()
    var start: Double?
    var ticks = 0
    let launch = GPUMotionClock.now()
    let tick = host.displayTick
    host.displayTick = {
        let now = GPUMotionClock.now()
        if now - launch > seconds + 8 || !model.state.peek().playing { return -1 }
        if let start, now >= start {
            if now-start >= seconds { return -1 }
            ticks += 1
        }
        return tick?() ?? 0
    }
    host.didPresent = { t, revision, count, refreshes in
        if start == nil { start = t + 1.5 }
        guard let start, t >= start else { return }
        times.append(t)
        revisions.insert(revision)
        if count != 0 { stats.append((count, refreshes)) }
    }
    defer { host.didPresent = nil; host.displayTick = tick }
    try host.run(title: "EarthStory · 재생 성능 측정")
    guard times.count > 2 else { print("Insufficient playback samples"); return }
    let gaps = zip(times.dropFirst(), times).map { ($0-$1)*1000 }.sorted()
    let fps = Double(gaps.count)/(times.last!-times.first!)
    func quantile(_ q: Double) -> Double { gaps[Int(Double(gaps.count-1)*q)] }
    print("GPU \(model.surface.accelerated), \(host.engine.viewport), cap \(model.state.peek().fps),",
          "ticks \(ticks), presentations \(times.count), revisions \(revisions.count)")
    print(String(format: "Presented %.2f fps, p50 %.2f ms, p95 %.2f ms, p99 %.2f ms, worst %.2f ms",
                 fps, quantile(0.5), quantile(0.95), quantile(0.99), quantile(1)))
    if let a = stats.first, let b = stats.last, b.1 > a.1, b.0 >= a.0 {
        print("DXGI \(b.0-a.0) presents in \(b.1-a.1) refresh intervals")
    }
}
#endif

#endif
