import Foundation
import QuartzCore

/// Per-primitive GPU animation parameters evaluated directly in the vertex shader
/// with zero layout passes or scene buffer rebuilds.
public struct PrimitiveMotion: Equatable, Hashable, Sendable {
    /// Center of rotation in viewport point coordinates.
    public var pivot: Point2D
    /// Angular speed in full revolutions (cycles) per second. `0` means static.
    public var rate: Float
    /// Initial phase offset in cycles `[0, 1)` at `clock == 0`.
    public var phase: Float

    public init(pivot: Point2D = .zero, rate: Float = 0, phase: Float = 0) {
        self.pivot = pivot
        self.rate = rate
        self.phase = phase
    }

    public static let none = PrimitiveMotion()
    public var isAnimated: Bool { rate != 0 && rate.isFinite }
}

/// Shared monotonic timebase and rate quantization for seamless GPU animation wraps.
public enum GPUMotionClock {
    /// Repeating wrap period in seconds. Quantizing rates to `1 / wrapPeriod` ensures
    /// `rate * wrapPeriod` is an integer, so the phase wraps with zero discontinuity.
    public static let wrapPeriod: Double = 256

    public static func now() -> Double {
        CACurrentMediaTime()
    }

    public static func wrapped(_ time: Double) -> Float {
        guard time.isFinite else { return 0 }
        let rem = time.truncatingRemainder(dividingBy: wrapPeriod)
        return Float(rem < 0 ? rem + wrapPeriod : rem)
    }

    /// Quantizes `rate` (cycles/sec) to an exact multiple of `1 / wrapPeriod`.
    public static func quantize(rate: Double) -> Float {
        guard rate.isFinite else { return 0 }
        let steps = (rate * wrapPeriod).rounded()
        return Float(steps / wrapPeriod)
    }
}

/// Phase-continuous GPU rotor descriptor. Rebase when speed changes or freeze when
/// motion is shed so visual rotation never jumps across speed or state transitions.
public struct GPURotor: Equatable, Hashable, Sendable {
    /// Quantized speed in cycles per second (`0` = frozen at `phase`).
    public var rate: Float
    /// Phase in cycles `[0, 1)` at `clock == 0`.
    public var phase: Float

    public init(rate: Float = 0, phase: Float = 0) {
        self.rate = rate.isFinite ? rate : 0
        self.phase = Self.normalizedCycles(Double(phase))
    }

    public var isSpinning: Bool { rate != 0 }

    /// Exact rotation in cycles `[0, 1)` at `time` (same timebase as `GPUMotionClock.now()`).
    public func cycles(at time: Double) -> Double {
        let t = Double(GPUMotionClock.wrapped(time))
        let raw = Double(phase) + Double(rate) * t
        return raw - floor(raw)
    }

    /// Exact rotation in radians `[0, 2π)` at `time`.
    public func radians(at time: Double) -> Double {
        cycles(at: time) * 2 * .pi
    }

    /// Returns a rotor spinning at quantized `newRate` (cycles/sec) with no angle jump at `time`.
    public func rebased(rate newRate: Double, at time: Double = GPUMotionClock.now()) -> GPURotor {
        let quantized = GPUMotionClock.quantize(rate: newRate)
        if quantized == rate { return self }
        let current = cycles(at: time)
        let t = Double(GPUMotionClock.wrapped(time))
        let nextPhase = Self.normalizedCycles(current - Double(quantized) * t)
        return GPURotor(rate: quantized, phase: nextPhase)
    }

    /// Freezes the rotor at its exact current angle at `time` (`rate = 0`).
    public func frozen(at time: Double = GPUMotionClock.now()) -> GPURotor {
        guard rate != 0 else { return self }
        return GPURotor(rate: 0, phase: Float(cycles(at: time)))
    }

    private static func normalizedCycles(_ value: Double) -> Float {
        guard value.isFinite else { return 0 }
        let frac = value - floor(value)
        return Float(frac >= 1 ? 0 : frac)
    }
}

/// Display-link frame pacing and power budget for continuous GPU animation.
public enum FrameRatePolicy: Equatable, Hashable, Sendable {
    /// Adapts automatically (up to 60 fps normally, 15 fps in Low Power Mode).
    case automatic
    /// Targets a fixed maximum frame rate (clamped to 1...120 fps).
    case capped(Int)
    /// Targets `maximum` normally and `lowPower` when macOS Low Power Mode is enabled.
    case adaptive(maximum: Int, lowPower: Int)
    /// Freezes continuous GPU animation while still rendering explicit scene updates.
    case onDemand

    public func effectiveFPS(lowPowerMode: Bool) -> Int {
        switch self {
        case .automatic:
            return lowPowerMode ? 15 : 60
        case .capped(let fps):
            return max(1, min(120, fps))
        case .adaptive(let maximum, let lowPower):
            let chosen = lowPowerMode ? lowPower : maximum
            return max(1, min(120, chosen))
        case .onDemand:
            return 0
        }
    }
}
