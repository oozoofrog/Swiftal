# ``Swiftal``

Build a Metal scene with declarative controls, live GPU data and glass effects.

The [Swiftal 1.0 roadmap](https://github.com/oozoofrog/Swiftal/blob/main/ROADMAP.md)
describes the planned SwiftUI integration and source compatibility guarantees.

## Install Swiftal 0.27.1

Use Swift 6.2+ and Metal on macOS 26+, iOS or iPadOS 26+, tvOS 26+ or visionOS 26+.
Add `https://github.com/oozoofrog/Swiftal.git` in Xcode, select version `0.27.1`
and link the `Swiftal` library. For a SwiftPM manifest, use
`.package(url: "https://github.com/oozoofrog/Swiftal.git", exact: "0.27.1")`
and add `.product(name: "Swiftal", package: "Swiftal")` to your app target.

Include the SwiftPM resource bundle. macOS uses the precompiled Metal library
when present. UIKit builds compile the bundled shader source for the current GPU.
Handle initialization failures such as `MetalRenderError.noDevice` with a native error view.

To preview a view in Xcode, try the [Swiftal Canvas extension and sample app](https://github.com/oozoofrog/Swiftal/blob/v0.27.1/docs/preview.md#preview-a-view-in-xcode-canvas).
The extension generates a `#Preview` in the current file using the target's existing `Swiftal` dependency.

## Embed a 2D UIKit host

Create `SwiftalHostView` on the main actor. Return it from a SwiftUI
`UIViewRepresentable` or install it as a view controller's view.
UIKit supplies the bounds and display scale.

```swift
import UIKit
import Swiftal

@MainActor
func installPanel(in controller: UIViewController) throws {
    let count = Signal(0)
    let increment: @MainActor @Sendable () -> Void = { count.update { $0 += 1 } }
    controller.view = try SwiftalHostView {
        VStack {
            Text("Count \(count.value)")
            Button("Increment", action: increment)
                .focusable(id: "increment", action: increment)
                .accessibility(identifier: "increment", label: "Increment")
        }
    }
}
```

Use stable focus IDs and labeled actions. iPhone and iPad use touch.
Apple TV uses remote focus and Select. Apple Vision Pro uses indirect input in a
2D window. Immersive spaces are outside the scope of this host.
The [Orbit sample](https://github.com/oozoofrog/Swiftal/blob/v0.27.1/Samples/Orbit/README.md)
is a standalone SwiftPM client in the source release. From `Samples/Orbit`,
run `./verify.sh ios "$UDID"` for a booted iPhone or iPad simulator.
Replace `ios` with `tvos` or `visionos` and use the matching simulator ID.

AppKit menus, the rich text editor, external window composition and
process measurements are macOS-specific. `SwiftalProcessProbe.sample()` returns
nil on UIKit platforms. Simulator builds omit drawable presentation timing.
Use `host.engine` for scene state and `host.metalView.renderer` for renderer
metrics. The UIKit view pauses drawing when its scene deactivates.

Animations run at up to 60 fps. For 120 fps set `host.frameRatePolicy = .capped(120)`.
An iPhone app also needs `CADisableMinimumFrameDurationOnPhone` with the value `true`
in its Info.plist. Without it, iOS keeps every view at 60 fps.

## Embed a Metal surface with multi-touch input

On iOS and iPadOS a single UIKit host can display a Metal scene between
Swiftal layers. Give the producer and host the same Metal device. Use a
single-sample 2D color texture with both `.renderTarget` and `.shaderRead` usage
and premultiplied alpha. Resolve multisampled rendering into this texture.

```swift
import Metal
import Swiftal

@MainActor
func makeSurface(context: SwiftalMetalContext, key: TextureKey,
                 receive: @escaping @MainActor @Sendable ([TouchEvent]) -> Void) throws -> SwiftalHostView {
    try SwiftalHostView(context: context) {
        Canvas { frame, out in
            out.image(rect: frame, textureKey: key, contentMode: .stretch)
        }
        .onTouches(receive)
    }
}

@MainActor
func publishCompletedFrame(_ texture: MTLTexture, context: SwiftalMetalContext,
                           key: TextureKey, sequence: UInt64) {
    context.textures.register(texture, for: TextureKey(key.name, revision: sequence))
}
```

Assign increasing sequence numbers before submitting work. Publish only after
the producer command buffer completes successfully. Registration wakes the
renderer without a layout pass. An older revision cannot replace a newer one.
Use a distinct key per surface and remove it from the registry on teardown.
Keep published textures immutable while Swiftal may be sampling them. Replacing
a key does not imply that earlier GPU reads have finished.

The UIKit host delivers changed contacts to each receiving node in one
synchronous callback on the main thread. Track contacts by `id`, independent
of array order. Insert on `.began`, update on `.changed` and remove on
`.ended` or `.cancelled`. Stationary contacts are omitted. A finger stays
with its initial node even outside its bounds. A control above the surface
can still receive a tap or drag from another finger.

Lifting or cancelling one finger leaves the others active. Until the last
finger leaves a node, new contacts on that node join the original callback.
Layout changes update local coordinates without changing that callback.
Use a stable `.id(surfaceID)` to distinguish surfaces that share a layout
slot. Removing the node or changing its identity cancels its contacts once.
The UIKit host delivers these cancellations on its next geometry update or
before the next input batch, even if the old identity has already returned.

`location` and `delta` are in scene points. `localLocation` accounts for scroll
and transforms. For the stretched full texture above, divide its x and y by
the corresponding nonzero dimensions of `nodeSize` to obtain normalized
coordinates. Values may leave the unit interval during capture. For aspect
fit, fill or a cropped UV rectangle, also invert that image mapping.
`timestamp` is in seconds. A synthetic cancellation retains the last sample time.

Custom hosts can call `SwiftalEngine.handleTouches(_:)` with a batch of changed
contacts and forward only unclaimed IDs to legacy controls. Call it on the
main actor. The next batch delivers pending cancellations before new
contacts. Call `cancelTouches()` on teardown to finish all outstanding contacts.

## Set up a standalone macOS executable

For a standalone example, create an empty directory containing this `Package.swift`.
The exact version keeps the examples reproducible.

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Lens",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/oozoofrog/Swiftal.git", exact: "0.27.1")
    ],
    targets: [
        .executableTarget(name: "Lens", dependencies: [
            .product(name: "Swiftal", package: "Swiftal")
        ])
    ]
)
```

## Open a transparent macOS window

Save this as `Sources/Lens/main.swift` and run `swift run -c release Lens`.
Click the button to change the label. The cyan stripe gives the lens something
to refract even when no background texture is registered. Close the window to quit.

```swift
import AppKit
import Swiftal

