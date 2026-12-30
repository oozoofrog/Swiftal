import Foundation
import Swiftal
import Testing
@testable import EarthStory

@Suite("EarthStory paleogeography")
struct PaleogeographyTests {
    private func map(_ years: Double) -> Relief {
        Relief.timeline[Relief.closest(to: years)]
    }

    @Test func gridsAreOfflineAndOrdered() throws {
        let maps = Relief.timeline
        try #require(maps.count == 159)
        #expect(maps.first?.age == 4_540_000_000)
        #expect(maps.last?.age == 0)
        #expect(maps.allSatisfy { $0.available })
        for (i, frame) in maps.enumerated() {
            #expect(Relief.closest(to: Double(frame.age)) == i)
            if i > 0 { #expect(frame.age < maps[i-1].age) }
            #expect(!frame.guide.title.isEmpty && !frame.date.isEmpty && !frame.credit.isEmpty)
        }
        for chapter in Relief.chapters { #expect(map(Double(chapter.age)).age == chapter.age) }
        #expect(map(9_000_000_000).age == 4_540_000_000)
        #expect(map(-1).age == 0)
        #expect(map(252_000_000).age == 250_000_000)
        #expect(map(3_200_000).age == 5_000_000)
        #expect(map(51_200).age == 50_000)
        #expect(map(14_400).age == 15_000)
        #expect(map(9_425).age == 10_000)
        #expect(map(5_225).age == 5_000)
        #expect(map(390_000_000).date == "3억 9천만 년 전")
        #expect(map(2_500).date == "2,500년 전")
        #expect(map(0).date == "현재")
    }

    @Test func rejectsIncompleteOrUnknownGrids() {
        for bytes in [Data(), Data("ESG0".utf8), Data("ESG2".utf8),
                      Data("ESG2".utf8) + Data(repeating: 0xFF, count: 12),
                      Data("ESG2".utf8) + Data([1,0,0,0,0,0,0,0,104,1,0,0,128])] {
            #expect(Relief.decode(bytes) == nil)
        }
    }

    @Test func landBridgesAndSeafloor() {
        let pangea = map(250_000_000), glacial = map(20_000), modern = map(0)
        let atlantic = Site(-25, -15)
        #expect(pangea.isLand(atlantic))
        #expect(!map(65_000_000).isLand(atlantic))
        #expect(!modern.isLand(atlantic))
        for site in [Site(0, 105), Site(65.8, -169), Site(54, 3)] {
            #expect(glacial.isLand(site))
            #expect(!map(10_000).isLand(site))
            #expect(!modern.isLand(site))
            #expect(glacial.observation(at: site) != modern.observation(at: site))
        }
        let hudson = Site(60, -85)
        #expect(glacial.isGlaciated(hudson))
        #expect(!map(2_500).isGlaciated(hudson))
        #expect(!modern.isLand(hudson))
    }

    @Test func projectionAtPolesAndDateLine() {
        for frame in Relief.timeline {
            for lat: Float in [-90, -40, 0, 60, 90] {
                let east = frame.observation(at: Site(lat, 180))
                #expect(east == frame.observation(at: Site(lat, -180)))
            }
            let pixels = frame.render(Globe(center: Site(90, 180)), width: 21, height: 21)
            #expect(pixels.count == 21 * 21 * 4)
            #expect(stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 })
        }
        let camera = Globe(center: Site(8, 8))
        let ages: [Double] = [4_540_000_000, 4_500_000_000, 4_400_000_000, 635_000_000,
                              510_000_000, 250_000_000, 200_000_000, 65_000_000, 20_000, 0]
        let renders = ages.map { Data(map($0).render(camera, width: 45, height: 45)) }
        #expect(Set(renders).count == ages.count)
    }

    @Test func storiesUseOnlyContemporarySites() throws {
        var journey = Journey()
        let bounds = Rect2D(x: 3, y: 7, width: 360, height: 300)
        for index in Moment.all.indices {
            journey.visit(index)
            let camera = Projection(journey.globe, in: bounds, markers: journey.markers)
            let pins = camera.pins(selected: index)
            if index < 6 {
                #expect(pins.isEmpty)
                #expect(camera.annotation(selected: index, detail: false) == nil)
                #expect(camera.annotation(selected: index, detail: true)?.lens != nil)
            } else if (6...12).contains(index) {
                try #require(pins.count == 1)
                #expect(journey.markers == .reconstructed(journey.globe.center))
                #expect(journey.globe.center != journey.moment.site)
                #expect(camera.hit(pins[0].point, selected: index) == index)
            } else if journey.terrain.age > 0 {
                #expect(journey.markers == .local)
                #expect(pins.count == 1)
            } else {
                #expect(journey.markers == .modern)
            }
            if journey.terrain.age > 0 {
                let camera = journey.globe
                journey.toggleComparison()
                #expect(journey.visibleMap.age == 0 && journey.markers == .modern)
                #expect(journey.globe == camera)
                journey.center()
                #expect(journey.globe.center == journey.moment.site)
            }
        }
    }

    @Test func terrainPlaybackAndReturn() {
        var s = Journey()
        s.visit(9)
        s.answer(s.correctChoice)
        s.detail = true
        s.globe.magnify(by: 1.6)
        let camera = s.globe
        s.toggleExploration()
        #expect(s.exploring && s.markers == .hidden)
        #expect(s.terrain.age == 250_000_000)
        s.toggleComparison()
        #expect(s.comparing && s.visibleMap.age == 0)
        s.seek(s.position+1)
        #expect(!s.comparing && s.visibleMap.age == 245_000_000 && s.globe == camera)
        s.chapter(7)
        #expect(s.visibleMap.age == 80_000)
        s.toggleTravel()
        let anchor = s.globe
        for i in (s.position+1)...s.limit {
            s.tick(seconds: s.interval)
            #expect(s.position == i && s.globe == anchor)
        }
        #expect(!s.playing && s.terrain.age == 0)
        s.toggleTravel()
        #expect(s.position == 0 && s.playing)
        s.toggleComparison()
        #expect(!s.playing)
        s.toggleExploration()
        #expect(!s.comparing && !s.exploring && s.index == 9 && s.globe == camera)
        #expect(s.detail && s.solved == [9] && s.seen == [0, 9])
        s.toggleComparison()
        s.center()
        let reference = s.globe
        s.toggleExploration()
        s.chapter(3)
        s.toggleExploration()
        #expect(s.comparing && s.globe == reference)
    }
}
