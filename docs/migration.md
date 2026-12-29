# Migration guide

## From 0.25

Swiftal now uses Swift Concurrency only. Layout runs on an actor, and the engine, its callbacks and all view
handlers live on the main actor. The compiler finds most of the changes below. The entries marked **Runtime**
compile without a change but behave differently.

### Requirements

Swiftal needs Swift 6.2 and macOS, iOS, tvOS or visionOS 26. Raise both lines in your package:

```swift
// swift-tools-version: 6.2
platforms: [.macOS(.v26), .iOS(.v26), .tvOS(.v26), .visionOS(.v26)]
```

### `buildSceneSync` is gone

Layout never runs on the main thread, so a caller awaits it.

```swift
// Before
let scene = engine.buildSceneSync(viewport: size, scale: 2)

// After
let scene = await engine.buildScene(viewport: size, scale: 2)
```

Use `update` where a window or layer must change in the same step as the scene. The engine publishes nothing
between the changes and the end of `apply`.

```swift
// Before
isExpanded.value = true
let scene = host.engine.buildSceneSync(viewport: size)
window.setFrame(frame, display: false)

// After
await host.engine.update(viewport: size) {
    isExpanded.value = true
} apply: { commit in
    window.setFrame(frame, display: false)
    _ = commit()  // returns the scene
}
```

`apply` can return without a call to `commit`. The engine then keeps its old scene and viewport. Overlapping
updates run in the order of their calls.

A synchronous caller, such as an `NSView` method, starts a task: `Task { await engine.buildScene() }`. Do not block
the main thread until the task ends. The scene is published on the main actor, so the wait would never end.

### `SwiftalEngine` is a main-actor class

Input, focus, scroll, camera and hit-test methods stay synchronous and return the same values. Call them from the
main actor. Other code awaits them.

```swift
// Before, on any thread
let passes = engine.layoutPassCount

// After, outside the main actor
let passes = await engine.layoutPassCount
```

`SwiftalEngine.layoutQueueLabel` is gone, because no layout queue exists.

**Runtime:** The process stops if a synchronous engine method runs outside the main actor. In a Dispatch closure the compiler
only warns about such a call, also in Swift 6 mode. Before, any thread could call `invalidate()` and the other methods.

```swift
// Before, in a Dispatch callback
engine.invalidate()

// After
Task { @MainActor in engine.invalidate() }
```

**Runtime:** `layoutPassCount` counts each completed pass. This includes a pass whose `update` did not commit.

### Write signals on the main actor

`Signal.update`, `subscribe` and `version`, and `SignalSubscription`, are isolated to the main actor.

```swift
// Before
func receive(_ sample: Sample) { status.update { $0.apply(sample) } }

// After
@MainActor
func receive(_ sample: Sample) { status.update { $0.apply(sample) } }
```

**Runtime:** `value` and `peek()` stay synchronous, but the process stops if you use them on another thread. In a Dispatch
closure, `update`, `subscribe` and `SignalSubscription.cancel()` compile with a warning and then stop the process too. Hop first:

```swift
// Before, in a URLSession or Dispatch callback
progress.value = fraction

// After
Task { @MainActor in progress.value = fraction }
```

**Runtime:** In `body`, `value` is the value from the start of the pass. The process stops on a write in `body`, and
on a read or write in a task that `body` starts. Read the signal in `body` and give the value to the task.

**Runtime:** A subscription handler runs on the main actor. It ran on the thread of the writer before.

### View handlers are `@MainActor @Sendable`

This applies to `Button`, `onTap`, `onTouches` and the other gesture modifiers, `focusable`, the controls, text input,
`AccessibilityNode.pressAction` and `adjustAction`, and `MenuRequest.onSelect`. Inline closures compile as before. Change the
type of a handler that you store or pass on, and remove hops to the main actor.

```swift
// Before
let save: @Sendable () -> Void = { Task { @MainActor in library.save() } }

// After
let save: @MainActor @Sendable () -> Void = { library.save() }
```

The compiler does not name the handler if `condition ? handler : nil` contains one of the old type. It reports `failed to produce
diagnostic for expression; please submit a bug report`, often on another line of the same expression. The fix is the same:

```swift
// Before
func row(_ id: String, isEnabled: Bool, action: @escaping @Sendable () -> Void) -> some SwiftalView {
    Text(id).focusable(id: id, action: isEnabled ? action : nil)
}

// After
func row(_ id: String, isEnabled: Bool, action: @escaping @MainActor @Sendable () -> Void) -> some SwiftalView {
    Text(id).focusable(id: id, action: isEnabled ? action : nil)
}
```

