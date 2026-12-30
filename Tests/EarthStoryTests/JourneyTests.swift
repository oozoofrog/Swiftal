import Testing
import Swiftal
@testable import EarthStory

@Suite("EarthStory")
struct JourneyTests {
    @Test func timeline() {
        let events = Moment.all
        #expect(events.count == 48)
        #expect(Moment.eras.count * Moment.perEra == events.count)
        #expect(Set(events.map(\.title)).count == events.count)
        #expect(events.first?.age == 4_540_000_000)
        #expect(events.first?.compressedTime == "1월 1일 0시 0분")
        #expect(events.last?.date == "2026년 12월 29일")
        #expect(events.last?.age == 0)
        for (a, b) in zip(events, events.dropFirst()) { #expect(a.age > b.age) }
        for event in events {
            #expect((-90...90).contains(event.site.lat))
            #expect((-180...180).contains(event.site.lon))
            #expect(!event.overview.isEmpty && !event.detail.isEmpty)
            #expect(event.overview != event.detail)
            #expect(event.answer != event.distractor && !event.question.isEmpty)
            #expect(!event.source.isEmpty && !event.compressedTime.isEmpty)
            #expect(events.indices.contains(event.related))
            #expect(events[event.related].title != event.title)
            #expect(!event.connection.isEmpty && !event.clue.isEmpty)
        }
    }

    @Test func cameraRoundTrip() throws {
        let rect = Rect2D(x: 82, y: 18, width: 705, height: 485)
        for center in [Site(0, 0), Site(25, 178), Site(-35, -179), Site(90, 0), Site(-90, 40)] {
            for zoom: Float in [1, 1.4, 3] {
                let camera = Projection(Globe(center: center, zoom: zoom), in: rect)
                let origin = try #require(camera.project(center))
                #expect(abs(origin.x - rect.midX) < 0.01 && abs(origin.y - rect.midY) < 0.01)
                #expect(camera.project(Site(-center.lat, Globe.wrapped(center.lon + 180))) == nil)
                for event in Moment.all {
                    guard let p = camera.project(event.site) else { continue }
                    let x = (p.x - rect.midX) / camera.radius
                    let y = (rect.midY - p.y) / camera.radius
                    let actual = camera.unproject(x: x, y: y, z: max(0, 1 - x*x - y*y).squareRoot())
                    #expect(abs(actual.lat - event.site.lat) < 0.02)
                    #expect(abs(Globe.wrapped(actual.lon - event.site.lon)) < 0.02)
                }
            }
        }
    }

    @Test func hitAllVisiblePins() throws {
        let rect = Rect2D(x: 0, y: 0, width: 580, height: 510)
        for (i, event) in Moment.all.enumerated() {
            let camera = Projection(Globe(center: event.site), in: rect)
            for detail in [false, true] {
                let pins = camera.pins(selected: i, detail: detail)
                #expect(pins.first?.index == i)
                for pin in pins { #expect(camera.hit(pin.point, selected: i, detail: detail) == pin.index) }
            }
            #expect(camera.hit(.zero, selected: i) == nil)
        }
    }

    @Test func dateLineAndAutomaticCamera() {
        let from = Site(-45, 179)
        let to = Site(45, -179)
        let mid = Globe.travel(from: from, to: to, progress: 0.5)
        #expect(mid.center == Site(0, -180))
        #expect(Globe.travel(from: from, to: to, progress: 1).center == to)
        #expect(Globe.travel(from: to, to: from, progress: 0.5).center == mid.center)
        var s = Journey()
        let source = s.target
        s.toggleTravel()
        s.tick(seconds: Journey.secondsPerSide)
        s.tick(seconds: Journey.secondsPerSide)
        #expect(s.inFlight && s.index == 1)
        s.tick(seconds: 0.5)
        let position = s.globe.center
        #expect(position != source && position != s.target)
        s.pause()
        s.tick()
        #expect(!s.inFlight && !s.playing && s.globe.center == position)
        s.reduceMotion = true
        s.toggleTravel()
        s.tick(seconds: Journey.secondsPerSide)
        s.tick(seconds: Journey.secondsPerSide)
        #expect(!s.inFlight && s.index == 2 && s.globe.center == s.target)
    }

    @Test func offlineResource() throws {
        let relief = try #require(Relief.shared)
        for p in [Site(35, -111), Site(28, 14), Site(-25, 133), Site(38, 127)] {
            #expect(relief.isLand(p))
        }
        for p in [Site(0, 0), Site(0, -170), Site(30, -35), Site(-25, 67)] {
            #expect(!relief.isLand(p))
        }
        let a = relief.render(Globe(center: Site(0, 0)), width: 99, height: 77)
        let b = relief.render(Globe(center: Site(20, 156)), width: 99, height: 77)
        #expect(a.count == 99 * 77 * 4)
        #expect(a != b)
        #expect(stride(from: 3, to: a.count, by: 4).allSatisfy { a[$0] == 255 })
    }

    @Test func playbackAndQuizzes() {
        var s = Journey()
        s.toggleTravel()
        for index in Moment.all.indices {
            #expect(s.index == index && !s.detail)
            s.tick(seconds: Journey.secondsPerSide)
            #expect(s.index == index && s.detail && s.playing)
            s.tick(seconds: Journey.secondsPerSide)
        }
        #expect(!s.playing && s.detail && s.index == Journey.last)
        #expect(s.seen.count == Moment.all.count)
        s.toggleTravel()
        #expect(s.playing && s.index == 0)
        for i in Moment.all.indices {
            s.visit(i)
            #expect(!s.playing && !s.detail && s.globe.center == s.target)
            #expect(s.choices[s.correctChoice] == s.moment.answer)
            s.answer(1 - s.correctChoice)
            #expect(s.detail && !s.solved.contains(i))
            s.answer(s.correctChoice)
            s.answer(s.correctChoice)
            #expect(s.solved.count == i + 1)
        }
        s.visit(-1)
        #expect(s.index == 0 && s.solved.contains(0))
        s.visit(999)
        #expect(s.index == Journey.last)
    }

    @Test func randomVisitsAndScrubbing() {
        var s = Journey()
        for _ in 1...Journey.last { s.surprise() }
        #expect(s.seen.count == Moment.all.count)
        let size = Size2D(width: 310, height: 44)
        for i in Moment.all.indices {
            let p = Point2D(x: Journey.mark(i, width: size.width), y: 18)
            var event = PointerEvent(phase: .changed, location: p)
            event.localLocation = p
            event.nodeSize = size
            s.scrub(event)
            #expect(s.index == i && s.preview)
            event.phase = .ended
            s.scrub(event)
            #expect(!s.preview && s.index == i)
        }
    }
}
