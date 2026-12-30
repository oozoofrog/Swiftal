#if canImport(Darwin)
import Darwin
#endif
import Foundation
#if canImport(os)
import os
#endif

/// Process-level CPU, retired instruction, cycle, wakeup, and memory snapshot
/// read directly from macOS `proc_pid_rusage(RUSAGE_INFO_V4)`.
public struct SwiftalProcessMetrics: Equatable, Sendable, Codable {
    public let userSeconds: Double
    public let systemSeconds: Double
    public let instructions: UInt64
    public let cycles: UInt64
    public let interruptWakeups: UInt64
    public let idleWakeups: UInt64
    public let physicalFootprintBytes: UInt64

    public var totalCPUSeconds: Double { userSeconds + systemSeconds }
    public var physicalFootprintMB: Double { Double(physicalFootprintBytes) / (1024 * 1024) }
}

/// Low-overhead single-syscall probe for real process CPU & instruction accounting.
public enum SwiftalProcessProbe {
    #if os(Windows)
    public static func sample(pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> SwiftalProcessMetrics? { nil }
    #else
    private static let tickToSeconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (Double(info.numer) / Double(max(1, info.denom))) / 1e9
    }()

    public static func sample(pid: pid_t = getpid()) -> SwiftalProcessMetrics? {
        #if os(macOS)
        var usage = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
            }
        }
        guard rc == 0 else { return nil }
        return SwiftalProcessMetrics(
            userSeconds: Double(usage.ri_user_time) * tickToSeconds,
            systemSeconds: Double(usage.ri_system_time) * tickToSeconds,
            instructions: usage.ri_instructions,
            cycles: usage.ri_cycles,
            interruptWakeups: usage.ri_interrupt_wkups,
            idleWakeups: usage.ri_pkg_idle_wkups,
            physicalFootprintBytes: usage.ri_phys_footprint
        )
        #else
        // The public UIKit SDKs do not export proc_pid_rusage.
        return nil
        #endif
    }
    #endif
}

/// Zero-overhead-when-disabled `OSSignposter` wrapper for Instruments profiling.
public enum SwiftalSignpost {
    #if os(Windows)
    public static func begin(_ name: StaticString) -> Int? { nil }
    public static func end(_ name: StaticString, _ state: Int?) {}
    public static func event(_ name: StaticString) {}
    #else
    public static let poster = OSSignposter(subsystem: "Swiftal", category: .pointsOfInterest)

    @inline(__always)
    public static func begin(_ name: StaticString) -> OSSignpostIntervalState? {
        guard poster.isEnabled else { return nil }
        return poster.beginInterval(name, id: poster.makeSignpostID())
    }

    @inline(__always)
    public static func end(_ name: StaticString, _ state: OSSignpostIntervalState?) {
        guard let state else { return }
        poster.endInterval(name, state)
    }

    @inline(__always)
    public static func event(_ name: StaticString) {
        guard poster.isEnabled else { return }
        poster.emitEvent(name)
    }
    #endif
}

/// Renderer-local buffer capacities and shared context resources. Context queries
/// sum the buffer capacities of all live renderers, counting shared pages once.
public struct MetalResourceSnapshot: Equatable, Sendable, Codable {
    public var atlasBytes = 0
    public var intermediateTextureBytes = 0
    public var geometryBufferBytes = 0
    public var glyphBufferBytes = 0
    public var streamBufferBytes = 0
    /// Depth attachments of 3D scenes. Memoryless (Apple GPU) attachments count as 0 bytes.
    public var depthTextureBytes = 0
    /// Mesh vertex / index, 3D line and large spatial-layer buffers.
    public var meshBufferBytes = 0
    public var activeRendererCount = 0
    public var atlasPageCount = 0
    public var pipelineCount = 0
    public var usedPrecompiledLibrary = false

    public init() {}
}

/// Latest submission, GPU completion and presentation samples in microseconds.
/// Deadline misses, scene rebuilds and main-thread display ticks are cumulative per renderer.
public struct FrameTimingSnapshot: Equatable, Sendable, Codable {
    public var schedulingDelayUS = 0.0
    public var drawableWaitUS = 0.0
    public var encodeUS = 0.0
    public var commitUS = 0.0
    public var gpuUS = 0.0
    public var presentationIntervalUS = 0.0
    public var missedDeadlines: UInt64 = 0
    public var sceneRebuilds: UInt64 = 0
    public var streamUploadBytes = 0
    public var mainActorCallbacks = 0

    public init() {}
}
