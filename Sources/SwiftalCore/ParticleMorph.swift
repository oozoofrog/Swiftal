/// A reusable correspondence between two ordered clouds. Both legs travel
/// forward in time. The same instance draws each pair throughout the loop.
public struct ParticleMorph: Equatable, Sendable {
    public enum Split: Int, Sendable, CaseIterable { case strokes, burst, wind }
    public enum Motion: Int, Sendable, CaseIterable { case orbit, vortex, wave, freeFlight }
    public enum Gather: Int, Sendable, CaseIterable { case strokes, together, spring }

    public struct Style: Equatable, Sendable {
        public var split: Split
        public var motion: Motion
        public var gather: Gather

        public init(split: Split = .strokes, motion: Motion = .orbit, gather: Gather = .strokes) {
            self.split = split
            self.motion = motion
            self.gather = gather
        }
    }

    /// Seconds at normal speed. Each leg starts with a readable hold.
    public struct Timing: Equatable, Sendable {
        public let hold, split, travel, gather: Double
        public var legDuration: Double { hold + split + travel + gather }

        public init(hold: Double = 1.25, split: Double = 1.25, travel: Double = 2.25, gather: Double = 1.25) {
            func duration(_ seconds: Double, minimum: Double = 0.01) -> Double {
                seconds.isFinite ? min(86400, max(minimum, seconds)) : 1
            }
            self.hold = duration(hold, minimum: 0)
            self.split = duration(split)
            self.travel = duration(travel)
            self.gather = duration(gather)
        }
    }

    package struct Pair: Equatable, Sendable {
        let source, target: SIMD4<Float>
    }

    package struct Weights: Equatable, Sendable {
        package var split, motion, gather: SIMD4<Float>
        init(_ style: Style) {
            func unit(_ index: Int) -> SIMD4<Float> {
                var v = SIMD4<Float>.zero
                v[index] = 1
                return v
            }
            split = unit(style.split.rawValue)
            motion = unit(style.motion.rawValue)
            gather = unit(style.gather.rawValue)
        }
    }

    package let pairs: [Pair]
    package let extent: SIMD2<Float>
    public var count: Int { pairs.count }
    public let timing: Timing
    public private(set) var style: Style
    public private(set) var speed: Double = 1
    public var color = ColorRGBA(hex: 0x54dcff)
    public var accent = ColorRGBA(hex: 0xffcb84)
    /// Disc radius in canvas points. Set to zero for automatic sizing.
    public var radius: Float = 0
    public var turns: Float = 1.25
    public var spread: Float = 1
    public var stagger: Float = 0.58
    public var elasticity: Float = 1
    private var anchor: Double
    private var offset: Double = 0
    private var previous: Weights
    private var changeStart: Double = 0
    private var blendDuration: Double = 0

    public init(from source: ParticleCloud, to target: ParticleCloud, style: Style = .init(),
                timing: Timing = .init(), seed: UInt32 = 1, startTime: Double = GPUMotionClock.now()) {
        self.style = style
        self.timing = timing
        previous = Weights(style)
        anchor = startTime.isFinite ? startTime : 0
        let a = source.points, b = target.points
        let n = a.isEmpty || b.isEmpty ? 0 : max(a.count, b.count)
        var size = SIMD2<Float>(repeating: 1)
        var state = seed
        func sample(_ points: [SIMD2<Float>], _ i: Int) -> SIMD4<Float> {
            let index = i * points.count / n
            let p = points[index]
            size.x = max(size.x, abs(p.x))
            size.y = max(size.y, abs(p.y))
            state = state &* 1664525 &+ 1013904223
            return SIMD4(p.x, p.y, Float(index) / Float(max(1, points.count - 1)), Float(state >> 8) / 16777216)
        }
        pairs = (0..<n).map { Pair(source: sample(a, $0), target: sample(b, $0)) }
        extent = size
    }

    /// Crossfade trajectories. Repeated edits pick up the intermediate mixture.
    public mutating func transition(to next: Style, at time: Double = GPUMotionClock.now(), duration: Double = 0.35) {
        guard time.isFinite else { return }
        previous = weights(at: time)
        changeStart = time
        blendDuration = duration.isFinite ? max(0, duration) : 0
        style = next
    }

    package func weights(at time: Double) -> Weights {
        var result = Weights(style)
        guard blendDuration > 0 && time < changeStart + blendDuration else { return result }
        let x = Float(max(0, (time - changeStart) / blendDuration))
        let t = x*x*(3-2*x)
        result.split = previous.split + (result.split - previous.split) * t
        result.motion = previous.motion + (result.motion - previous.motion) * t
        result.gather = previous.gather + (result.gather - previous.gather) * t
        return result
    }

    package func isAnimating(at time: Double) -> Bool {
        count > 0 && (speed > 0 || (blendDuration > 0 && time < changeStart + blendDuration))
    }

    public mutating func restart(at time: Double = GPUMotionClock.now()) {
        guard time.isFinite else { return }
        anchor = time
        offset = 0
        blendDuration = 0
    }

    /// Zero pauses. Rebase first so speed edits cannot move the playhead.
    public mutating func setSpeed(_ value: Double, at time: Double = GPUMotionClock.now()) {
        guard value.isFinite && time.isFinite else { return }
        offset = elapsed(at: time)
        anchor = time
        speed = min(32, max(0, value))
    }

    private func elapsed(at time: Double) -> Double {
        let seconds = offset + max(0, time - anchor) * speed
        return seconds.isFinite ? seconds.truncatingRemainder(dividingBy: 2 * timing.legDuration) : 0
    }

    // Keep the playhead in Double until after reduction to avoid the 256 s shader clock wrap.
    package func phase(at time: Double) -> SIMD4<Float> {
        let seconds = elapsed(at: time)
        let reverse = seconds >= timing.legDuration
        let t = seconds - (reverse ? timing.legDuration : 0) - timing.hold
        func progress(_ value: Double) -> Float { Float(min(1, max(0, value))) }
        return [progress(t / timing.split), progress(t / (timing.split + timing.travel + timing.gather)),
                progress((t - timing.split - timing.travel) / timing.gather), reverse ? 1 : 0]
    }
}

// A circle batch occupies one paint slot regardless of the number of samples.
// Bit 2 is otherwise only interpreted on glass panels.
extension RenderPrimitive {
    package static let morphBit: UInt8 = 4
    package var isMorph: Bool { kind == .circle && styleFlags & Self.morphBit != 0 }
}
