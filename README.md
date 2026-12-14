# Swiftal

**Metal-backed, background-thread declarative UI kit for macOS (Apple Silicon) with a SwiftUI-style DSL.**

![Swiftal HUD rendered by SwiftalMetal](docs/swiftal-hud-preview.png)

Swiftal moves view evaluation, layout math, diffing, hit-region indexing, and Metal command encoding **off the main thread**, renders every UI primitive in a **single instanced SDF uber-shader draw call**, and streams live telemetry directly to GPU buffers via `GPURingStream` with **zero view-tree or layout invalidation**.

---

## Why Swiftal?

| Bottleneck in Conventional UI Frameworks | Swiftal Architecture |
|---|---|
| Main-thread `body` evaluation & layout stalls under load | Dedicated `swiftal.layout` serial queue runs `body`, measure/place, and scene emission (`0%` main-thread layout) |
| One CALayer / draw call per view collapses at 1,000+ nodes | Single instanced Metal SDF uber-shader handles rounded rects, chamfers, rings, heat bars, line traces, and glass panels in **1 draw call** |
| High-frequency charts/telemetry trigger full layout passes | `GPURingStream` pushes numeric samples directly to Metal sparkline buffers with **0 layout rebuilds** |
| SwiftUI-like ergonomics sacrificed for raw Metal engines | Full `@ViewBuilder` (Swift 6 parameter packs, no 10-child limit), `VStack`/`HStack`/`ZStack`, `ForEach`, `Spacer`, `@Signal` auto-dependency tracking |

---

## Verified Benchmarks (Apple M4 Pro, Release `-c release`)

Measured with `SwiftalBench` (`swift run -c release SwiftalBench`) on macOS (Apple M4 Pro):

| Benchmark | Measured Result |
|---|---|
| **10,000 Declarative UI Nodes** (`100×100 ForEach` Grid) | **10,000** primitives emitted |
| DSL + Background Layout (cold / warm avg over 10 passes) | **5.157 ms** / **3.947 ms** (off-main-thread) |
| Metal Draw Calls (10,000 SDF primitives) | **1 draw call** |
| Metal CPU Encode (avg / p95) | **0.047 ms** / **0.058 ms** |
| Metal GPU Render (avg / p95) | **0.835 ms** / **1.069 ms** |
| Triple-Buffered GPU Wall Frame Time | **0.340 ms** (~**2,944 FPS** equivalent) |
| **8 Live `GPURingStream`s × 120 Retina Frames** (1600×960) | **0** DSL layout passes · **1.729 ms/frame** (incl. offscreen readback) |
| **HUD Preview** (`SwiftalDemo`, 1640×1080 Retina) | 151 primitives, 371 glyphs, **3 draw calls**, **0.977 ms GPU** |

*Unmeasured:* live 120Hz ProMotion window presentation latency and steady-state window-occlusion idle CPU on a physical display.

---

## SwiftUI-Style DSL Example

```swift
import Swiftal

final class TelemetryModel: Sendable {
    let overdrive = Signal(false)
    let cpuWave = GPURingStream(capacity: 96, minValue: 0, maxValue: 100)
}

struct TelemetryCard: SwiftalView {
    let model: TelemetryModel

    var body: some SwiftalView {
        let hot = model.overdrive.value
        ChamferCard(cut: 10, fill: .surface, border: hot ? .danger : .cyan, borderWidth: 1.2, glow: 6) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    Text("// SWIFTAL LIVE")
                        .font(FontSpec(size: 12, weight: .bold, monospaced: true))
                        .foregroundColor(hot ? .danger : .cyan)
                    Spacer()
                    Button(action: { model.overdrive.update { $0.toggle() } }) {
                        Text(hot ? "RESET" : "OVERDRIVE")
                            .font(FontSpec(size: 10, weight: .bold, monospaced: true))
                            .foregroundColor(.yellow)
                    }
                }
                Sparkline(stream: model.cpuWave, color: .yellow, strokeWidth: 2.2, fillAlpha: 0.26)
                    .frame(height: 64)
            }
            .padding(14)
        }
    }
}

// Drop into any AppKit NSWindow:
let hostView = try SwiftalHostView(root: TelemetryCard(model: model), clearColor: .ground)
```

---

## Architecture & Modules

```text
SwiftalView DSL (@Signal, @ViewBuilder, VStack/HStack/ZStack, ForEach, Shapes)
        │  [swiftal.layout — background serial queue, single-flight coalescing]
        ▼
  RenderScene IR  (SwiftalCore: Sendable value types — primitives, text runs, hit regions)
        │  [swiftal.metal.render — background queue, 3-frame triple buffering]
        ▼
  MetalBackgroundRenderer (SwiftalMetal)
   ├─ Pass 1: Instanced SDF Uber-Shader (6 primitive kinds, 1 draw call)
   ├─ Pass 2: Retina CoreText Shelf-Packed Glyph Atlas (1 draw call)
   └─ Pass 3: Live GPURingStream Sparklines (bypasses layout completely)
        │
        ▼
  SwiftalMetalView (CAMetalLayer + demand-driven CADisplayLink, 0 FPS when idle)
```

| Target | Responsibility |
|---|---|
| `SwiftalCore` | Lock-free/Sendable `RenderScene` IR, `GPURingStream`, thread-safe `CoreTextMeasurer` |
| `SwiftalDSL` | SwiftUI-like declarative DSL (`@ViewBuilder`, `@Signal`, layout engine, hit-testing, `SwiftalEngine`) |
| `SwiftalMetal` | Runtime MSL SDF uber-shader, Retina `GlyphAtlas`, triple-buffered `MetalBackgroundRenderer`, `SwiftalMetalView` |
| `Swiftal` | Public umbrella (`@_exported import`) + `SwiftalHostView` + headless `SwiftalSnapshot.render(...)` |
| `SwiftalDemo` | Interactive Cyberpunk Hardware HUD app + `--render-preview <path.png>` headless Metal exporter |
| `SwiftalBench` | 10,000-node declarative UI + 8-stream zero-layout benchmark harness |

---

## Running Locally

Requires macOS 14+ with Apple Silicon / Metal GPU and Swift 6.0+.

```bash
# Run all 60 unit, layout, Metal GPU, and end-to-end tests
swift test

# Run the Release 10,000-node GPU benchmark
swift run -c release SwiftalBench

# Launch the live interactive HUD window
swift run -c release SwiftalDemo

# Render a headless 2x Retina GPU preview PNG
swift run -c release SwiftalDemo --render-preview /tmp/swiftal-preview.png
```
