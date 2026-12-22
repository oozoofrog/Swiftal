import Foundation
import QuartzCore
import SwiftalCore
import Testing

struct MotionClockTests {
    @Test func clockUsesMediaTimeWithoutOptIn() {
        #expect(abs(GPUMotionClock.now() - CACurrentMediaTime()) < 1)
        #expect(GPUMotionClock.displayTime(42) == 42)
    }

    // The timeline is fixed per process, so each case needs its own.
    #if os(macOS) && compiler(>=6.2)
    @Test func persistentTimelineIsFixedByTheFirstCall() async {
        await #expect(processExitsWith: .success) {
            GPUMotionClock.usePersistentTimeline()
            let start = GPUMotionClock.now()
            #expect(abs(start - Date().timeIntervalSinceReferenceDate) < 5)
            GPUMotionClock.usePersistentTimeline()
            let later = await Task.detached { GPUMotionClock.now() }.value
            #expect(later >= start && later - start < 5)
            #expect(abs(GPUMotionClock.displayTime(CACurrentMediaTime()) - later) < 5)
        }
    }

    @Test func lateOptInStopsTheProcessWithAMessage() async throws {
        let result = try #require(await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = GPUMotionClock.now()
            GPUMotionClock.usePersistentTimeline()
        })
        #expect(String(decoding: result.standardErrorContent, as: UTF8.self)
            .contains("Call GPUMotionClock.usePersistentTimeline() before the first use of GPUMotionClock"))
    }
    #endif
}
