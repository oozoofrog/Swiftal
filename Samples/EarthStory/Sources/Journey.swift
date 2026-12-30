import Foundation
import Swiftal

extension Moment {
    /// An analogy, not a recalibration of the geological or archaeological dates.
    var compressedTime: String {
        let year = 365 * 86_400.0
        let left = age / Self.all[0].age * year
        if left <= 0 { return "12월 31일 자정 도착" }
        if left < 1 { return "자정 \(max(1, Int((left * 1_000).rounded())))밀리초 전" }
        if left < 60 { return "자정 \(Int(left.rounded()))초 전" }
        let elapsed = max(0, Int(year - left))
        let lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        var day = elapsed / 86_400
        var month = 1
        while day >= lengths[month - 1] {
            day -= lengths[month - 1]
            month += 1
        }
        let hour = elapsed / 3600 % 24, minute = elapsed / 60 % 60
        return "\(month)월 \(day + 1)일 \(hour)시 \(minute)분"
    }
}

struct Journey: Sendable {
    static let last = Moment.all.count - 1
    static let secondsPerSide: Double = 10
    var index = 0
    var detail = false
    var listEra: Int?
    var solved = Set<Int>()
    var seen: Set<Int> = [0]
    var guess: Int?
    var globe = Globe(center: Relief.timeline[0].guide.center)
    var playing = false
    var elapsed: Double = 0
    var reduceMotion = false {
        didSet {
            guard reduceMotion != oldValue else { return }
            if exploring {
                following = false
                catchUp = nil
                if terrainFraction >= 0.5 { terrainIndex = min(limit, position + 1) }
                terrainFraction = 0
                elapsed = 0
            } else if inFlight {
                departure = nil
                globe = Globe(center: target)
            }
        }
    }
    private var departure: Site?
    var inFlight: Bool { departure != nil }
    var scrubbing = false
    private var drag: Drag?
    private struct Drag: Sendable {
        let origin: Point2D
        let globe: Globe
        var moved = false
    }

    // The terrain timeline has its own position, independent of the story
    // and quiz progress. Scrubbing it preserves the viewing direction.
    private(set) var terrainIndex: Int?
    private(set) var comparing = false
    private var returnView: (globe: Globe, comparing: Bool)?
    var exploring: Bool { terrainIndex != nil }
    private(set) var terrainFraction = 0.0
    private(set) var rate: Double = 1
    private(set) var fps = 60
    var terrain: Relief { Relief.timeline[terrainIndex ?? Relief.closest(to: moment.age)] }
    var currentFrame: TerrainFrame {
        if let terrainIndex { return TerrainFrame(index: terrainIndex, fraction: Float(terrainFraction)) }
        let end = Relief.closest(to: moment.age)
        if inFlight && index > 0 {
            let start = Relief.closest(to: Moment.all[index-1].age)
            let t = elapsed*elapsed*(3-2*elapsed)
            let p = Double(start) + Double(end-start)*t
            return TerrainFrame(index: Int(p), fraction: Float(p - floor(p)))
        }
        return TerrainFrame(index: end)
    }
    var displayedFrame: TerrainFrame { comparing ? TerrainFrame(index: Self.lastMap) : currentFrame }
    var visibleMap: Relief { displayedFrame.first }
    var reading: String { displayedFrame.observation(at: globe.center) }
    var markers: Markers { exploring || inFlight ? .hidden : visibleMap.markers(for: moment) }
    var continuous: Bool { playing && (inFlight || (exploring && !reduceMotion)) }
    mutating func changeRate() { rate = rate == 1 ? 2 : (rate == 2 ? 0.5 : 1) }
    mutating func changeFPS() { fps = fps == 60 ? 30 : 60 }

    // A slow, optional camera path. These are viewing directions, separate
    // from the geological data. Interpolate in the same time coordinate as
    // the globe so a scrub lands on exactly the same view as live playback.
    private static let tour: [(index: Int, center: Site)] = {
        let stops: [(Double, Site)] = [
            (4540, Site(18, 24)), (1800, Site(-5, -73)), (1450, Site(0, -110)),
            (950, Site(4, 140)), (635, Site(6, 165)), (510, Site(-30, 172)),
            (385, Site(-25, 25)), (250, Site(2, 9)), (175, Site(15, -22)),
            (110, Site(-19, -14)), (95, Site(-19, -14)), (65, Site(-14, 73)),
            (35, Site(20, 77)), (15, Site(7, 92)), (0.3, Site(32, 124)),
            (0.06, Site(58, -165)), (0.03, Site(58, -95)),
            (0.0175, Site(65.8, -169)), (0.005, Site(2, 107)), (0, Site(17, 115))
        ]
        return stops.map { (Relief.closest(to: $0.0 * 1_000_000), $0.1) }
    }()

    static func tourCenter(at progress: Double) -> Site {
        for (a, b) in zip(tour, tour.dropFirst()) where progress < Double(b.index) {
            let f = (progress - Double(a.index)) / Double(max(1, b.index - a.index))
            return Globe.travel(from: a.center, to: b.center, progress: Float(f)).center
        }
        return tour.last!.center
    }

