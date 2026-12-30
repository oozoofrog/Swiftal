import Foundation
import Swiftal
import Testing
@testable import EarthStory

@Suite("EarthStory continental drift")
struct DriftTests {
    @Test func fieldsMatchReliefArchive() throws {
        let data = try #require(Relief.resource("Drift"))
        let fields = DriftField.fields
        #expect(fields.count == 151)
        #expect(fields.values.filter { $0.scale == 0 }.count == 18)
        #expect(fields.values.allSatisfy { $0.width * $0.width == $0.bytes.count })
        #expect(DriftField.decode(Data("ESF0".utf8)) == nil)
        #expect(DriftField.decode(data.prefix(25)) == nil)
        var damaged = data
        damaged[4] ^= 1
        #expect(DriftField.decode(damaged) == nil)
        damaged = data
        damaged[24] ^= 1
        #expect(DriftField.decode(damaged) == nil)
    }

    @Test func indiaTravelsNorthOnTheSphere() {
        let frame = TerrainFrame(index: Relief.closest(to: 50_000_000), fraction: 0.5)
        #expect(frame.age == 47_500_000)
        let site = Site(-7, 75)
        let velocity = frame.field.sample(site)
        let a = frame.endpoint(site, displacement: velocity, by: -0.5)
        let b = frame.endpoint(site, displacement: velocity, by: 0.5)
        #expect((4...5).contains(b.lat - a.lat))
        #expect((0.5...1.5).contains(b.lon - a.lon))
        let sample = frame.sample(site)
        #expect(abs(sample.level - (frame.first.sample(a).level + frame.last.sample(b).level)/2) < 0.001)
        #expect(frame.field.sample(Site(12, -180)) == frame.field.sample(Site(12, 180)))
        for lat: Float in [-90, -89, 0, 89, 90] {
            let result = frame.endpoint(Site(lat, 179.9), displacement: velocity, by: 1)
            #expect((-90...90).contains(result.lat) && (-180...180).contains(result.lon))
        }
    }

    /// Move both coastlines to the middle of each interval and compare them
    /// over equal-area weighted samples. A reversed rotation or latitude axis
    /// would increase the mismatch. The comparison measures spatial alignment.
    @Test func plateMotionAlignsLandAndSeaAcrossEveryInterval() {
        var count = 0
        for index in 0..<Journey.lastMap {
            let frame = TerrainFrame(index: index, fraction: 0.5)
            guard frame.field.scale > 0 else { continue }
            var fixed = 0.0, aligned = 0.0
            let width = frame.field.width
            let step = Float(360) / Float(width)
            for row in 0..<(width/2) {
                let lat = 90 - (Float(row)+0.5)*step
                let area = cos(Double(lat)*Double.pi/180)
                for column in 0..<width {
                    let site = Site(lat, (Float(column)+0.5)*step-180)
                    let velocity = frame.field.sample(site)
                    let a = frame.endpoint(site, displacement: velocity, by: -0.5)
                    let b = frame.endpoint(site, displacement: velocity, by: 0.5)
                    if frame.first.isLand(site) != frame.last.isLand(site) { fixed += area }
                    if frame.first.isLand(a) != frame.last.isLand(b) { aligned += area }
                }
            }
            #expect(aligned < fixed, "Land/sea overlap at \(frame.first.age) → \(frame.last.age)")
            count += 1
        }
        #expect(count == 133)
    }

    @Test func interpolatedIceEdgeRetreats() {
        let index = Relief.closest(to: 10_000)
        let site = Site(59.5, -95.5)
        let ice = (0...10).map { TerrainFrame(index: index, fraction: Float($0)/10).sample(site).ice }
        #expect(ice[0] == 1 && ice[10] == 0)
        #expect(ice[5] == 1 && ice[8] > 0 && ice[8] < 1)
        #expect(ice == ice.sorted(by: >))
    }

    @Test func endpointsAgreeAcrossAllMaps() {
        let site = Site(20, 54)
        for index in 0..<Journey.lastMap {
            let start = TerrainFrame(index: index, fraction: -1)
            let end = TerrainFrame(index: index, fraction: 1)
            let next = TerrainFrame(index: index + 1)
            let mid = TerrainFrame(index: index, fraction: 0.5)
            #expect(start.age > mid.age && mid.age > end.age)
            #expect(end.age == next.age && end.date == next.date)
            #expect(end.observation(at: site) == next.observation(at: site))
            #expect(end.sample(site).level == next.sample(site).level)
            #expect(mid.sample(site).level.isFinite)
            let constants = mid.uniforms(Globe(center: site), size: Expedition.initialSize)
            #expect(constants.count == 7 && constants[1].z == 0.5)
            #expect(constants.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite })
        }
    }

