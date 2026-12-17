#if os(macOS) || os(iOS)
import CoreGraphics
import Foundation
import Testing
@testable import SwiftalPreview

struct LiveTouchTests {
    let bounds = CGRect(x: 0, y: 0, width: 390, height: 800)
    let image = CGSize(width: 600, height: 400)
    let center = CGPoint(x: 195, y: 400)

    @Test func tapIsSentOnlyAfterReleaseInsideTheImage() throws {
        var touch = try #require(LiveTouch(at: center, time: 0, pixels: image, bounds: bounds))
        let jitter = touch.move(to: CGPoint(x: 197, y: 398), time: 0.1)
        #expect(jitter.isEmpty)
        let tap = touch.move(to: center, time: 0.2, end: true)
        #expect(tap.map(\.kind) == [.down, .up])
        #expect(tap.first?.x == 0.5 && tap.first?.y == 0.5)
        let first = try #require(tap.first)
        let data = try JSONEncoder().encode(first)
        let event = try JSONDecoder().decode(LiveEvent.self, from: data)
        #expect(event.kind == .down && event.x == 0.5 && event.y == 0.5)
    }

    @Test func scrollCannotBecomeClickOrDragAfterPausing() throws {
        var touch = try #require(LiveTouch(at: center, time: 0, pixels: image, bounds: bounds))
        let start = touch.move(to: CGPoint(x: 195, y: 370), time: 0.08)
        #expect(start.map(\.kind) == [.scroll])
        #expect(start.first?.dy == -30)
        let finish = touch.move(to: CGPoint(x: 195, y: 365), time: 1, end: true)
        #expect(finish.map(\.kind) == [.scroll])
        #expect(finish.first?.dy == -5)
    }

    @Test func heldMovementDragsAndInterruptionReleasesExactlyOnce() throws {
        var touch = try #require(LiveTouch(at: center, time: 0, pixels: image, bounds: bounds))
        let start = touch.move(to: CGPoint(x: 240, y: 400), time: 0.5)
        #expect(start.map(\.kind) == [.down, .drag])
        let interrupted = touch.cancel()
        #expect(interrupted.map(\.kind) == [.up, .leave])
        let late = touch.move(to: center, time: 0.6, end: true)
        #expect(late.isEmpty)
        let duplicate = touch.cancel()
        #expect(duplicate.isEmpty)
    }

    @Test func letterboxAndOutsideTouchesDoNothingInEitherOrientation() throws {
        #expect(LiveTouch(at: CGPoint(x: 195, y: 250), time: 0, pixels: image, bounds: bounds) == nil)
        let horizontal = CGRect(x: 0, y: 0, width: 800, height: 390)
        #expect(LiveTouch(at: CGPoint(x: 50, y: 195), time: 0, pixels: image, bounds: horizontal) == nil)
        #expect(LiveTouch(at: center, time: 0, pixels: .zero, bounds: bounds) == nil)
        var touch = try #require(LiveTouch(at: center, time: 0, pixels: image, bounds: bounds))
        let exit = touch.move(to: CGPoint(x: 195, y: 260), time: 0.1)
        #expect(exit.isEmpty)
        let reentry = touch.move(to: center, time: 0.3, end: true)
        #expect(reentry.isEmpty)
    }
}
#endif
