# Swiftal 1.0 roadmap

**Swiftal is a declarative, GPU-native UI framework for real-time applications on Apple platforms.**

Our goal for 1.0 is for teams to ship a Metal-backed screen in a SwiftUI, AppKit
or UIKit app and update Swiftal throughout 1.x without rewriting that screen.

A live dashboard should keep drawing as samples arrive, respond to input and
resume with current data after the app returns to the foreground. A document
editor should preserve text composition and focus while the surrounding UI changes.
These are the workflows we will use to decide when 1.0 is ready.

This is the release plan. For features available today, see the
[installation guide](README.md) and [API manual](Sources/Swiftal/Swiftal.docc/Swiftal.md).

## Priorities on the way to 1.0

The version ranges indicate the planned sequence. We will advance when the
corresponding work is verified. Individual version numbers may change.

| Target | What developers should be able to do |
| --- | --- |
| 0.21–0.24 | Choose a supported API and understand how state updates, callbacks and resource lifetimes work. |
| 0.25–0.29 | Embed a Swiftal screen in SwiftUI, pass state across the boundary and use native input and accessibility features. |
| 0.30–0.39 | Check frame timing, layout work and resource use against repeatable measurements on hardware. |
| 0.40–0.49 | Build a first screen using the installation guide, DocC, previews and standalone samples. |
| 0.90.0 | Review the frozen public API and migrate existing 0.x clients using the [migration guide](docs/migration.md). |
| 1.0.0-rc.1 | Install the tagged candidate in client apps and run the release checks below. |
| 1.0.0 | Ship against the documented API with source compatibility across 1.x. |

## What stays compatible

Swiftal [re-exports Core, DSL and Metal](Sources/Swiftal/Swiftal.swift).
Before the API freeze, review each library product, including SwiftalPreview,
and publish the supported declarations and their platform availability.
The planned 1.x source compatibility guarantee covers both Stable and Advanced APIs.

| Category | Intended scope | Policy for 1.x |
| --- | --- | --- |
| Stable | Views, layout, signals, canvas, controls and app hosts | Preserve source compatibility and documented behavior. |
| Advanced | Supported scene, Metal context and custom rendering interfaces | Apply the same guarantee to documented extension points. |
| Experimental | Opt-in preview experiments and private macOS window composition | Identify these explicitly and isolate them from supported APIs. They may change. |
| Internal | GPU buffer layouts, shader encodings and renderer optimizations | Keep implementation details out of the supported public interface. |

For example, a client should be able to set `Vertex3D.isUnlit` and
`receivesPrismLight` independently. The renderer can change how it packs those
flags into a vertex. Check compatibility by building unchanged client source
against each 1.x candidate and comparing the public API with the frozen baseline.

## Release checks

### Integration and input

- Provide a SwiftUI wrapper for the AppKit and UIKit hosts. Demonstrate state
  updates in both directions, resizing, removal and reattachment. Use
  [Orbit's current adapter](Samples/Orbit/Sources/OrbitApp.swift) as a starting point.
- Keep the [concurrency rules](Sources/Swiftal/Swiftal.docc/Swiftal.md#concurrency)
  current for view evaluation, signal subscriptions and host callbacks. The types
  put callbacks on the main actor. Verify their order during direct input and
  layout changes. Include the case where shrinking scrollable content forces the
  host to correct its scroll offset.
- Verify keyboard navigation, focus, VoiceOver actions, Reduce Motion and
  Reduce Transparency where applicable. Check that rotation and window resizing
  keep hit targets aligned with their content.

### Rendering and resource use

- After initial layout, verify **zero additional layout passes** when only
  `GPURingStream` samples or GPU-driven motion change. Confirm the rendered
  output advances. Measure updates that change text or layout separately.
- Verify that a static, settled scene stops requesting frames. Hide and restore
  an active screen, then confirm that rendering resumes with current data.
- Repeat host creation, display and teardown. Check that subscriptions and
  GPU resources are released and that memory use stabilizes after warm-up.
- Run the [tests and Release benchmark](README.md#running-locally) on a Metal-capable
  Mac. Confirm the GPU checks actually ran. Record hardware, OS, workload and
  frame timings so regressions can be reproduced. Measure presentation and
  input latency on 60 Hz and 120 Hz displays separately from offscreen throughput.

### Representative apps

| Workflow | Evidence for release |
| --- | --- |
| Live HUD, as in AIStats and Cydeck | Stream charts while interacting with controls, run GPU effects, then hide and restore the overlay. Check layout counts, responsiveness and sustained resource use. |
| [Notes](Samples/Notes/README.md) on macOS | Compose Korean and Japanese text, change focus, switch documents and reopen saved notes. Verify text, formatting and attachments survive. Exercise save failure and recovery. |
| [Orbit](Samples/Orbit/README.md) | Change and pause the scene using touch on iPhone and iPad, remote focus and selection on Apple TV, and indirect input in a 2D visionOS window. Resume after backgrounding. |

Use the [platform support table in the README](README.md) to plan coverage.
Record the OS versions and devices tested, including minimum supported versions,
and distinguish simulator checks from hardware runs. Orbit's automated check
drives the engine directly. Verify native input separately.

### Package and upgrade

Build the standalone samples against the published release candidate in place
of their local path dependency. Verify shader resources, first frame and input
in a Release build. Run the same checks in dependent apps using the published
package before releasing those apps. Publish the compatibility list, migration
guide and verified platform coverage with 1.0.

## Beyond 1.0

Full SwiftUI feature parity, watchOS, immersive visionOS spaces, a physics
engine, broader 3D tooling and additional particle or optical effects can evolve
independently of this release. Private WindowServer composition stays experimental
and excluded from ordinary Release builds.
