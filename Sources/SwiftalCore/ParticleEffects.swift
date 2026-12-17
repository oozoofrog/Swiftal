extension ParticleAttraction {
    /// Durations are in local seconds. Set speed before playback or call setSpeed(_:at:) in flight.
    public struct Timing: Equatable, Sendable {
        public var absorption = ParticleAttraction.absorptionDuration
        public var compression = ParticleAttraction.compressionDuration
        /// Time from release to the end of the orbit. Scales the lead-in as well.
        public var release = 0.65
        /// Preparation interval for the optional burst source, before pulseStart.
        public var launch = 1.08
        public var burst = ParticleAttraction.burstDuration
        public var speed = 1.0
        public var orbitSpeed = 1.0
        public var curve: GPUTimingCurve = .linear
        fileprivate var frozenAt: Double?
        public init() {}

        fileprivate var rate: Double { speed.isFinite ? max(0, speed) : 1 }
    }

    public enum Shape: Int, CaseIterable, Sendable {
        case automatic, circle, square, diamond, star
    }

    public struct Style: Equatable, Sendable {
        /// Relative number of cells, subject to the renderer's grid budget.
        public var density: Float = 1
        public var size: Float = 1
        public var opacity: Float = 1
        public var stretch: Float = 1
        public var brightness: Float = 1
        /// Alpha controls the blend with the sampled color.
        public var tint: ColorRGBA = .clear
        public var shape: Shape = .automatic
        public var seed: UInt32 = 0
        public init() {}
    }

    /// Offsets peak in flight and vanish at both endpoints. Distances are in points.
    public struct Animation: Equatable, Sendable {
        public var drift: SIMD2<Float> = .zero
        public var waveAmplitude: Float = 0
        public var waveCycles: Float = 2
        public var scatter: Float = 0
        /// Peak rotation in radians about the attraction center.
        public var spin: Float = 0
        public init() {}
    }

    public enum Preset: String, CaseIterable, Sendable {
        case classic, vortex, ripple, stardust, orbit, supernova, confetti
    }

    /// Builds a regular, fully editable effect. Keep pulseStart stable across layout passes.
    public init(preset: Preset, center: Point2D, protectedRadius: Float = 12,
                strength: Float = 1, pulseStart: Double? = nil) {
        self.init(center: center, protectedRadius: protectedRadius, strength: strength, pulseStart: pulseStart)
        switch preset {
        case .classic: break
        case .vortex:
            vortex = .init(inclination: 0.92, roll: -0.36, turns: 1.45)
            timing.absorption = 9
            style.stretch = 1.75
            style.tint = ColorRGBA(hex: 0x61ECFF).opacity(0.5)
        case .ripple:
            timing.absorption = 8
            animation.waveAmplitude = 32
            style.shape = .circle
            style.size = 1.6
            style.density = 0.5
        case .stardust:
            timing.absorption = 12
            animation.scatter = 45
            animation.drift.y = -48
            style.shape = .star
            style.density = 0.18
            style.size = 2.2
            style.tint = ColorRGBA(hex: 0xFFD775).opacity(0.8)
            style.stretch = 0
        case .orbit:
            playback = .orbit(commit: nil, release: nil)
            timing.absorption = 6
            vortex = .init(inclination: 0.7, roll: 0.25, turns: -1)
        case .supernova:
            playback = .burst
            animation.spin = 1.2
            style.shape = .diamond
            style.brightness = 1.4
            style.size = 1.6
        case .confetti:
            playback = .burst
            timing.burst = 4
            animation.drift.y = -92
            animation.scatter = 60
            animation.waveAmplitude = 12
            style.density = 0.22
            style.shape = .square
            style.stretch = 0.4
        }
    }

    /// Change speed without jumping. Zero freezes the current frame. Event timestamps
    /// are rebased together, including any pending orbit commit or release.
    public mutating func setSpeed(_ speed: Double, at time: Double = GPUMotionClock.now()) {
        guard time.isFinite, speed.isFinite, speed >= 0 else { return }
        let oldTime = timing.rate == 0 ? (timing.frozenAt ?? pulseStart ?? 0) : time
        let ratio = (timing.rate == 0 ? 1 : timing.rate) / (speed == 0 ? 1 : speed)
        func rebase(_ event: Double) -> Double { time - (oldTime - event) * ratio }
        pulseStart = rebase(pulseStart ?? 0)
        if case let .orbit(commit, release) = playback {
            playback = .orbit(commit: commit.map(rebase), release: release.map(rebase))
        }
        timing.speed = speed
        timing.frozenAt = speed == 0 ? time : nil
    }

    /// Map once into the reference timeline shared by raster coverage, launch
    /// geometry and particle vertices. Keep absolute timestamps in Double.
    package struct Frame {
        package var phase: Double
        package var orbitTime: Double
        package var compression: Double = 0
        package var release: Double = -10
        package var burst: Double = 0
        package var finished = false
    }

    package func frame(at time: Double) -> Frame {
        let start = pulseStart ?? 0
        let now = timing.rate == 0 ? (timing.frozenAt ?? start) : time
        let speed = timing.rate == 0 ? 1 : timing.rate
        func seconds(from event: Double) -> Double {
            let value = (now - event) * speed
            return value.isFinite ? value : 0
        }
        func duration(_ value: Double, _ fallback: Double) -> Double {
            value.isFinite && value > 0 ? value : fallback
        }
        func curved(_ value: Double, over length: Double, reference: Double) -> Double {
            let x = min(length, max(0, value))
            let t = x / length
            switch timing.curve {
            case .linear: return length == reference ? x : t * reference
            case .easeInOut: return t * t * (3 - 2 * t) * reference
            case .easeOut: return (1 - (1 - t) * (1 - t) * (1 - t)) * reference
            }
        }
        let delta = seconds(from: start)
        let elapsed = max(0, delta)
        let length = duration(timing.absorption, Self.absorptionDuration)
        let cycle = playback == .repeating ? elapsed.truncatingRemainder(dividingBy: length) : elapsed
        var frame = Frame(phase: curved(cycle, over: length, reference: Self.absorptionDuration),
                          orbitTime: elapsed * (timing.orbitSpeed.isFinite ? timing.orbitSpeed : 1))
        switch playback {
        case .repeating: break
        case .hold: frame.finished = delta >= length
        case let .orbit(commit, release):
            if let commit {
                frame.compression = seconds(from: commit) / duration(timing.compression, Self.compressionDuration)
            }
            if let release {
                let tail = duration(timing.release, 0.65)
                let offset = seconds(from: release)
                frame.release = max(-10, min(4, offset * (0.65 / tail)))
                frame.finished = offset >= tail
            }
        case .burst:
            let length = duration(timing.burst, Self.burstDuration)
            let launch = duration(timing.launch, 1.08)
            frame.burst = delta < 0 ? max(-2, delta * (1.08 / launch))
                : curved(delta, over: length, reference: Self.burstDuration)
            frame.finished = delta >= length
        }
        return frame
    }

    public func isAnimating(at time: Double = GPUMotionClock.now()) -> Bool {
        strength.isFinite && strength > 0 && timing.rate > 0 && !frame(at: time).finished
    }
}
