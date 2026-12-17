/// One changed contact. An ID is stable from began through ended or cancelled.
/// Coordinates are in points, with the origin at the top leading corner.
public struct TouchEvent: Sendable, Hashable {
    public let id: UInt64
    public var phase: PointerPhase
    /// Scene position, after display effects have been inverted by the host.
    public let location: Point2D
    /// Position relative to the receiving node, including scroll and transform corrections.
    public package(set) var localLocation: Point2D = .zero
    /// Scene displacement since the previous event for this ID. Zero on began.
    public package(set) var delta: Point2D = .zero
    public package(set) var nodeSize: Size2D = .zero
    /// Monotonic seconds supplied by the input source (UITouch.timestamp on iOS).
    public let timestamp: Double

    public init(id: UInt64, phase: PointerPhase, location: Point2D, timestamp: Double) {
        self.id = id
        self.phase = phase
        self.location = location
        self.timestamp = timestamp
    }
}