    @Test func speedAndDisplayRateAreIndependent() {
        for fps in [30, 60] {
            let expedition = Expedition()
            expedition.state.update {
                $0.explore(yearsAgo: 250_000_000)
                if fps == 30 { $0.changeFPS() }
                $0.toggleTravel()
            }
            for tick in 0...fps { #expect(expedition.pulse(now: Double(tick)/Double(fps)) == fps) }
            let state = expedition.state.peek()
            #expect(state.currentFrame.age == 243_750_000)
            #expect(abs(state.terrainFraction-0.25) < 0.00001)
            expedition.pulse(now: 10)
            #expect(expedition.state.peek().currentFrame.age == state.currentFrame.age)
            expedition.state.update { $0.changeRate() }
            expedition.tick(seconds: 0.2)
            #expect(expedition.state.peek().currentFrame.age == 241_250_000)
            expedition.state.update { $0.changeRate() }
            expedition.tick(seconds: 0.4)
            #expect(expedition.state.peek().currentFrame.age == 240_000_000)
            expedition.state.update { $0.pause() }
            let version = expedition.state.version
            #expect(expedition.pulse(now: 11) == 0 && expedition.state.version == version)
        }
    }

    @Test func scrubPauseCompareAndResume() {
        var s = Journey()
        s.explore(yearsAgo: 250_000_000)
        let size = Size2D(width: 920, height: 48)
        let x = Journey.mark(s.position, width: size.width, last: s.limit)
        let y = Journey.mark(s.position+1, width: size.width, last: s.limit)
        let p = Point2D(x: (x+y)/2, y: 16)
        var event = PointerEvent(phase: .ended, location: p)
        event.localLocation = p
        event.nodeSize = size
        s.scrub(event)
        let mid = s.displayedFrame
        #expect(abs(mid.fraction-0.5) < 0.0001 && !s.playing)
        s.toggleComparison()
        #expect(s.displayedFrame.age == 0 && s.currentFrame.age == mid.age)
        s.toggleComparison()
        s.toggleTravel()
        s.tick(seconds: s.interval * 0.25)
        s.pause()
        #expect(abs(s.terrainFraction-0.75) < 0.0001 && !s.playing)
        let age = s.currentFrame.age
        s.tick(seconds: 1)
        #expect(s.currentFrame.age == age)
        s.reduceMotion = true
        #expect(s.terrainFraction == 0 && s.currentFrame.age == 245_000_000)
        s.toggleTravel()
        s.tick(seconds: 1)
        #expect(!s.continuous && s.currentFrame.age == 245_000_000)
        s.tick(seconds: s.interval-1)
        #expect(s.currentFrame.age == 240_000_000)
    }

    @Test func optionalCameraIsContinuousAndDragTakesOver() {
        var s = Journey()
        s.explore(yearsAgo: 4_540_000_000)
        s.toggleFollowing()
        s.toggleTravel()
        var previous = s.globe.center
        var maxChange: Float = 0
        for _ in 0..<(s.limit*48) {
            s.tick(seconds: 1.0/60)
            let center = s.globe.center
            maxChange = max(maxChange, abs(center.lat - previous.lat),
                            abs(Globe.wrapped(center.lon - previous.lon)))
            previous = center
        }
        #expect(maxChange < 2 && s.globe.center == Site(17, 115))
        #expect(s.position == s.limit && !s.playing)
        s.seek(Relief.closest(to: 250_000_000))
        #expect(s.globe.center == Site(2, 9))
        var pointer = PointerEvent(phase: .began, location: .zero)
        pointer.nodeSize = Expedition.initialSize
        s.point(pointer)
        pointer.phase = .ended
        pointer.localLocation = Point2D(x: 50, y: 15)
        s.point(pointer)
        let snapshot = s.globe
        s.toggleTravel()
        s.tick(seconds: 2)
        #expect(!s.following && s.globe == snapshot)
        s.toggleFollowing()
        #expect(s.following && s.globe == snapshot)
        s.tick(seconds: 1)
        #expect(s.globe != snapshot)
        s.reduceMotion = true
        #expect(!s.following && !s.continuous)
    }
}