**Runtime:** Without the hop, the handler finishes before the input call returns.

### Engine and host callbacks run on the main actor

The type of `onScenePublished`, `onScrollChange`, `onScrollRegionChange`, `onTransformChange`, `onPresentMenu`,
`onBeginTextEditing` and `onEndTextEditing` is now a `@MainActor @Sendable` closure.

```swift
// Before, on the layout queue
engine.onScenePublished = { scene in
    DispatchQueue.main.async { model.show(scene) }
}

// After
engine.onScenePublished = { scene in model.show(scene) }
```

**Runtime:** `onScenePublished` runs on the main thread, once for each published scene and in publish order. Keep it
short. The renderer calls that it makes belong to the same group as the scene.

### `SwiftalSceneConsumer` is a main-actor protocol

The new `beginUpdate()` and `endUpdate()` enclose the calls for one published scene. Both have an empty default. A class that
conforms becomes main-actor isolated. Mark it `nonisolated` if other threads use it.

```swift
// Before
final class Recorder: SwiftalSceneConsumer, @unchecked Sendable { /* a lock around the scenes */ }

// After
final class Recorder: SwiftalSceneConsumer { /* plain properties */ }
```

### `SwiftalSnapshot.render` is async

```swift
// Before
let image = try SwiftalSnapshot.render(root: Panel(), viewport: size).image

// After
let image = try await SwiftalSnapshot.render(root: Panel(), viewport: size).image
```

### The renderer lives on the main actor

`MetalBackgroundRenderer` and all methods of `SwiftalMetalView` are main-actor isolated. Before, any thread could call them.
Each view draws on its own thread, so a busy main thread does not stop running animations or streams.

These members wait for that thread and are now `async`. Add `await`:

- `SwiftalHostView`: `performanceSnapshot()`, `frameTimingSnapshot()`
- `MetalBackgroundRenderer`: `metrics`, `lastPresentedClock`, `frameTimingSnapshot()`, `render(to:at:)`, `renderOffscreen(…)`,
  `measureSubmittedFrame(…)`, `benchmarkOffscreen(…)`

```swift
// Before
let image = try renderer.renderOffscreen(scene: scene)
let before = hostView.performanceSnapshot()

// After
let image = try await renderer.renderOffscreen(scene: scene)
let before = await hostView.performanceSnapshot()
```

**Runtime:** Outside `beginUpdate()` and `endUpdate()`, each renderer call may appear in a frame of its own.

### Preview images arrive on the shared pool

`setPreviewFrameHandler(_:)` calls its handler from a task of the shared pool instead of a private serial queue: still one call at a
time, in order. Do not block in the handler. Give long work to an actor of your own.

### Streams have no observers

`GPURingStream` and `GPUNumericStream` lose `setObserver(_:)`, `addObserver(_:)` and `removeObserver(_:)`. All other members stay
synchronous, and any thread can still call them. Views do not need the observers. If your own code must know about a change, tell it
where you write the sample, or compare `generation`.

```swift
// Before
stream.addObserver { _, _ in updateLabel() }
stream.push(value)

// After
stream.push(value)
updateLabel()
```

**Runtime:** A read during a `replace` on another thread returns the history before it.

### Do not occupy the main actor

**Runtime:** A scene is published by a main-actor job. While another main-actor job runs, Swiftal calls no callback and
input works on the old scene. A frame can show a new scene in that time only if its layout pass has started. When more
work follows your last write in the same turn, call `startLayout()` first:

```swift
total.value = newTotal
host.engine.startLayout()
rebuildIndex()  // long work on the main actor
```

A scene waits for the main actor in every case if the engine has an `onScenePublished` callback, if the scene comes from
`update` or `buildScene`, while a native text editor is open, and with `usesWindowCompositor`.

`NSApplication.run()`, `NSAlert.runModal()` and similar nested loops are such a job if a `Task` or a top-level `await` starts
them. Call them from an event handler or from synchronous top-level code.

```swift
// Before
Button("Add") { Task { @MainActor in askForName() } }  // askForName() calls runModal()

// After
Button("Add") { askForName() }
```

### `CoreTextMeasurer` caches only during layout