struct Panel: SwiftalView {
    let count = Signal(0)
    let solid: Bool

    var body: some SwiftalView {
        ZStack {
            Canvas { rect, out in
                if solid {
                    out.roundedRect(rect, fill: .black, cornerRadius: 0)
                } else {
                    let stripe = Rect2D(x: 40, width: 18, height: rect.height)
                    out.roundedRect(stripe, fill: .cyan, cornerRadius: 0)
                    out.windowGlass(WindowGlass(.regular), in: rect, cornerRadius: 24)
                }
            }
            VStack(spacing: 16) {
                Text("Count \(count.value)").foregroundColor(.white)
                Button("Increment") { count.update { $0 += 1 } }
            }.padding(16).background(.ground, cornerRadius: 12)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let workspace = NSWorkspace.shared
let solid = workspace.accessibilityDisplayShouldReduceTransparency ||
            workspace.accessibilityDisplayShouldIncreaseContrast
let host = try SwiftalHostView(root: Panel(solid: solid), clearColor: .clear)
host.allowsKeyboardFocus = true
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
                      styleMask: [.titled, .closable, .resizable],
                      backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
window.isOpaque = false
window.backgroundColor = .clear
window.contentView = host
window.center()
let closeToken = NotificationCenter.default.addObserver(
    forName: NSWindow.willCloseNotification, object: window, queue: .main
) { _ in
    Task { @MainActor in NSApp.terminate(nil) }
}
window.makeKeyAndOrderFront(nil)
app.activate()
app.run()
```

## Choose a module

`import Swiftal` re-exports all three lower-level modules. When depending on
individual products, import each module whose types you use.

| Product | Main entry points | Responsibility |
| --- | --- | --- |
| Swiftal | `SwiftalHostView`, `SwiftalSnapshot`, `WindowGlassCompositor` | Connect AppKit or UIKit to layout and rendering, or render a snapshot. |
| SwiftalCore | `Point2D`, `Size2D`, `Rect2D`, `ColorRGBA`, `RenderPrimitive`, `RenderScene`, `GPURingStream` | Describe geometry, paint, text, interaction regions and sample data. |
| SwiftalDSL | `SwiftalView`, `ViewBuilder`, `Signal`, `SwiftalEngine`, `Canvas`, `PrimitiveEmitter`, `WindowGlass`, `WindowBackdrop` | Build and lay out a tree or emit primitives directly. |
| SwiftalMetal | `SwiftalMetalContext`, `SwiftalTextureRegistry`, `MetalBackgroundRenderer`, `SwiftalMetalView` | Share GPU resources, present scenes or render into images. |

The repository also includes two macOS executables. From the source directory, run
`swift run -c release SwiftalDemo --glass` for the two-window demo or
`swift run -c release SwiftalBench` for benchmarks.

## Layout, state and input

Create `SwiftalHostView(root:clearColor:context:)` on the main actor. Pass a shared
context when using textures across hosts. On macOS the initializer without a context also
accepts a Metal device. Use `host.engine` to inspect `latestScene` and
`layoutPassCount`. Use `host.metalView.renderer` for renderer-specific operations.

- Compose `Text`, `Button`, `Slider` and `Toggle` in `HStack`, `VStack` or `ZStack`.
  Apply `.frame`, `.padding` and `.background` in layout order. A `Canvas` fills its
  proposal by default. Its rectangle is already in viewport points, with y increasing downwards.
- To make a long text smaller before it ends in `…`, give it `.lineLimit(1)` and `.minimumScaleFactor(0.7)`.
  `PrimitiveEmitter.text` has the same two parameters. When a drawing depends on the final font, such as a plate
  around a name, ask `FontSpec.scaled(toFit:width:minimumScaleFactor:)` and `FontSpec.width(of:)`.
- Read `signal.value` in `body` to track dependencies. Use `peek()` for an untracked read
  and `update` for a mutation in place. Group changes with `host.engine.withBatchedUpdates`.
- For fast samples, keep a `GPURingStream(capacity:minValue:maxValue:)` in the model,
  bind it to `Sparkline(stream:)` and call `push(_:)`. Reading samples into the view
  tree on every tick defeats the stream's layout savings.
- On macOS, address a scroll region with `host.setScrollOffset(_:forRegion:)` or a transform
  group with `host.setTransform(id:offset:scale:)`. For a `Viewport3D` containing
  `Surface3D` layers, use `setCamera3D(_:forViewport:)` and `setSpatialTransform(_:forLayer:)`.
  Keep IDs stable across rebuilds.

### Reuse a drawing

Write a drawing with zero as its top left corner and place it with `translated(by:clip:_:)`. The clip is in the
coordinates of the drawing.

```swift
func drawGauge(_ out: inout PrimitiveEmitter, level: Float) {
    out.roundedRect(Rect2D(x: 0, y: 14, width: 80, height: 6), fill: ColorRGBA.white.opacity(0.2), cornerRadius: 3)
    out.roundedRect(Rect2D(x: 0, y: 14, width: 80 * level, height: 6), fill: .green, cornerRadius: 3)
    out.text("Processor", frame: Rect2D(x: 0, y: 0, width: 80, height: 12), font: FontSpec(size: 10),
             color: .white, lineLimit: 1, minimumScaleFactor: 0.7)
}

Canvas { frame, out in
    out.translated(by: frame.origin) { drawGauge(&$0, level: 0.4) }
}
```

To use one drawing in several places, record it in a `PrimitiveEmitter(bounds:)` of its own and add it with
`emit(_:at:clip:)`. Transform groups, particle morphs and number slots come along. Both functions move the numbers
while the scene is built. For content that moves between layouts, use a transform group and
`host.setTransform(id:offset:scale:)`.

## Concurrency

Swiftal uses no locks and no dispatch queues. The compiler checks most of these rules.

| Code | Where it runs |
| --- | --- |
| `body`, `ViewBuilder` content and `Canvas` closures | On the engine's layout actor, never on the main thread. Do not use AppKit or UIKit there. |
| View handlers, signal subscriptions, engine and host callbacks | On the main actor |
| `SwiftalEngine` and `SwiftalHostView` methods | On the main actor. Input, focus, scroll, camera and hit-test methods return at once. |
| `GPURingStream` and `GPUNumericStream` methods | On any thread. A write does not wait and causes no layout. |

- A layout pass works on one snapshot of all signals. A write during a pass causes another pass.
  Many writes in one main-actor turn cost one pass.
- Read and write signals on the main actor. In `body` you can only read them. Any other use of
  `value` or `peek()` stops the process. This includes a task that `body` starts.
- A synchronous engine method stops the process if another thread calls it. In a Dispatch closure
  the compiler only warns about such a call.
- `update` changes a large value without a copy, unless a layout pass runs at that time.
- `onScenePublished` runs once for each published scene, in publish order.
- A new scene waits for the main actor. Do not call `NSApplication.run()` or `NSAlert.runModal()` from a
  `Task` or after a top-level `await`, because Swiftal cannot publish until that call returns.

`host.engine.buildScene()` runs a pass and returns its scene. Use `update` to change a window or a
layer in the same step as the scene:

```swift
await host.engine.update(viewport: Size2D(width: 420, height: 480)) {
    isExpanded.value = true
} apply: { commit in
    window.setContentSize(NSSize(width: 420, height: 480))
    _ = commit()
}
```

The first closure changes state. The pass then runs with the new viewport while input continues on the old
scene. `commit()` publishes the new scene and returns it. If `apply` does not call `commit`, the
old scene and viewport stay. Overlapping updates run in order.
`waitUntilIdle()` suspends until all scheduled passes and updates are done.

A pass starts when the main actor is free. If long work follows your last write in the same turn, call
`host.engine.startLayout()` before that work. The pass then runs at once and the new scene appears while the main
actor is still busy. Callbacks and input follow when it is free.

## Text input and Markdown

Use a stable, unique ID for each field. Bind the source string through
`onChange` and use `onCommit` for Return in a single-line field. While the user
composes text, keep the original string intact so the native editor can manage
marked text and selection.

```swift
import Swiftal

struct Draft: SwiftalView {
    let title = Signal("여행 🌏")
    let source = Signal("**서울**에서 *Tokyo*까지")

    var body: some SwiftalView {
        VStack {
            TextField(id: "title", text: title.value, placeholder: "제목",
                      onChange: { title.value = $0 })
            TextArea(id: "body", text: source.value,
                     onChange: { source.value = $0 })
            Text(markdown: source.value)
        }
    }
}
```

`TextField` supports native editing on macOS, iOS, iPadOS, tvOS and visionOS.
`TextArea` uses a native multiline editor except on tvOS, where it is read-only.
Use `host.beginTextEditing(id:)` and `host.endTextEditing()` on the main actor
to control focus. The `isSecure` flag masks the idle field and omits its
accessibility value. The source string remains available in the model.

`Text(markdown:)` displays headings, emphasis, strong text, code, simple list
markers, quotes and link labels. Links are inert. Tables and HTML have no
layout support in this preview. `Text(_:)` displays its input literally.
Font fallback and color emoji depend on installed fonts. Run
`swift run SwiftalDemo --text` on macOS to edit a multilingual draft.

### Rich documents on macOS

Keep one `RichTextDocument` for each editing session and present it in one
`RichTextEditor` at a time. The persistent TextKit editor sits above the Metal
surface and scrolls independently. Native views are outside the GPU effects
and offscreen snapshot passes.

```swift
#if os(macOS)
import Swiftal

@MainActor
func makeEditorHost() throws -> SwiftalHostView {
    let document = RichTextDocument(text: "회의록")
    return try SwiftalHostView(root: RichTextEditor(document))
}
#endif
```

Use `document.onChange` to observe edits outside marked composition.
`try document.rtfd()` exports styled text and attachments. Restore trusted
local data with `try RichTextDocument(rtfd: data)`. See the
[Notes sample](https://github.com/oozoofrog/Swiftal/blob/v0.27.1/Samples/Notes/README.md)
for formatting commands, tables, attachments, search and local persistence.

## Choose the glass source

| Desired result | API and limits |
| --- | --- |
| Blur earlier scene content under controls | Put `GlassPanel` after the background in a `ZStack`. Choose explicit blur and refraction in points or a `GlassProfile` and appearance. Its children stay sharp. |
| Transparent window with tint and rim | Emit `windowGlass(_:in:cornerRadius:backdrop:)` before the foreground. Set the window and scene clear colors as in the example. Empty pixels reveal unmodified windows behind the surface. |
| Refract an image your app owns | Supply a `WindowBackdrop` and a registered texture. Metal sees the texture and earlier scene content. It cannot see unrelated windows or their occlusion. |
| Refract other apps or the desktop | Only the experimental WindowServer path below can do this. Ordinary Release builds omit that backend. |

`WindowGlass(.regular)` defaults to a 10 pt blur and tint alpha 0.36.
`.clear` defaults to 0.5 pt and 0.12. Both use dark macOS profiles.
Set `strength` and `specular` from 0 to 1. Zero strength skips the lens but keeps
any emitted backdrop image. Blur is clamped to 0–64 pt. The simulated
`refractiveIndex` ranges from 1 to 2.5. At 1 there is no displacement, at 1.5
`displacementScale` is 1. Blur, tint and highlights are independent of that setting.

### Align two macOS windows

Use the same `SwiftalMetalContext` for both renderers. Register the image once
with `try context.textures.register(image, for: key)` and stretch it across the
source view with `out.image(rect: rect, textureKey: key)`. In the receiving view
use a signal for the mapping. The following helpers can be added to the window example.

```swift
@MainActor
func align(_ mapping: Signal<WindowBackdrop?>, key: TextureKey,
           source: NSView, receiver: NSView) {
    mapping.value = WindowBackdrop(key: key, source: source, receiver: receiver)
}

func lens(_ mapping: Signal<WindowBackdrop?>) -> some SwiftalView {
    Canvas { rect, out in
        out.windowGlass(WindowGlass(.clear), in: rect, cornerRadius: 24,
                        backdrop: mapping.value)
    }
}
```

Create `let mapping = Signal<WindowBackdrop?>(nil)` once and use `lens(mapping)`
as the receiving host's root. Call `align` after ordering both windows and on moves,
resizes, visibility or screen changes. Pass the view covering the receiving viewport.
The initializer returns nil for detached views, a hidden or minimized source window,
a hidden source view or no overlap. Partial overlap clips the image.
For a known placement, `WindowBackdrop(key:frame:)` takes the entire source
rectangle in receiver points, including negative origins. It does not copy pixels.
For a complete working pair see the [demo window](https://github.com/oozoofrog/Swiftal/blob/v0.27.1/Sources/SwiftalDemo/GlassDemoWindow.swift).

### Experimental macOS WindowServer composition

External refraction uses **private QuartzCore APIs** on compatible macOS 26+
systems. The implementation compiles only with `DEBUG` or
`SWIFTAL_EXPERIMENTAL_COMPOSITOR`. The normal Release initializer
`WindowGlassCompositor()` returns nil. Keep both flags off for distribution.
The experimental backend is unsuitable for App Store distribution and may
break after OS updates. Excluding it does not guarantee App Store acceptance.

In a local Debug build, set `host.usesWindowCompositor = true` and read it back.
A true value indicates backend availability. The system may still suppress the effect.
Only the first root-space window lens (`scrollGroup == 0`) is used, with a rounded
rectangle and a small minimum blur. Disable it for shared images. With a custom
layer-backed parent, retain the compositor, place the Metal surface above it,
call `update(in:face:)` with the current window primitive and call `remove()` on teardown.

Neither path uses `NSGlassEffectView` or requires Screen Recording permission.
WindowServer composites external content without giving those pixels to Swiftal.
They therefore never appear in offscreen renders. The demo's photo picker reads
a file selected with `NSOpenPanel`. A sandboxed app needs user-selected file
read access for that feature.

## Particle morphs

Prepare `ParticleCloud` once per shape. Text uses Core Text shaping, font fallback
and a single-line mask. Smaller positive spacing samples finer detail. The mask
is limited to 1024 × 384 samples. The stroke effect follows connected ink and
approximates drawing order. For exact order, use `ParticleCloud(points:)` with
ordered coordinates centered at the origin and positive y pointing down.

A `ParticleMorph` pairs points by rank, repeating samples from the smaller cloud.
An empty endpoint emits nothing. Each canvas can place multiple morphs. They
respect their own frame, paint order, parent opacity and clipping. The renderer
reuses the paired buffer across animation frames. Reduce Motion shows the source.

| Stage | Choices | Controls |
| --- | --- | --- |
| Split | `.strokes`, `.burst`, `.wind` | `stagger` sets the fraction used for progressive release |
| Travel | `.orbit`, `.vortex`, `.wave`, `.freeFlight` | `spread` scales the flight area, `turns` controls orbit and vortex rotation |
| Gather | `.strokes`, `.together`, `.spring` | `stagger` sets arrival delays, `elasticity` scales overshoot |

Each leg holds for 1.25 seconds, splits for 1.25, travels for 2.25 and gathers
for 1.25. Supply `ParticleMorph.Timing` to override those durations. The return
leg exchanges endpoints with the same seed and particle identities. Colors use
`color` and `accent`. A positive `radius` sets the disc radius in canvas points.

Keep the effect in a signal or other persistent state. `transition(to:)` blends
trajectories for 0.35 seconds by default, including when another edit interrupts
a blend. `setSpeed(_:)` preserves the current phase. Zero pauses the playhead
while a pending style change can still finish. `restart()` resets the phase.

```swift
import Swiftal

struct MorphControls: SwiftalView {
    let effect = Signal(ParticleMorph(from: .init(text: "A"), to: .init(text: "B")))

    var body: some SwiftalView {
        let current = effect.value
        VStack {
            Canvas { frame, out in out.particleMorph(current, in: frame) }
            Button("Vortex") {
                effect.update { $0.transition(to: .init(split: .wind, motion: .vortex, gather: .spring)) }
            }
            Button("Half speed") { effect.update { $0.setSpeed(0.5) } }
        }
    }
}
```

## Particle effects and mesh ink

Use `ParticleAttraction` to move fragments of the composited scene. The last
visible `attractParticles` declaration owns the scene's single effect. By default
it samples the viewport. Set `region` in viewport points to keep the source and
moving fragments inside a rectangle. Place the focus inside that rectangle.
Keep the start time stable across layout passes.

```swift
import Swiftal

struct ParticleStage: SwiftalView {
    let effect = Signal(ParticleAttraction(preset: .vortex, center: .zero,
                                           pulseStart: GPUMotionClock.now()))

    var body: some SwiftalView {
        let current = effect.value
        VStack {
            Canvas { frame, out in
                out.roundedRect(frame, fill: .cyan, cornerRadius: 16)
                var value = current
                value.center = .init(x: frame.midX, y: frame.midY)
                value.region = frame
                out.attractParticles(value)
            }
            Slider(value: current.timing.speed, in: 0...4, step: 0.05, label: "Speed") { speed in
                effect.update { $0.setSpeed(speed) }
            }
        }
    }
}
```

Choose `.classic`, `.vortex`, `.ripple`, `.stardust`, `.orbit`, `.supernova`
or `.confetti` and edit the returned value. For a custom effect, start with
`ParticleAttraction(center:protectedRadius:strength:pulseStart:)`.

- `timing` uses seconds at 1×. Defaults are 22 for absorption, 1.8 for compression,
  0.65 for the release tail, 1.08 for the optional launch and 3.2 for the burst.
  A speed of 2 halves wall-clock durations. Call `setSpeed(_:at:)` in flight to
  rebase the timestamps, including scheduled orbit events. Zero freezes the frame.
  Use `orbitSpeed` for independent rotation and `curve` for linear, ease-in-out or
  ease-out progress during absorption and burst.
- For an orbit with no commit or release, set `timing.absorptionLimit` to a
  fraction of the absorption duration before easing. A value of 0.5 holds the
  halfway frame until the next progress event. Finite values clamp to 0–1,
  nonfinite values hold at zero, and the default `nil` keeps playback unchanged.
  When raising a limit after a pause, shift `pulseStart` forward by the pause
  duration to resume from the held frame. The same clock can follow a scrubber
  or the progress of a background operation.
- `style` controls density (0.01–4), size (0.1–8), opacity (0–1), stretch and
  brightness (0–4), shape, tint and seed. Tint alpha mixes the sampled color.
  Density is relative to the viewport grid and rounds to backing pixels.
- `animation` combines drift, scatter and wave amplitude in points with wave
  cycles and peak spin in radians. Offsets vanish at both ends of the path.
- `playback` supports repeating, hold, orbit and burst. A burst uses
  `pulseStart` as the release instant. Set a fresh timestamp to replay it.
  Reduce Motion on the screen effect disables the attraction pass.
- For a single looping point, call
  `flowPoint(at:travel:rate:phase:color:diameter:trail:)` on a canvas emitter.
  Travel is the displacement per cycle and rate is in cycles per second.

For a world-space pattern on a mesh, choose `.descending`, `.ascending` or
`.counterflow`. Give the triangles positive emissive weights. A zero weight
preserves the fragment. Set `isUnlit` on prelit vertices for direct RGB.
The ink applies to one mesh draw. Set it after combining geometry.

```swift
var mesh = Mesh3D.box(center: [64, 64, 0], size: [100, 100, 8],
                      color: .cyan, emissive: 1)
for i in mesh.vertices.indices { mesh.vertices[i].isUnlit = true }
mesh.reliefInk = ReliefInk(pattern: .counterflow, center: [64, 64],
                           unit: 2, amount: 0.8, animated: true)
```

A positive `unit` specifies the scale in world coordinates. Set `amount` to zero
or remove the material to disable it. Static ink and Reduce Motion use time zero.
Debug depth bypasses ink. To prepare geometry offline, call
`ReliefProjection3D(planeZ:focalLength:transitionDepth:).project(_:)`.
Points behind the plane keep their depth and receive perspective scaling.
Points on or in front of it project onto the plane at unit scale. The returned
`flatness` rises smoothly from zero to one through the transition depth.

### Anchored glyph particles

Use `ReliefInk.anchoredGlyphs(center:unit:)` on a mesh with positive emissive
weights to keep a screen-space pattern in place while individual cells light up.
The grid center and cell width are in points. The following example uses the
factory defaults for coverage, animation, activity and intensity.

```swift
import Swiftal

var plate = Mesh3D.box(center: [96, 80, 0], size: [176, 144, 4],
                       color: ColorRGBA(hex: 0x305880), emissive: 0.8)
for i in plate.vertices.indices { plate.vertices[i].isUnlit = true }
plate.reliefInk = .anchoredGlyphs(center: [96, 80], unit: 7)
```

The factory enables `particlesOnly` and `glyphOverlay`. With a fixed mesh and
camera, the animation changes only RGB. Glyph positions, symbols, transparent
gaps and alpha stay fixed. `amount` defaults to 1 and controls coverage together
with emissive weight and vertex alpha.

- `activity` defaults to 0.5. It selects the fraction of cells eligible for
  intermittent highlights. Eligible cells brighten at different times.
- `intensity` defaults to 0.7 and controls the strength of each highlight.
- Both controls clamp to 0...1. Nonfinite values become zero. Setting either
  control to zero, passing `animated: false` or enabling Reduce Motion keeps
  the glyphs at their base color.

To switch an existing glyph overlay in place, set
`ink.glyphMotion = .anchored(activity: 0.2, intensity: 0.9)`. Anchored mode
ignores `pattern`. Set `glyphMotion = .stream` to restore directional motion,
the default for existing materials. Without `glyphOverlay`, `glyphMotion` has
no effect on world-space ink.

### Translucent surfaces between glyphs

Set `ink.glyphSurfaceOpacity = 0.4` on a glyph overlay to expose a thin
surface between its marks. In this mode vertex alpha masks the surface,
emissive controls mark density, and nearby strokes softly reinforce the
surface tint. Set opacity to zero to inspect the same marks in isolation.
The default `nil` uses the original emissive × alpha density and clear gaps.
Finite values clamp to 0...1. Nonfinite values behave like `nil`.

### Local motion and convergence

Use `.tremor` for small, independent displacements within each cell. The color
and glyph stay constant. Activity selects eligible cells and intensity scales
the displacement. Reduce Motion keeps all strokes at rest.

```swift
plate.reliefInk?.glyphMotion = .tremor(activity: 0.14, intensity: 0.76)
```

During an uncommitted `.orbit`, an isolated foreground mesh with anchored or
trembling glyphs can opt into a sparse spiral. Choose occupied sites on that
mesh. Coordinates are offsets from the attractor in points. The length spans
both tips of the vertical flash. Gathering is limited to a radius of 64
backing pixels. The first spiral begins 3.6 seconds into the hold. Each
event lasts 1.6 seconds, with 16 to 28 seconds between starts. Committing
the orbit or enabling Reduce Motion cancels the event.

```swift
flow.convergence = .init(offsets: [[42, -32], [-35, -26]], radius: 18, length: 128)
```

### Stationary afterglow

Use `ParticleAttraction.Afterglow` for a local color shift on an animated
anchored or trembling glyph mesh. The selected marks keep their positions
and alpha. Offsets are relative to the attractor and the full vertical
span is in points. The first highlight begins 0.22 seconds into the hold.
It builds for 0.94 seconds, stays level for 0.44 seconds and fades over
1.82 seconds. Later highlights rotate through the sites in quiet intervals
between convergences. Committing the orbit or reducing motion ends the effect.

```swift
flow.afterglow = .init(offsets: [[36, -16], [-30, -18]], length: 88)
```

### A shared point of origin

For an isolated orbit, set `flow.plasmaFormation = true` alongside
`foregroundMeshID`. The screen contracts into a single blue core. Each
occupied tile then receives a fragment from the core, including the bands
drawn above the mesh. Timing follows `flow.timing.absorption` and the
configured curve. The default is off. The settled orbit, commit and
subsequent burst use their usual clocks.

### Forming a prism and revealing a live scene

Set `prismTransition` together with `orbitLight.prism` to opt in. Existing
callers need no migration. A valid transition takes precedence over
`plasmaFormation`. With an isolated orbit, the shader draws the glass and
its edges. Keep the emitter out of the mesh. Provide its projected
`extent` in points and two local contact offsets as `(x0, y0, x1, y1)`.
Set `focusLayerID` to a spatial layer whose scale animates from 1 to 1.3
to highlight the prism independently of hit testing.

The normalized orbit clock starts rotating the glass at 0.44, leaves
the seam closed through 0.80, and completes the forward reach at 1.
Use a linear timing curve and raise `timing.absorptionLimit` at external
milestones. At and above the first turn the prism keeps animating while
the mesh waits. Commit retracts the reflected light over `timing.compression`.

For the sending mesh, assign `ApproachOffsets` in vertex order. Each pair
adds two independent displacements to a vertex's final position in mesh
coordinates. Supply a prefix of `mesh.vertices`. Missing offsets are zero,
extra entries are ignored, and line endpoints do not consume offsets.
Appending another mesh preserves the vertex indices of both offset lists
relative to their own mesh.

```swift
mesh.approachOffsets = mesh.vertices.map { vertex in
    ApproachOffsets(primary: -vertex.position * 0.25, secondary: [0, 6, 0])
}
flow.prismTransition?.approachWindow = [0.2, 0.7, 0.5, 1]
flow.prismTransition?.contactWake = true
```

The first two values give the start and end of the primary movement.
The last two control the secondary movement. Each offset eases to zero
over its own interval of normalized assembly progress. The intervals may
overlap. Both need a start strictly below the end within 0...1. A missing
or invalid window disables the offsets. Enable `contactWake` for a shallow
ripple at each contact. It defaults to `false`.

On the receiving surface, use `.burst` with the same prism, transition,
center and shared release time as `pulseStart`. Leave `burstSource` empty.
The receiving pass samples its own live raster. Its lead time follows
`timing.launch` and the unfolding interval follows `timing.burst`.
Only the sending renderer draws the relief. At the deadline the pass
returns the unfiltered scene. Reduce Motion bypasses both passes.

With both `drawing` and `rayField` unset, the receiver unfolds ordered bands.
To write the live raster with moving light, set `flow.prismTransition?.drawing = .refraction`
on the receiver. `.scan` follows alternating rows, `.refraction` splits
each rotating edge into two oblique tracks, and `.resonance` seeks bright
samples in each successive cell. All three keep the final texture coordinates
and alpha of the live content. The glass shrinks with the writing progress.
After the last track finishes, the remaining glass collapses to a line and
then a point. Only the prism goes dark. The drawn area needs no previous
frame, snapshot or extra layer. Seeking the same clock with the same
scene produces the same result.

#### Depth-based prism assembly

On the sending orbit, set `depthCrossing` on the foreground mesh's prism
transition. The type is available through `import Swiftal` and `import SwiftalCore`.
Existing clients need no migration. The default is `nil`.

```swift
flow.prismTransition?.depthCrossing = [0.3, 0.8, -12, 6]
```

In this example the front starts crossing the graphics plane at 30% of
assembly. The back is fully visible at 80%. The last two values are the
back and front mesh Z coordinates in the final projected view, measured
in points. Positive Z points toward the viewer. Use the same coordinates
at 1× and 2× backing scales.

All four values must be finite, with `0 <= x < y <= 1` and `z < w`.
A valid crossing takes precedence over `contactWake`. Clearing the value
or supplying an invalid range restores the configured wake behavior.
The receiving burst is unchanged. Reduce Motion bypasses the transition.

#### Configuring a raster ray field

For a tiled reveal, assign a `RasterRayField` to the receiving transition.
The type is available through `import Swiftal` or `import SwiftalCore`.
Existing transitions need no changes. The following example assumes the
receiver already has a prism and a transition.

```swift
var rays = RasterRayField(tilePixels: 8, firstArrival: 0.2, lastArrival: 0.9,
                          flightDuration: 0.1, spread: 0.4, intensity: 0.8,
                          tail: 0.3, seed: 17)
rays.front = [0.2, 0.8, 0.8, 0.2]
rays.edges = [1, 4, 7, 10]
flow.prismTransition?.rayField = rays
```

`tilePixels` is the side of a square in physical pixels, from 1 through 256.
Pass the output texture's pixel dimensions to `grid(width:height:)` to get
the column and row counts. Each partial edge tile counts once. For example,
an 8-pixel tile spans 4 points at 2×, and a 101 × 59 pixel target uses
13 columns and 8 rows. A valid field takes priority over `drawing`.
When a ray reaches a tile, the entire tile starts sampling the current
frame at its final coordinates. The emitter shrinks with the number of
completed tiles. Set `intensity` to zero to inspect the tile mask alone.
The remaining interval after `lastArrival` is used for the optical close.

Arrival times and flight duration are fractions of the full burst.
Use `0 < flightDuration <= firstArrival < lastArrival <= 1`. The field
does not extend the burst deadline. The four `front` values define a cubic
Bézier curve. At each normalized coordinate along the short axis, the curve
gives the first position to fill along the long axis. All four values default
to 0.5. The four emitting prism edges default to `[0, 3, 6, 9]`.

Validation rejects nonfinite values, invalid timing and out-of-range tile
sizes. It clamps `spread`, `intensity`, `tail` and each `front` value to 0...1
and reduces each edge index modulo 12. The original configuration is unchanged.

### Glass optics around the emitter

Give an `OrbitLight` a `prism` to turn on the projected glass, grazing
reflections and refracted grid. Match the initial orientation (quaternion
in xyzw order), angular velocity in turns per second and focal distance
of the rigid spinning points. The light uses the same pivot and clock.
The refraction is a stylized projection on occupied glyphs. It does not
fill holes in the mesh. The core, optical flare and glass have their own
local coverage. Leave `prism` unset to keep diffuse lighting alone.

To protect a region from the moving light pattern, set
`vertex.receivesPrismLight = false` on its triangles and use the ambient
tint there when baking the mesh. The mask interpolates between vertices
and keeps the depth and transparency of the glyphs intact.

```swift
var light = ParticleAttraction.OrbitLight(ambient: ColorRGBA(hex: 0xe23851), emission: ColorRGBA(hex: 0x38cfff))
light.prism = .init(side: 16, axis: [0, 1, 0], orientation: [0, 0, 0, 1],
                    rate: 0.25, focalDistance: 72, liftAbove: 60)
flow.orbitLight = light
```

### Diffuse light on a stationary mesh

Use `ParticleAttraction.OrbitLight.diffuseColor` to bake a nearby emitter's
tint into a vertex before projection. The position, normal and source must
share a coordinate space. Choose a radius in model units. A mask of zero
leaves the ambient color untouched.

```swift
let light = ParticleAttraction.OrbitLight(ambient: ColorRGBA(hex: 0xb64250),
                                           emission: ColorRGBA(hex: 0x86d9ff))
let lit = light.diffuseColor(at: [1, 3, 0], normal: [0, -1, 0],
                             source: [0, 0, 0], radius: 8, strength: 0.12)
```

The tint falls off with distance and surface angle. Back-facing surfaces and
points outside the radius keep their ambient color. The result preserves
ambient alpha. For a pulsing orbit, assign the same light to `orbitLight` and
use the baked colors on the foreground glyph mesh.

## Render offscreen with Metal

Replace `Sources/Lens/main.swift` with this second program and run the same
command. It renders a 320 × 192 pixel image without opening a window.

```swift
import Swiftal

let context = try SwiftalMetalContext.shared()
let renderer = try MetalBackgroundRenderer(context: context)
let bounds = Rect2D(width: 160, height: 96)
var out = PrimitiveEmitter(bounds: bounds)
out.roundedRect(Rect2D(x: 20, width: 12, height: 96), fill: .cyan, cornerRadius: 0)
out.windowGlass(WindowGlass(.clear), in: bounds, cornerRadius: 16)
let scene = RenderScene(viewport: bounds.size, scale: 2, clearColor: .clear,
                        primitives: out.primitives, textRuns: out.textRuns)
let image = try await renderer.renderOffscreen(scene: scene)
print(image.width, image.height)
```

For a DSL root, `await SwiftalSnapshot.render(root:viewport:scale:)` returns an image,
scene and metrics. For live manual drawing, create `SwiftalMetalView(frame:renderer:)`,
rebuild the scene using the size and scale from `onViewportChange` and call
`renderer.submit(scene:)`. Use `renderOffscreen` for an image outside the live frame loop.

## Accessibility and lifetime

- The macOS example checks display settings at launch. For a live app observe
  `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` via the workspace
  notification center and update a signal. When Reduce Transparency or Increase
  Contrast is on, use opaque high-contrast fills and disable the compositor. Its
  update skips those settings, but the Metal lens needs your explicit fallback.
  Respect Reduce Motion by avoiding transitions and suspending decorative animation.
- On macOS, provide keyboard actions with `.focusable(id:action:)` and enable
  `allowsKeyboardFocus`. Add `.accessibility(label:role:pressAction:)` to custom
  controls. A painted glyph alone has no action or spoken label. Test with VoiceOver.
- Retain the window and model. Capture owners weakly in stored callbacks. Stop
  producers, cancel `SignalSubscription` instances, remove observers and unregister
  manually registered streams with `renderer.unregisterStream(_:)` when finished.
- Set `host.animationSuspended` when hidden and resume on return. After hiding,
  `await host.releaseResources(.transient)` frees frame buffers. Use
  `.allRecreatable` to also free the text caches of the view. A later submission
  can rebuild from the retained scene. Inspect `resourceSnapshot()` and
  `frameTimingSnapshot()` of `host.metalView.renderer`.
- A context shares its texture registry. Older revisions are ignored. Remove
  a key with `context.textures.remove(key)` only after the last consumer finishes.
  Removal affects all revisions of that name.
- `TextureKey.id` is a 32-bit hash of the name, the same in every process. If two
  names share an id, `register` returns false for the second name and its images draw
  nothing. A fault in the system log (subsystem `Swiftal`) shows both names as plain
  text. Rename one of them, and keep private data out of texture names.
- `SwiftalMetalContext.shared()` creates its context on the first call. If that call
  throws, later calls throw the same error. Use `SwiftalMetalContext(device:)` to retry.