    private(set) var following = false
    private var catchUp: (from: Site, elapsed: Double)?

    mutating func toggleFollowing() {
        guard exploring && !reduceMotion else { return }
        following.toggle()
        catchUp = following && playing ? (globe.center, 0) : nil
        followCamera()
    }

    private mutating func followCamera(seconds: Double = 0) {
        guard following else { return }
        let to = Self.tourCenter(at: Double(position) + terrainFraction)
        if var start = catchUp {
            start.elapsed += seconds
            globe.center = Globe.travel(from: start.from, to: to, progress: Float(start.elapsed)).center
            catchUp = start.elapsed < 1 ? start : nil
        } else {
            globe.center = to
        }
    }

    var target: Site {
        if exploring { return terrain.guide.center }
        let layer = comparing ? Relief.timeline[Self.lastMap] : terrain
        return layer.markers(for: moment).site(index, selected: index) ?? layer.guide.center
    }
    static var lastMap: Int { Relief.timeline.count - 1 }
    var position: Int { terrainIndex ?? index }
    var limit: Int { exploring ? Self.lastMap : Self.last }
    var interval: Double { exploring ? (reduceMotion ? 2.5 : 0.8)/rate : Self.secondsPerSide }
    var activeChapter: Int { exploring ? terrain.chapter : (listEra ?? era) }
    var closestStory: Int {
        let age = Double(currentFrame.age)
        return Moment.all.indices.min {
            abs(Moment.all[$0].age - age) < abs(Moment.all[$1].age - age)
        } ?? index
    }

    mutating func center() {
        pause()
        following = false
        catchUp = nil
        globe = Globe(center: target)
    }

    mutating func toggleComparison() {
        guard terrain.age != 0 else { return }
        pause()
        comparing.toggle()
    }

    mutating func toggleExploration() {
        pause()
        following = false
        catchUp = nil
        terrainFraction = 0
        drag = nil
        listEra = nil
        if exploring {
            terrainIndex = nil
            comparing = returnView?.comparing ?? false
            globe = returnView?.globe ?? Globe(center: target)
            returnView = nil
        } else {
            returnView = (globe, comparing)
            comparing = false
            terrainIndex = Relief.closest(to: moment.age)
        }
    }

    mutating func explore(yearsAgo: Double) {
        let frame = Relief.closest(to: yearsAgo)
        terrainIndex = frame
        visit(closestStory)
        toggleExploration()
        seek(frame)
        center()
    }

    mutating func seek(_ number: Int) {
        if exploring {
            pause()
            drag = nil
            comparing = false
            terrainFraction = 0
            terrainIndex = max(0, min(Self.lastMap, number))
            catchUp = nil
            followCamera()
        } else { visit(number) }
    }

    var moment: Moment { Moment.all[index] }
    var era: Int { index / Moment.perEra }
    var preview: Bool { scrubbing || drag?.moved == true || inFlight }
    var correctChoice: Int { (index &* 37 + index / 3 + index / 7) & 1 }
    var choices: [String] {
        correctChoice == 0 ? [moment.answer, moment.distractor] : [moment.distractor, moment.answer]
    }

    mutating func pause() {
        playing = false
        elapsed = 0
        departure = nil
    }

    mutating func visit(_ number: Int) {
        pause()
        following = false
        catchUp = nil
        terrainIndex = nil
        terrainFraction = 0
        returnView = nil
        comparing = false
        index = max(0, min(Self.last, number))
        seen.insert(index)
        detail = false
        guess = nil
        listEra = nil
        drag = nil
        globe = Globe(center: target)
    }

    mutating func chapter(_ id: Int) {
        let page = max(0, min(Moment.eras.count - 1, id))
        if exploring {
            seek(Relief.closest(to: Double(Relief.chapters[page].age)))
            if !following { center() }
        } else if listEra != nil { listEra = page }
        else { visit(page * Moment.perEra) }
    }

    mutating func surprise() {
        let remaining = Moment.all.indices.filter { !seen.contains($0) }
        let pool = remaining.isEmpty ? Moment.all.indices.filter { $0 != index } : remaining
        if let destination = pool.randomElement() { visit(destination) }
    }

    mutating func answer(_ choice: Int) {
        pause()
        guard !solved.contains(index), (0...1).contains(choice) else { return }
        guess = choice
        if choice == correctChoice { solved.insert(index) }
        else { detail = true }
    }

    mutating func toggleTravel() {
        if playing { pause(); return }
        comparing = false
        if exploring {
            if position == limit { seek(0) }
        } else if index == Self.last && detail { visit(0) }
        else {
            listEra = nil
            globe = Globe(center: target)
        }
        playing = true
    }