**Runtime:** Calls from `body` and the layout pass use the caches of the engine. Any other call shapes the text
again. Keep the result if you measure the same text often.

```swift
// Before, in a mouse-move handler
let width = CoreTextMeasurer.shared.measure(title, font: font).width

// After, once for each new title
titleWidth = CoreTextMeasurer.shared.measure(title, font: font).width
```

### Choose the persistent timeline first

**Runtime:** The first use of `GPUMotionClock` fixes its timeline. A later call to `usePersistentTimeline()` stops the
process. A default start time, such as the one in `GPUTimeline(duration:)`, is a use.

```swift
// Before
let start = GPUMotionClock.now()
GPUMotionClock.usePersistentTimeline()

// After
GPUMotionClock.usePersistentTimeline()
let start = GPUMotionClock.now()
```

### Texture names can collide

**Runtime:** `TextureKey.id` is a hash of the name. It was a counter before. If two names share an id, `register`
returns false for the second name, and its images draw nothing. The system log (subsystem `Swiftal`) shows both names.

```swift
// Before: false meant only that a newer revision is registered
context.textures.register(texture, for: key)

// After: false can also mean that you must rename the key
if !context.textures.register(texture, for: key) { print("Not registered: \(key.name)") }
```

### `SwiftalMetalContext.shared()` keeps its first error

**Runtime:** If the first call throws, each later call throws the same error. Create a context to try again.

```swift
// Before
let context = try SwiftalMetalContext.shared()  // a second call tried again

// After
guard let device = MTLCreateSystemDefaultDevice() else { throw MetalRenderError.noDevice }
let context = try SwiftalMetalContext(device: device)
```

### Each view has its own glyph page

Views of one `SwiftalMetalContext` no longer add glyphs to one common page. A new view can start with the page of an
open one and keeps it until it draws another glyph. `atlasBytes` and `atlasPageCount` of a context count each page once,
and the snapshot of one renderer counts only the pages that it uses. `SwiftalMetalContext.purgeUnusedResources()` is gone,
because each view frees its own page and text caches.

```swift
// Before
context.purgeUnusedResources()

// After, for each view that is hidden: also frees its frame buffers and ends its preview
await renderer.releaseResources(.allRecreatable)
```

### A view that rests gives memory back

One second after its last frame, a view in a window keeps only the drawable on the
screen. It frees its other drawables and its offscreen textures, and the next frame
makes them again. Do not read `drawableSize` from the layer of a `SwiftalMetalView`:
it is 1 x 1 during a rest. Use the bounds and the scale of the view.

### The texture registry lives on the main actor

`SwiftalTextureRegistry` and its members are main-actor isolated. From another thread, let `upload(_:for:)` copy the image there and
register it:

```swift
// Before, on a decode queue
try host.textures.register(image, for: key)

// After, in a background task
let textures = await host.textures
try await textures.upload(image, for: key)
```

If you draw a texture yourself, let the completion handler of its command buffer start a main-actor task. `MTLTexture` is not
`Sendable`, so tell the compiler that the drawn texture is safe to pass on:

```swift
// Before
buffer.addCompletedHandler { _ in textures.register(texture, for: key) }

// After
nonisolated(unsafe) let drawn = texture  // nothing writes to it after this command buffer
buffer.addCompletedHandler { _ in
    Task { @MainActor in textures.register(drawn, for: key) }
}
```

### Statistics are async

`resourceSnapshot()` of a host, a renderer and a `SwiftalMetalContext`, and `frameTimingSnapshot()` of a context, now need `await`. They
ask each view, and a frame no longer writes statistics for the whole context.

**Runtime:** The snapshot of one renderer describes only that renderer, so its `activeRendererCount` is 1. Pipelines that only some
scenes need (images, morphs, 3D) count once for each view that uses them. A closed view leaves the counts at once, also when the GPU
still reads its last glyph page. The context asks one view after the other, so views that change meanwhile can give a sum that was
not true at any one moment.

### `PreviewTransfer.share` waits for the receiver

**Runtime:** `share(source:onReady:)` returns when the receiver has the whole document and closes the connection. Before, it returned
when the last byte left the sender. The formats of all preview connections are the same, so 0.25 and this version can connect to each other.

### Generated Xcode previews

A `#Preview` from Swiftal Canvas calls `buildSceneSync`. Delete the generated `#if DEBUG` block and choose
**Editor → Swiftal → Preview in Canvas** again.
