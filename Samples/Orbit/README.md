# Swiftal Orbit

Orbit is a standalone SwiftPM client of the local Swiftal package. It builds three apps from one scene. The iOS app adapts to both iPhone and iPad. The SwiftUI window embeds a UIKit host. Swiftal lays out the content, draws the text and controls, and animates the curves on Metal.

| Build argument | App | Deployment target | Input |
| --- | --- | --- | --- |
| `ios` | OrbitMobile | iOS / iPadOS 26 | Tap a control |
| `tvos` | OrbitTV | tvOS 26 | Move focus with the remote and press Select |
| `visionos` | OrbitSpatial | visionOS 26 | Look at a control and pinch in the 2D window |

Use **Next orbit** to cycle through Tidal, Solar and Iris. **Pause** freezes the rotor at the current angle. **Play** resumes it. When Reduce Motion is enabled at launch, the sample starts paused.

Select **Particles** to animate fragments of the orbit artwork. **Next** cycles
through seven presets, **Replay** restarts the current preset and the speed button
cycles between 1×, 2× and 0.5×. **Back** returns to the selected orbit. The title
and controls remain outside the particle region.

## Run a simulator check

Use an Apple Silicon Mac with Xcode, the corresponding SDK and a booted simulator. From this folder, list booted simulators and pass the matching identifier to the check.

```sh
xcrun simctl list devices booted
./verify.sh ios "$IPHONE_UDID"
./verify.sh ios "$IPAD_UDID"
./verify.sh tvos "$TV_UDID"
./verify.sh visionos "$VISION_UDID"
```

Each invocation builds the standalone client, installs its app on the specified simulator, relaunches it and waits for a unique result. A failure or a timeout produces a nonzero exit status. The app stays open for interactive checks.

The check waits for text and a completed Metal frame, three more frames with no new scene serial, a transition to Solar through Swiftal hit testing, a pause and a resumed GPU frame. It then checks particle mode, double speed, a preset change, replay and return to Solar. Counters are cumulative for this run. They measure completed work and do not represent a frame rate. The smoke check drives the Swiftal engine. Test native touch, remote focus and indirect input separately using the controls above.

## Build and launch without the check

```sh
app=$(./build.sh ios)
xcrun simctl install "$IPHONE_UDID" "$app"
xcrun simctl launch "$IPHONE_UDID" dev.swiftal.orbit.ios
```

The other bundle identifiers are `dev.swiftal.orbit.tvos` and `dev.swiftal.orbit.visionos`. Build products go to the sample's `.build` directory or to `EYEBUILD_DIR` when set. The script prints the app path to stdout. For a device SDK compile and link check, run `./build.sh ios device`, `./build.sh tvos device` or `./build.sh visionos device`. These builds lack a provisioning profile and are not ready for installation on hardware.

## What to inspect

- [OrbitApp.swift](Sources/OrbitApp.swift) configures the window and host for each destination.
- [OrbitScene.swift](Sources/OrbitScene.swift) uses Swiftal stacks, Canvas, Signal, focusable buttons and a GPU rotor.
- [OrbitCheck.swift](Sources/OrbitCheck.swift) runs only on a simulator when launched by the verification script.
- [UIKitHost.swift](../../Sources/Swiftal/UIKitHost.swift) maps scene elements to native interaction targets and accessibility elements.

The UIKit sample covers the shared 2D renderer. It does not exercise native text editors, system menus, external-window refraction, immersive spaces or every Swiftal control.