    mutating func tick(seconds: Double = 0.25) {
        guard playing else { return }
        guard seconds.isFinite && seconds > 0 else { return }
        if exploring {
            let progress = (reduceMotion ? elapsed / interval : terrainFraction) + seconds / interval
            let steps = Int(min(Double(limit - position), floor(progress + 1e-10)))
            terrainIndex = position + steps
            if position == limit {
                terrainFraction = 0
                catchUp = nil
                followCamera()
                pause()
                return
            }
            let remainder = max(0, progress - Double(steps))
            terrainFraction = reduceMotion ? 0 : remainder
            elapsed = remainder*interval
            followCamera(seconds: seconds)
            return
        }
        elapsed += seconds
        if let start = departure {
            globe = Globe.travel(from: start, to: target, progress: Float(elapsed))
            if elapsed >= 1 { departure = nil }
        }
        guard elapsed >= Self.secondsPerSide else { return }
        elapsed = 0
        if !detail { detail = true }
        else if index < Self.last {
            let start = globe.center
            visit(index + 1)
            if !reduceMotion && start != target {
                departure = start
                globe = Globe(center: start)
            }
            playing = true
        } else { pause() }
    }

    mutating func point(_ event: PointerEvent) {
        let p = event.localLocation
        let frame = Rect2D(origin: .zero, size: event.nodeSize)
        switch event.phase {
        case .began:
            pause()
            drag = Drag(origin: p, globe: globe)
        case .changed, .ended:
            guard var start = drag else { return }
            let dx = p.x - start.origin.x, dy = p.y - start.origin.y
            let camera = Projection(start.globe, in: frame, markers: markers)
            if dx*dx + dy*dy > 16 { start.moved = true }
            if start.moved {
                following = false
                catchUp = nil
                globe = start.globe.rotated(dx: dx, dy: dy, radius: camera.radius)
            } else if event.phase == .ended, let target = camera.hit(p, selected: index, detail: detail) {
                if target == index { detail.toggle(); listEra = nil }
                else { visit(target) }
            }
            drag = event.phase == .ended ? nil : start
        case .cancelled: drag = nil
        }
    }

    static func mark(_ number: Int, width: Float, last: Int = Self.last) -> Float {
        12 + Float(number) / Float(max(1, last)) * max(1, width - 24)
    }

    mutating func scrub(_ event: PointerEvent) {
        if event.phase != .cancelled {
            let progress = (event.localLocation.x - 12) / max(1, event.nodeSize.width - 24)
            let value = max(0, min(1, progress)) * Float(limit)
            if exploring && !reduceMotion && abs(value - value.rounded()) > 0.002 {
                seek(Int(value))
                terrainFraction = Double(value - floor(value))
                followCamera()
            } else {
                seek(Int(value.rounded()))
            }
        }
        scrubbing = event.phase == .began || event.phase == .changed
    }
}

final class Expedition: Sendable {
    static let initialSize = Size2D(width: 1280, height: 840)
    let state = Signal(Journey())
    let hover = Signal("")
    let surface = GlobeTexture()
    private let readEngine = Signal<@Sendable () -> SwiftalEngine?>({ nil })
    var viewport: Size2D { readEngine.value()?.viewport ?? Expedition.initialSize }
    var atlasHeight: Float {
        let size = viewport
        return min(508, size.width * 0.91 + 104, max(268, size.height * 0.46 + 48))
    }

    func attach(to engine: SwiftalEngine) {
        readEngine.value = { [weak engine] in engine }
    }

    func revealStory(_ showStory: Bool) {
        readEngine.peek()()?.setScrollOffsetY(showStory ? atlasHeight + 15 : 0)
    }

    func makeEngine() -> SwiftalEngine {
        let engine = SwiftalEngine(root: EarthStory(model: self), viewport: Self.initialSize, scale: 1, clearColor: ink)
        attach(to: engine)
        return engine
    }

    #if os(Windows)
    func makeHost() -> SwiftalWindowsHost {
        let host = SwiftalWindowsHost(engine: makeEngine())
        surface.target.value = host.textures
        host.displayTick = { [weak self] in self?.pulse() ?? 0 }
        return host
    }
    #endif

    func tick(seconds: Double = 0.25) {
        if state.peek().playing { state.update { $0.tick(seconds: seconds) } }
    }

    // Drive playback from elapsed monotonic time. One display callback after
    // suspension re-establishes the clock instead of skipping past a chapter.
    private let lastPulse = Signal<Double?>(nil)
    @discardableResult
    func pulse(now: Double = GPUMotionClock.now()) -> Int {
        let current = state.peek()
        guard current.playing else {
            if lastPulse.peek() != nil { lastPulse.value = nil }
            return 0
        }
        let rate = current.continuous ? current.fps : 0
        let delta = now - (lastPulse.peek() ?? now)
        guard delta > 0, delta < 0.5 else { lastPulse.value = now; return rate }
        guard current.continuous || delta >= 0.24 else { return 0 }
        lastPulse.value = now
        tick(seconds: min(current.continuous ? 0.1 : 0.30, delta))
        let next = state.peek()
        return next.continuous ? next.fps : 0
    }

    func setReduceMotion(_ enabled: Bool) {
        guard state.peek().reduceMotion != enabled else { return }
        resetClock()
        state.update { $0.reduceMotion = enabled }
    }

    func resetClock() { lastPulse.value = nil }
}
