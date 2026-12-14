import Testing
@testable import Swiftal
@Test func coreSmoke() {
    let stream = GPURingStream(capacity: 8, minValue: 0, maxValue: 100)
    stream.push(50)
    #expect(stream.snapshotNormalized().values == [0.5])
}
