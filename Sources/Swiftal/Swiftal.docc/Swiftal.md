# ``Swiftal``

Build a Metal scene with declarative controls, live GPU data and glass effects.

## Install Swiftal 0.18.0

Use Swift 6.0+ and Metal on macOS 14+, iOS or iPadOS 17+, tvOS 17+ or visionOS 1+.
Add `https://github.com/oozoofrog/Swiftal.git` in Xcode, select version `0.18.0`
and link the `Swiftal` library. For a SwiftPM manifest, use
`.package(url: "https://github.com/oozoofrog/Swiftal.git", exact: "0.18.0")`
and add `.product(name: "Swiftal", package: "Swiftal")` to your app target.

Include the SwiftPM resource bundle. macOS uses the precompiled Metal library
when present. UIKit builds compile the bundled shader source for the current GPU.
Handle initialization failures such as `MetalRenderError.noDevice` with a native error view.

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
    let increment: @Sendable () -> Void = { count.update { $0 += 1 } }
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
The [Orbit sample](https://github.com/oozoofrog/Swiftal/blob/v0.18.0/Samples/Orbit/README.md)
is a standalone SwiftPM client in the source release. From `Samples/Orbit`,
run `./verify.sh ios "$UDID"` for a booted iPhone or iPad simulator.
Replace `ios` with `tvos` or `visionos` and use the matching simulator ID.

AppKit menus, the rich text editor, external window composition and
process measurements are macOS-specific. `SwiftalProcessProbe.sample()` returns
nil on UIKit platforms. Simulator builds omit drawable presentation timing.
Use `host.engine` for scene state and `host.metalView.renderer` for renderer
metrics. The UIKit view pauses drawing when its scene deactivates.

## Set up a standalone macOS executable

For a standalone example, create an empty directory containing this `Package.swift`.
The exact version keeps the examples reproducible.

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lens",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/oozoofrog/Swiftal.git", exact: "0.18.0")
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
- Keep `body` and canvas closures free of AppKit access. They run on the layout queue.
  Read `signal.value` there to track dependencies. Use `peek()` for an untracked read
  and `update` for an atomic mutation. Group changes with `host.engine.withBatchedUpdates`.
  Host input handlers run on the main thread. Direct signal subscriptions run on the writer's thread.
- For fast samples, keep a `GPURingStream(capacity:minValue:maxValue:)` in the model,
  bind it to `Sparkline(stream:)` and call `push(_:)`. Reading samples into the view
  tree on every tick defeats the stream's layout savings.
- On macOS, address a scroll region with `host.setScrollOffset(_:forRegion:)` or a transform
  group with `host.setTransform(id:offset:scale:)`. For a `Viewport3D` containing
  `Surface3D` layers, use `setCamera3D(_:forViewport:)` and `setSpatialTransform(_:forLayer:)`.
  Keep IDs stable across rebuilds.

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
[Notes sample](https://github.com/oozoofrog/Swiftal/blob/v0.18.0/Samples/Notes/README.md)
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
For a complete working pair see the [demo window](https://github.com/oozoofrog/Swiftal/blob/v0.18.0/Sources/SwiftalDemo/GlassDemoWindow.swift).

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
let image = try renderer.renderOffscreen(scene: scene)
print(image.width, image.height)
```

For a DSL root, `SwiftalSnapshot.render(root:viewport:scale:)` returns an image,
scene and metrics. For live manual drawing, create `SwiftalMetalView(frame:renderer:)`,
rebuild the scene using the size and scale from `onViewportChange` and call
`renderer.submit(scene:)`. Use `renderOffscreen` for synchronous readback outside the live frame loop.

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
  `.allRecreatable` to also purge unused context resources. A later submission
  can rebuild from the retained scene. Inspect `host.metalView.renderer.resourceSnapshot()` and `host.metalView.renderer.frameTimingSnapshot()`.
- A context shares its texture registry. Older revisions are ignored. Remove
  a key with `context.textures.remove(key)` only after the last consumer finishes.
  Removal affects all revisions of that name.
