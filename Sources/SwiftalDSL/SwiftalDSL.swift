import SwiftalCore

/// SwiftalDSL — SwiftUI-style declarative views lowered off the main thread into `SwiftalCore.RenderScene`s.
///
/// Module layout:
/// - `Core/`   — `SwiftalView`, `ViewBuilder`, structural views (`TupleView`, `ForEach`, `AnySwiftalView`, …).
/// - `Views/`  — built-in leaf / container / GPU-native views (`Text`, `HeatBar`, `Sparkline`, `Canvas`, …).
/// - `Layout/` — fluent modifiers plus the internal two-pass layout node tree and emitter.
/// - `State/`  — `Signal`, the main-actor reactive value that schedules background rebuilds.
/// - `Engine/` — `SwiftalEngine`, the main-actor interaction state and the background layout pass.
public enum SwiftalDSLVersion {
    public static let current = "0.1.0"
}
