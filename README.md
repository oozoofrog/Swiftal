# Swiftal

**Metal-backed, background-thread declarative UI kit for macOS, iOS, iPadOS, tvOS and visionOS with a SwiftUI-style DSL.**

[Swiftal 0.27.1 API manual](Sources/Swiftal/Swiftal.docc/Swiftal.md) · [Swift Package Index](https://swiftpackageindex.com/oozoofrog/Swiftal)

**[Road to Swiftal 1.0](ROADMAP.md)** · Our goal is to let teams ship a real-time screen
in an existing SwiftUI, AppKit or UIKit app and keep that screen's source compatible
throughout 1.x. The roadmap defines the planned API guarantees and the checks for release.

## Install Swiftal 0.27.1

Add `https://github.com/oozoofrog/Swiftal.git` in Xcode and link the **Swiftal** library. With SwiftPM, use Swift 6.2+ and add this dependency to your package.

```swift
.package(url: "https://github.com/oozoofrog/Swiftal.git", exact: "0.27.1")
```

Add `.product(name: "Swiftal", package: "Swiftal")` to your app target. Keep the Metal resource bundle with the app.

| Platform | Host and input |
| --- | --- |
| macOS 26+ | AppKit `NSView` with mouse and keyboard input |
| iOS and iPadOS 26+ | UIKit `UIView` with independent multi-touch capture |
| tvOS 26+ | UIKit focus targets and remote selection |
| visionOS 26+ | Indirect input in a 2D UIKit window |

UIKit hosts share the 2D layout and Metal renderer. They compile the bundled shader source at runtime. Native text fields use AppKit or UIKit. The rich text editor, AppKit menus, process metrics and experimental external window composition require macOS. Ordinary Release builds exclude the private QuartzCore backend.

Try the [Orbit SwiftPM sample](Samples/Orbit/README.md) from the [v0.27.1 source release](https://github.com/oozoofrog/Swiftal/releases/tag/v0.27.1). From `Samples/Orbit`, run `xcrun simctl list devices booted` and then `./verify.sh ios "$UDID"` with a booted iPhone or iPad simulator ID. Use `tvos` or `visionos` for those simulators.

### New in 0.27.1

- `.minimumScaleFactor(_:)` and `PrimitiveEmitter.text` make a text on several lines smaller when one of its characters is wider than the frame. Before, that character was cut.
- A short text on one line gets the largest quarter-point size that fits. The first step could be too far before. Widths are measured in whole points.
- A centered or trailing line keeps its first characters when the space at its end stands outside the frame.
- A spinning point that stands still keeps its perspective when `translated(by:clip:_:)` or `emit(_:at:clip:)` moves it.

### Added in 0.27.0

- `PrimitiveEmitter.translated(by:clip:_:)` lets a drawing start at zero and stand anywhere. `emit(_:at:clip:)` places a recorded drawing in several canvases. Read [Reuse a drawing](Sources/Swiftal/Swiftal.docc/Swiftal.md#reuse-a-drawing).
- `.minimumScaleFactor(_:)` makes a text with a line limit smaller before it ends in `…`. `PrimitiveEmitter.text` takes `lineLimit` and `minimumScaleFactor` too.
- `FontSpec.width(of:)` and `FontSpec.scaled(toFit:width:minimumScaleFactor:)` measure one line for a drawing that depends on the size of its text.
- `PrimitiveEmitter.polyline(_:color:width:glow:)` joins points with lines. `Rect2D.offset(by:)` moves a rectangle.
- Nothing was removed. If your app has extensions with these names and parameters, remove yours or rename them.

### Added in 0.26.2

- On macOS, VoiceOver and other accessibility clients find the elements of a Swiftal view. Before, an element was gone by the time a client asked about it.
- An accessibility search by position gives the element in front, in the same order as a click.

### Added in 0.26.1

- Views with different frame rates run together at their own rates. On an iPhone an `.automatic` view next to a `.capped(120)` view got 40 and 80 fps, and now gets 60 and 120.
- The [frame rate section](#zero-layout-gpu-motion--frame-pacing) says what an iPhone app needs for 120 fps.

### Added in 0.26.0

- Swiftal uses Swift Concurrency only. Layout runs on an actor. `SwiftalEngine`, signals, view handlers and callbacks belong to the main actor. Each view draws on its own thread, so a busy main thread does not stop running animations or streams.
- `await engine.buildScene(...)` replaces `buildSceneSync`. `await engine.update(...)` shows a new scene in the same step as your own window or layer changes. Read [Migration from 0.25](docs/migration.md#from-025) before you update.
- Swiftal needs macOS, iOS, tvOS or visionOS 26. To support an older system, stay on 0.25.0.
- A view that rests for one second gives its other drawables and its offscreen textures back.

### Added in 0.25.0

- `NumericText` shows a number that changes often. Bind it to a `GPUNumericStream` and call `set` for each new value. The change needs no layout, no text shaping and no new glyphs.

### Added in 0.24.0

- [Swiftal Canvas](docs/preview.md#preview-a-view-in-xcode-canvas) adds **Editor → Swiftal → Preview in Canvas** to Xcode. Select a Swiftal view name or initializer to insert an editable `#Preview`.
- Open [CanvasFixture.xcodeproj](Tools/SwiftalCanvas/CanvasFixture/CanvasFixture.xcodeproj) to try the interactive level meter with your local Swiftal checkout. The included preview works before you install the extension.

### Added in 0.23.0

- [Live preview streaming](docs/preview.md#share-one-running-swiftal-view) in `SwiftalPreview` now defaults `PreviewLiveSession()` to `transport: .automatic`, negotiating zero-copy `IOSurface` + hardware VideoToolbox HEVC over QUIC (`.quicVideo`, up to 60 fps with a 150 ms debounced lossless LZFSE idle settle frame). Over TCP fallback or TCP-only relays it automatically upgrades to `.tcpVideo` (hardware HEVC + lossless settle) while remaining backward-compatible with legacy `.tcpLossless` peers. Inspect `activeTransport` or pass `PreviewLiveSession(transport:)` to override; existing callers and `PreviewInvitation` require no migration.
- `SwiftalEngine` now runs `swiftal.layout` on a dedicated 4 MB stack worker thread instead of a 512 KB GCD worker stack so deeply nested declarative view trees and preview bundles do not overflow the stack.

### Added in 0.22.0

- [Depth-based prism assembly](Sources/Swiftal/Swiftal.docc/Swiftal.md#depth-based-prism-assembly) reveals the foreground mesh from front to back. Set `PrismTransition.depthCrossing` to choose the assembly interval and the mesh depth range. Leave it unset to keep the previous behavior.

### Added in 0.21.0

- [Prism transitions](Sources/Swiftal/Swiftal.docc/Swiftal.md#forming-a-prism-and-revealing-a-live-scene) assemble a foreground mesh, pause at progress milestones and reveal the receiving scene. Use two independent vertex offsets and optional ripples at the contact points.
- [Raster ray fields](Sources/Swiftal/Swiftal.docc/Swiftal.md#configuring-a-raster-ray-field) reveal tiles in physical pixels. Choose the arrival interval, flight duration, emitting edges and shape of the advancing front.
- `ReliefInk.glyphSurfaceOpacity` controls the surface between glyphs. Leave it unset to keep the existing glyph coverage.

### Added in 0.20.0

- [Plasma formation](Sources/Swiftal/Swiftal.docc/Swiftal.md#a-shared-point-of-origin) gathers particles into a luminous core and sends them out to form the foreground mesh and the layers above it together. Enable it with `ParticleAttraction.plasmaFormation`. It defaults to `false`.
- [Prism lighting](Sources/Swiftal/Swiftal.docc/Swiftal.md#glass-optics-around-the-emitter) can now skip selected mesh regions. Set `Vertex3D.receivesPrismLight` to `false` on those vertices. The default is `true`.

### Added in 0.19.0

- [Multi-touch surfaces](Sources/Swiftal/Swiftal.docc/Swiftal.md#embed-a-metal-surface-with-multi-touch-input) deliver changed contacts in batches. Each finger keeps its original target across layout updates. CRT hit testing follows the displayed geometry.
- [Particle morphs](#particle-morphs) connect text or ordered points with 36 combinations of split, flight and gathering. Change the trajectory or pause during playback.
- [Mesh ink](Sources/Swiftal/Swiftal.docc/Swiftal.md#anchored-glyph-particles) adds transparent cutouts, stationary glyphs and independent highlights. Orbit effects can assemble a foreground mesh with optional lighting.

![Swiftal HUD rendered by SwiftalMetal](docs/swiftal-hud-preview.png)

Swiftal moves view evaluation, layout math, diffing, hit-region indexing, and Metal command encoding **off the main thread**, batches ordinary shapes in **instanced SDF draw calls**, and streams live telemetry directly to GPU buffers via `GPURingStream` with **zero view-tree or layout invalidation**.

---

## Why Swiftal?

| Bottleneck in Conventional UI Frameworks | Swiftal Architecture |
|---|---|
| Main-thread `body` evaluation & layout stalls under load | A layout actor runs `body`, measure/place, and scene emission (`0%` main-thread layout) |
| One CALayer / draw call per view collapses at 1,000+ nodes | Single instanced Metal SDF uber-shader handles rounded rects, chamfers, rings, heat bars, and line traces per paint band |
| High-frequency charts/telemetry trigger full layout passes | `GPURingStream` pushes numeric samples directly to Metal sparkline buffers with **0 layout rebuilds** |
| SwiftUI-like ergonomics sacrificed for raw Metal engines | Full `@ViewBuilder` (Swift 6 parameter packs, no 10-child limit), `VStack`/`HStack`/`ZStack`, `ForEach`, `Spacer`, `@Signal` auto-dependency tracking |

---

## Verified Benchmarks (Apple M4 Pro, Release `-c release`)

### 1. Three-Way Comparison: Swiftal vs SwiftUI vs AppKit/CALayer (UIKit equivalent)

Measured with `SwiftalBench` (`swift run -c release SwiftalBench`, 5 rotating trials, median wall trial) on Apple M4 Pro (macOS 27.2.1). On native macOS, `NSView`/`CALayer` shares CoreAnimation's main-thread layout and layer-tree architecture with UIKit's `UIView`/`CALayer`.

**Eager Grid Scaling (100 columns, 1000×1000 @1x):**

| Cells | Backend | Main-Thread ms | Build/Layout ms | Total ms | Draw Calls / Notes |
|---:|---|---:|---:|---:|---|
| 1,000 | **Swiftal** | **0.015** | 0.444 cold / 0.416 warm (BG) | **2.39** | 1 draw/frame · 12,447 FPS pipelined |
| 1,000 | AppKit/CALayer (UIKit equiv.) | 3.853 | 1.363 | 3.85 | Explicit placement |
| 1,000 | SwiftUI | 33.736 | 19.973 | 33.74 | Main-thread `NSHostingView` + `ImageRenderer` |
| 5,000 | **Swiftal** | **0.007** | 2.210 cold / 2.073 warm (BG) | **4.62** | 1 draw/frame · 6,547 FPS pipelined |
| 5,000 | AppKit/CALayer (UIKit equiv.) | 16.364 | 6.795 | 16.36 | Explicit placement |
| 5,000 | SwiftUI | 190.189 | 107.437 | 190.19 | Main-thread `NSHostingView` + `ImageRenderer` |
| 10,000 | **Swiftal** | **0.022** | 4.518 cold / 4.296 warm (BG) | **8.04** | 1 draw/frame · **0.602 ms GPU** · **3,819 FPS** pipelined |
| 10,000 | AppKit/CALayer (UIKit equiv.) | 35.069 | 15.904 | 35.07 | 4.4× slower total · 1,600× more main-thread time |
| 10,000 | SwiftUI | 440.685 | 257.502 | 440.69 | 54.8× slower total · 20,100× more main-thread time |

**50-Mutation State Burst (1,000 cells, no rasterization):**

| Backend | Main-Thread ms | Total ms | Layout Passes |
|---|---:|---:|---:|
| **Swiftal** | **0.029** | **0.872** | **2** (coalesced off the main thread) |
| AppKit/CALayer (UIKit equiv.) | 29.667 | 29.667 | 50 |
| SwiftUI | 217.376 | 217.376 | 50 |

**8 Live Telemetry Waveforms × 120 Retina Frames (800×480 @2x):**

| Backend | Main-Thread ms | Total ms | ms/frame | Layout Passes |
|---|---:|---:|---:|---:|
| **Swiftal** | **0.000** | 166.197 | 1.385 (incl. sync readback) | **0** |
| SwiftUI | 135.006 | 135.006 | 1.125 | 120 |
| AppKit/CALayer (UIKit equiv.) | 174.324 | 174.324 | 1.453 | 120 |

### 2. Real Production Port: AIStats Floating X-Ray Overlay HUD (`--bench-overlay`, Release, @2x)

![AIStats Overlay HUD ported to Swiftal Metal](docs/aistats-swiftal-overlay.png)

| Workload | Renderer | Frames | Main ms/frame | BG Layout ms/frame | Encode ms/frame | GPU ms/frame | Layout Passes |
|---|---|---:|---:|---:|---:|---:|---:|
| Live HUD Updates | **Swiftal** | 60 | **0.0054** | 0.0259 | 0.1328 | **0.1081** | 60 (BG) |
| Live HUD Updates | SwiftUI | 60 | 2.2589 | — | — | — | 60 (Main) |
| CRT Turn-On/Off | **Swiftal** | 30 | **0.0024** | **0.0000** | 0.0097 | **0.1157** | **0** |
| CRT Turn-On/Off | SwiftUI | 30 | 1.5845 | — | — | — | 30 (Main) |

*Unmeasured:* live 120Hz ProMotion WindowServer presentation latency, steady-state window-occlusion energy consumption, and physical pointer dragging across desktop wallpapers.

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
let model = TelemetryModel()
let hostView = try SwiftalHostView(root: TelemetryCard(model: model), clearColor: .ground)
```

---

## Glass panels

```swift
GlassPanel(tint: ColorRGBA.surface.opacity(0.45), blurRadius: 8, refraction: 4) {
    Text("Live telemetry").padding(16)
}
```

The panel samples content already painted behind it. Place it over a chart or an image to see the blur and edge displacement. Its children stay sharp. Both parameters use points and default to the values shown. `specular` controls the rim and the reflected background color.

For size-dependent lensing, choose a measured profile and an explicit appearance.

```swift
GlassPanel(profile: .macOSRegular, appearance: .dark, cornerRadius: 24) {
    Text("Live telemetry").padding(16)
}
```

Available profiles are `.macOSRegular`, `.macOSClear`, `.iOSRegular` and `.iOSClear`. Appearance defaults to `.light`. Set `glassProfile` and `glassAppearance` on a raw `.glassPanel` primitive for the same effect. A profile replaces the explicit blur and displacement values. Set `glassProfile` to `nil` to use them again. These profiles filter the current Swiftal scene. The desktop behind a window is outside that scene.

[Compare light](docs/glass-profiles.png) · [Compare dark](docs/glass-profiles-dark.png) · [Measurements and limitations](docs/glass-optics.md)

Render the comparisons with `swift run SwiftalDemo --glass-profiles light.png` or `swift run SwiftalDemo --glass-profiles-dark dark.png`.

Hover over a panel to move its highlight. Press and drag to bend the background around the pointer. AppKit events update the renderer directly. Custom input hosts can call `renderer.setGlassPointer(point, pressed: true)` with top-left view coordinates and pass `nil` on exit.

Use the same nonzero `glassGroup` on neighboring panels to join their outlines as the gap closes. The group shares the first panel’s material and paint position. Members must have matching clips, z indices and coordinate spaces. Their children and hit regions stay independent. Group zero keeps panels separate.

```swift
HStack(spacing: 8) {
    GlassPanel(cornerRadius: 32, glassGroup: 1) { Text("−").frame(width: 64, height: 64) }
    GlassPanel(cornerRadius: 32, glassGroup: 1) { Text("+").frame(width: 64, height: 64) }
}
```

### Window glass on macOS

Run `swift run -c release SwiftalDemo --glass` for the shared texture demo. Drag the front window across the background window or drag the circles together. Both windows share one texture in a `SwiftalMetalContext`. **샘플 배경** toggles the rear window. **사진 열기…** loads a local image. **강도**, **굴절률** and **흐림** control strength, simulated index and blur in points.

Set the front window’s `isOpaque` to `false`, its background color and the Swiftal clear color to `.clear`. Emit the material before text and controls. For an image stretched across another view, calculate its position on the main actor with `WindowBackdrop(key:source:receiver:)` whenever either window moves or resizes. Pass that value into the scene.

```swift
Canvas { rect, out in
    out.windowGlass(WindowGlass(.clear, strength: 0.9, refractiveIndex: 1.5, blurRadius: 2),
                    in: rect, cornerRadius: 24, backdrop: backdrop)
}
```

With no `backdrop`, the Metal pass samples only earlier Swiftal content. Empty regions show the desktop through the tint and edge highlights. For an opaque accessibility fallback, emit a solid rounded rectangle instead.

#### Experimental macOS window composition

Run `swift run SwiftalDemo --glass` for a local Debug build. A demo app bundled as `local.swiftal.GlassDemo` opens the same window without a command-line argument. On a compatible macOS 26+ system, the demo starts with the sample window off. WindowServer can blur and refract the desktop and other windows beneath the first root-space lens. Swiftal never receives those pixels. No screen recording permission or system glass view is used. Set `host.usesWindowCompositor = true` on a layer-backed `SwiftalHostView` to opt in. Read it back to check backend availability. Disable it for shared texture backdrops. The compositor skips Reduce Transparency and Increase Contrast.

This backend uses **private QuartzCore APIs**. It was tested on macOS 27.2.1, can break with OS changes, and is unsuitable for App Store distribution. The default Release build excludes it. Only local experiments should set `SWIFTAL_EXPERIMENTAL_COMPOSITOR`. The compositor uses a minimum blur kernel to prevent black fringes and approximates the geometry of one rounded rectangle. Grouped controls, tint and pointer highlights are still rendered by SwiftalMetal.

An independent grid process behind the demo shows [regular](docs/window-glass/external-regular.png) and [clear](docs/window-glass/external-clear.png) composition. Compare the same corner at [index 1.00](docs/window-glass/corner-flat.png) and [index 2.50](docs/window-glass/corner-intense.png). For background on the compositor, see [Oskar Groth’s notes](https://oskargroth.com/blog/reverse-engineering-nsvisualeffectview).

Compare the demo with the effect [off](docs/window-glass/off.png), [blurred](docs/window-glass/blur.png), [clear](docs/window-glass/clear.png), [half](docs/window-glass/half.png) and [regular](docs/window-glass/regular.png). The separate grid window shows [flat](docs/window-glass/external-flat.png), [half](docs/window-glass/external-half.png) and [intense](docs/window-glass/external-intense.png) settings.

[Shared texture regular](docs/window-glass/grid-regular.png) · [Clear](docs/window-glass/grid-clear.png) · [After moving the window](docs/window-glass/grid-moved.png) · [Window example](Sources/SwiftalDemo/GlassDemoWindow.swift) · [Metal glass animation](docs/swiftal-glass.mp4)

![Three glass controls with a shared outline](docs/swiftal-glass.png)

Each active panel or group snapshots the full render target before drawing, so overlapping panels include one another in paint order. The renderer reuses the snapshot texture within the frame. Set both values to zero for the original translucent material without a backdrop pass. Low-level `RenderPrimitive` callers opt in with `param2` and `param3`.

---

## Spatial 3D Metal Engine (v0.8)

The following host methods and demo commands target macOS.

Swiftal 0.8 adds a full 3D spatial rendering, depth-testing, and raycast interaction layer on top of the existing 2D SDF pipeline with **zero layout passes** during camera or layer animations and **zero bytes** retained after `releaseResources(.allRecreatable)`:

| Area | API |
|---|---|
| Spatial views | `Viewport3D(id:camera:depthBuffer:debugDepthBuffer:)`, `Surface3D(id:transform:accessibilitySummary:onSummaryPress:)`, `Scene3D(id:transform:debugDepth:build:)`, `Links3D(id:links:segments:)` |
| Camera & optics | `Camera3D` (`standard2D`, `orbited(yaw:pitch:)`, perspective/orthographic, off-axis `parallaxOffset` / `withParallax(_:)`, `project`, `unprojectRay`), `Transform3D` (`translation`, `rotationEuler`, `scale`, `anchor`, `opacity`, `interactive`, `depthBrightness`) |
| 3D geometry | `Mesh3D` builders (`box`, `cylinder`, `tube`, `bezierTube`, `line`, `polyline`, custom `Vertex3D`/`Line3DVertex`), `Mesh3DInstance`, `DepthBufferMode` (`.automatic` memoryless on Apple GPU, `.enabled`, `.off`) |
| Zero-layout runtime | `host.setCamera3D(_:forViewport:)`, `host.playCameraTransition(_:completion:)`, `host.setSpatialTransform(_:forLayer:)`, `host.playSpatialTransition(_:completion:)`, `host.setDebugDepthBuffer(_:forViewport:)` |
| 2-pass Metal pipeline | Pass 1: opaque lit meshes with depth write (key/fill + specular + Fresnel rim + emissive + debug-depth visualization). Pass 2: depth-tested 2D SDF surfaces, text, sparklines, additive VFX, and glowing 3D lines; 2D scenes keep bit-identical fast paths |
| Raycast & accessibility | Inverse-homography 3D pointer hit-testing with depth ranking; projected AX frames; recessed `Surface3D` layers with `accessibilitySummary` collapse into a single summary element |

```swift
Viewport3D(id: "strata") {
    Surface3D(
        id: "back",
        transform: Transform3D(translation: SIMD3(0, 0, -240), depthBrightness: 0.72),
        accessibilitySummary: "Background telemetry stratum"
    ) {
        TelemetryCard(model: model)
    }
    Scene3D(id: "chassis") { rect in
        Mesh3D.box(center: SIMD3(rect.width * 0.5, rect.height * 0.5, -120),
                   size: SIMD3(140, 80, 40), color: .surface)
    }
    Links3D(id: "bus", links: [
        Link3D(from: SIMD3(200, 120, -240), to: SIMD3(320, 180, 0), color: .cyan, width: 2, lift: 24)
    ])
}

// Orbit or focus with 0 layout passes:
hostView.setCamera3D(Camera3D.standard2D(viewport: size).orbited(yaw: 0.45, pitch: -0.12), forViewport: "strata")
hostView.playCameraTransition(CameraTransition(viewportID: "strata", from: current, to: focused, timeline: .init(duration: 0.6)))
```

---

## Interactive Desktop Primitives (v0.7)

Swiftal 0.7 adds what desktop editors need, still rendered entirely through Metal:

| Area | API |
|---|---|
| Z ordering | `.zIndex(_:)` now orders shapes, images, sparklines **and text** together (z bands; one band = v0.6 draw calls) |
| Pointer | `.onPointer`, `.onDrag` (captured until mouse-up), `.onRightClick(Point2D, KeyModifiers)`, `.onScroll`, `.onMagnify`; host `onKeyUp`, `onFlagsChanged`; new cursors (`.crosshair`, `.iBeam`, `.openHand`, `.closedHand`, `.resizeLeftRight`, `.resizeUpDown`) |
| Scrolling | Any number of `ScrollView(.horizontal / .vertical / .both, id:)`; per-region offsets (`setScrollOffset(_:forRegion:)`), wheel routed to the innermost region under the pointer |
| GPU transforms | `TransformGroup(id:offset:scale:interactive:)` / `out.transformed(id:...)`; `host.setTransform(id:offset:scale:)` pans and zooms with **zero layout passes** |
| Imagery | `ImageView(textureKey:contentMode:cornerRadius:)`, `out.image(rect:textureKey:uvRect:...)`, `host.registerTexture(_:for:)` |
| Styling | `.shadow(color:radius:offsetX:offsetY:)`, `.linearGradient(startColor:endColor:angleRadians:)`, `FontSpec.design(.rounded / .serif / .monospaced)`, `.italic()`, `.lineSpacing(_:)` |
| Controls | `Slider`, `Toggle` (`.switch` / `.checkbox`), `SegmentedControl`, `PickerButton` (native `NSMenu`), `TextField` / `TextArea` (native AppKit or UIKit editor while focused, with read-only multiline text on tvOS) |

```swift
struct Inspector: SwiftalView {
    let model: InspectorModel
    var body: some SwiftalView {
        HStack(spacing: 12) {
            TransformGroup(id: "canvas", interactive: true) {   // drag to pan, pinch / ⌘-scroll to zoom
                ImageView(textureKey: "artboard", contentMode: .fit, cornerRadius: 8)
                    .shadow(radius: 12, offsetY: 4)
            }
            VStack(alignment: .leading, spacing: 8) {
                TextField(id: "title", text: model.title.value, placeholder: "Title", onChange: { model.title.value = $0 })
                Slider(value: model.opacity.value, in: 0...1) { model.opacity.value = $0 }
                Toggle(isOn: model.snap.value, label: "Snap to grid") { model.snap.value = $0 }
                SegmentedControl(options: ["Fill", "Stroke"], selectedIndex: model.mode.value) { model.mode.value = $0 }
                ScrollView(.horizontal, id: "swatches") { HStack { ForEach(model.swatches) { Swatch($0) } } }
            }
            .frame(width: 240)
        }
    }
}
```

Every view handler, control callback and host callback runs on the main actor; layout runs on its own actor, and each view encodes its Metal work on its own thread.

---

## Text input, Markdown and rich documents

Run `swift run SwiftalDemo --text` on macOS for a live Markdown editor and preview.
Use `swift run --package-path Samples/Notes Notes` for the [three-column Mac notes sample](Samples/Notes/README.md)
with local storage, folders, search, tables and attachments.

```swift
struct Draft: SwiftalView {
    let source = Signal("# 한글 👩🏽‍💻\n\n**Hello** 東京")

    var body: some SwiftalView {
        VStack {
            TextArea(id: "source", text: source.value, onChange: { source.value = $0 })
            Text(markdown: source.value)
        }
    }
}
```

`Text(source)` remains literal. `Text(markdown:)` uses Foundation Markdown parsing and Core Text layout.
It renders headings, strong and emphasized text, inline and fenced code, simple list markers and quotes.
Links display their labels. This is a text preview with no network fetches, interactive links, HTML rendering
or table layout. Styled runs use Core Text directly even when a custom plain-text measurer is installed.
Font fallback depends on installed faces. Color glyphs upgrade the glyph page of the view from R8 to
RGBA8 until the page is released. Ordinary glyphs retain the selected foreground color.

![Multilingual text input and Markdown preview](docs/swiftal-text.png)

Give each input a stable unique ID. Bind the raw string with `onChange:` and handle Return separately with
`onCommit:`. Native editors own selection and marked text while active. Avoid normalizing partial IME edits
in callbacks. `isSecure` masks each grapheme in the idle presentation and omits the accessibility value.
The model and input region still contain the original string.

| Feature | macOS | iOS and visionOS | tvOS |
| --- | --- | --- | --- |
| TextField and secure entry | AppKit | UIKit | UIKit |
| TextArea | NSTextView | UITextView | Display only |
| Text and Markdown | Metal | Metal | Metal |
| RichTextEditor | TextKit | Unavailable | Unavailable |

On macOS, keep a `RichTextDocument` on the main actor and pass it to one `RichTextEditor` at a time.
The host positions a persistent native scroll view above Metal. Give it a dedicated rectangle with its own
scrolling. GPU effects, z-order interleaving, 3D transforms and `SwiftalSnapshot` do not include native views.
The document owns its delegate and undo history. Use `onChange` to observe edits outside marked composition,
`try document.rtfd()` to save and `try RichTextDocument(rtfd: data)` to restore a trusted local document.

## Performance Tiers & How to Use Them

Swiftal separates work into four explicit performance tiers so apps stay at **0% idle CPU** and avoid layout rebuilds during continuous animation:

| Tier | Public API | Layout Passes | When to Use |
|---|---|---:|---|
| **1. Static UI** | Declarative DSL (`SwiftalView`) | 0 after initial render | Idle cards, chrome, readouts (`CADisplayLink` paused) |
| **2. Reactive UI** | `@Signal` / `Signal` | 1 coalesced BG pass per change | Discrete state or 1–2 Hz telemetry updates |
| **3. Streaming Data** | `GPURingStream` + `Sparkline` | **0** per sample | High-frequency waveforms and telemetry histories |
| **4. Continuous GPU Motion** | `GPURotor` + `out.rotating(...)` + `frameRatePolicy` | **0** per animation frame | Spinning fans, rotors, indicators driven directly by `CADisplayLink` |

### Zero-Layout GPU Motion & Frame Pacing

Instead of driving a `Foundation.Timer` that mutates a `@Signal` every frame (forcing layout, text preparation, and buffer uploads), describe the motion once inside `Canvas` and let `SwiftalHostView` pace the display link:

```swift
// Rebase smoothly when speed changes (or `.frozen(at:)` to stop without jumping):
let rotor = GPURotor().rebased(rate: 0.85, at: GPUMotionClock.now())

Canvas(size: viewport) { _, out in
    out.rotating(about: Point2D(x: 44, y: 44), rotor: rotor) { out in
        // Emitted once during layout; rotated in the Metal vertex shader every vsync.
        out.line(from: Point2D(x: 44, y: 44), to: Point2D(x: 64, y: 44), color: .cyan, width: 1.5, glow: 0)
    }
}

// Control power & frame rate directly on SwiftalHostView / SwiftalMetalView:
hostView.frameRatePolicy = .adaptive(maximum: 60, lowPower: 15) // or .capped(30), .onDemand
```

`.automatic` animates at up to 60 fps. For 120 fps set `.capped(120)`. An iPhone app also needs this key in its Info.plist. Without it, iOS keeps every view at 60 fps. An iPad app does not need it.

```xml
<key>CADisableMinimumFrameDurationOnPhone</key><true/>
```

### Particle morphs

In SwiftalDemo, choose **Particles → 글자 전환** or run `swift run SwiftalDemo --morph`.
The default 12-second loop moves from 은하수 to 銀河水 and back.
Pass two labels to choose your own text, for example `swift run SwiftalDemo --morph "봄" "春"`.
Choose a split, a path and an arrival independently while the particles move.
The speed slider pauses at zero. The spread slider changes the flight area.

```swift
import Swiftal

struct MorphStage: SwiftalView {
    let effect = ParticleMorph(from: .init(text: "A"), to: .init(text: "B"),
                               style: .init(split: .wind, motion: .vortex, gather: .spring))

    var body: some SwiftalView {
        Canvas { frame, out in out.particleMorph(effect, in: frame) }
    }
}
```

Pass ordered samples to `ParticleCloud(points:)` to animate an arbitrary shape.
See the [API manual](Sources/Swiftal/Swiftal.docc/Swiftal.md#particle-morphs) for timing and live changes.

### Particle effects

Open **Particles** in the macOS dashboard or run `swift run SwiftalDemo --particles`.
Try classic, vortex, ripple, stardust, orbit, supernova and confetti. Adjust speed,
size, density, opacity, wave, scatter and shape. Set speed to zero to pause.
Use **Replay** to restart and **Reset** to restore the selected preset.
The [Orbit sample](Samples/Orbit/README.md) also includes a particle stage.

![Swiftal particle controls with the ripple preset](docs/swiftal-particles.png)

```swift
let start = GPUMotionClock.now()
let stage = Canvas { frame, out in
    out.roundedRect(frame, fill: .cyan, cornerRadius: 12)
    var effect = ParticleAttraction(preset: .ripple,
        center: .init(x: frame.midX, y: frame.midY), pulseStart: start)
    effect.region = frame
    effect.timing.absorption = 12
    effect.timing.speed = 1.5
    effect.style.shape = .diamond
    effect.animation.waveAmplitude = 18
    out.attractParticles(effect)
}
```

A preset creates an editable value. For live speed changes, keep the value in
a signal and call `effect.setSpeed(_:at:)` to preserve progress. The default
initializer keeps the original 22-second cycle, 1.8-second compression and
3.2-second burst. See the [API manual](Sources/Swiftal/Swiftal.docc/Swiftal.md#particle-effects-and-mesh-ink)
for timing, region limits, `flowPoint`, `ReliefInk` and `ReliefProjection3D`.

### Particle flow and motion across launches

Call `GPUMotionClock.usePersistentTimeline()` before creating hosts to include time spent asleep or away. The first use of the clock fixes the timeline for the whole process. If anything has already read it, including a default start time such as the one in `GPUTimeline(duration:)`, the call stops the app with a message. Repeated calls have no effect. Store the start time and effect parameters in your app, then pass the same start time back as `pulseStart` when restoring a scene.

```swift
let started = GPUMotionClock.now()
Canvas(size: viewport) { _, out in
    var flow = ParticleAttraction(center: Point2D(x: 120, y: 80),
                                  protectedRadius: 14, strength: 1, pulseStart: started)
    flow.vortex = .init(inclination: 1.04, roll: -0.24, turns: 1.36)
    flow.focalDiameter = 24
    flow.playback = .orbit(commit: nil, release: nil)
    out.attractParticles(flow)
}
```

The canvas sets the focus in its own coordinates. The Metal pass pulls fragments from the composited viewport. Set `commit` to the time of a user action to accelerate the pull, then set `release` to the time the next scene is ready to reveal it in a burst.

For the receiving scene, set `playback = .burst` and use the same release time as `pulseStart`. An optional `ParticleAttraction.BurstSource` animates two poses in the second before release. Each emitter supplies a launch position for fragments sampled from the new scene. Surrounding points scatter separately and leave no imprint. Reusing the timestamp reproduces the same trajectories when a renderer is recreated.

### Observing & Verifying Performance on macOS

Swiftal exposes built-in observability so you can verify zero-layout GPU rendering, text/glyph cache hit rates, and real process CPU/instruction cost without external profilers:

```swift
let before = await hostView.performanceSnapshot()
// ... run workload ...
let after = await hostView.performanceSnapshot()
let report = SwiftalPerformanceDelta.between(before, after)

print(report.summary)
// e.g. "30.0 fps | layout 0.0/s | gpu-only 100% | rebuilds 0 | text-cache 100.0% | encode 0.014 ms | gpu 0.062 ms | cpu 2.10% (28.4M inst/s, 36.2 wk/s)"

let json = try JSONEncoder().encode(report) // Codable for telemetry logs or CI gates
```

- **Instruments profiling**: Swiftal emits `OSSignposter` intervals under subsystem `"Swiftal"`, category `.pointsOfInterest` (`Layout`, `Prepare`, `NextDrawable`, `Encode`, `GPU`, `SceneSubmit`, `VsyncTick`), guarded by `poster.isEnabled` for near-zero overhead when detached.
- **Process truth**: `SwiftalProcessProbe.sample()` reads `proc_pid_rusage(RUSAGE_INFO_V4)` in a single syscall (`userSeconds`, `systemSeconds`, `instructions`, `cycles`, `interruptWakeups`, `physicalFootprintMB`).
- **Cached text pipeline**: The layout pass of an engine shapes each text once. It caches the size together with the glyphs and sends the glyphs to the renderer with the `TextRun`. `GlyphAtlas` shapes only the other texts (`Canvas`, texts above 256 UTF-8 bytes, Markdown spans, scenes that a client makes) and caches whole `TextRun` batches. `FrameBuffers` skips GPU buffer uploads when text runs are unchanged.

---

## Architecture & Modules

```text
SwiftalView DSL (@Signal, @ViewBuilder, VStack/HStack/ZStack, ForEach, Shapes)
        │  [layout actor — off the main thread, single-flight coalescing]
        ▼
  RenderScene IR  (SwiftalCore: Sendable value types — primitives, text runs, hit regions)
        │  [swiftal.render — one thread per view, 3-frame triple buffering]
        ▼
  MetalBackgroundRenderer (SwiftalMetal)
   ├─ Pass 1: Opaque 3D Meshes (lit triangles, memoryless Apple GPU depth buffer when 3D is active)
   ├─ Pass 2: Depth-Tested Instanced SDF Uber-Shader (2D/3D surfaces, shapes, VFX), Retina CoreText Glyph Atlas, GPURingStream Sparklines, and Glowing 3D Lines
   └─ Post: Optional CRT monitor shader (phosphor slot-mask, scanlines, Cyberpsychosis VFX, transitions)
        │
        ▼
  SwiftalMetalView (CAMetalLayer + demand-driven CADisplayLink, 0 FPS when idle)
```

| Target | Responsibility |
|---|---|
| `SwiftalCore` | Sendable `RenderScene` IR, `GPURingStream`, `CoreTextMeasurer` |
| `SwiftalDSL` | SwiftUI-like declarative DSL (`@ViewBuilder`, `@Signal`, layout engine, hit-testing, `SwiftalEngine`) |
| `SwiftalMetal` | Runtime MSL SDF uber-shader, Retina `GlyphAtlas`, triple-buffered `MetalBackgroundRenderer`, `SwiftalMetalView` |
| `Swiftal` | Public umbrella (`@_exported import`) + `SwiftalHostView` + headless `await SwiftalSnapshot.render(...)` |
| `SwiftalPreview` | [Code on demand and live views](docs/preview.md) for developer tools. Compile Swift on macOS and share a running view with a Mac or iPhone. |
| `SwiftalDemo` | Interactive hardware HUD + `--text`, `--particles`, `--morph`, `--panel`, `--3d`, `--render-preview <path.png>`, and `--3d-snapshot <dir>` exporters |
| `SwiftalBench` | 10,000-node declarative UI + 8-stream zero-layout benchmark harness |

---

### Reusable effect APIs

Keep app-specific recipes and names in the client. Give each effect a configurable
initializer and resolve presets to values before the renderer sees them.
`swift test --filter EffectPortabilityLintTests` checks library sources for
known client references, host identity checks, preset dispatch in SwiftalMetal
and selected effect types with no configurable initializer. These source checks
also run in the regular test suite. Review any new effect with a second use case
because the checks cannot establish visual or behavioral reuse.

### Release order

Implement capabilities requested by client apps as reusable Swiftal APIs.
Verify and publish Swiftal first. Then test each dependent app against the
published package version before releasing that app.

## Running Locally

The desktop demo, benchmark and desktop tests require macOS 26+, Apple Silicon and Swift 6.2+.

```bash
# Run unit, layout, Metal GPU, 3D spatial, and end-to-end tests
swift test

# Run the Release 10,000-node GPU benchmark
swift run -c release SwiftalBench

# Launch the live interactive HUD window (or --3d for the interactive 3D spatial demo)
swift run -c release SwiftalDemo
swift run -c release SwiftalDemo --3d

# Render headless 2x Retina GPU preview PNGs
swift run -c release SwiftalDemo --render-preview /tmp/swiftal-preview.png
swift run -c release SwiftalDemo --3d-snapshot /tmp/swiftal-3d-preview
```
