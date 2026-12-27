# Glass optics in SwiftalMetal

[Light comparison](glass-profiles.png) · [Dark comparison](glass-profiles-dark.png)

Swiftal renders all four profiles on macOS. The iOS names describe a reference appearance. They do not add a UIKit target. The comparison images use the same wave texture, a 264 × 140 pt panel, a 48 pt corner radius and a 2× output scale.

## Observations

The public design reference is [Apple’s Meet Liquid Glass](https://developer.apple.com/videos/play/wwdc2025/219/). The measurements below come from local test views and synthetic backgrounds.

| Reference | QuartzCore default.metallib SHA-256 |
| --- | --- |
| macOS 27.2.1 (26B131), AppKit, 2× | `c7fa32fbf5d0e08564b3d4cf7f3c489f641e1dca67145689e4bdcac17edfea8d` |
| iOS 27.3 (24C64), UIKit, iPhone 17e simulator, 3× | `8dce26acae31e6dc059a8a0c1fe36e98d4a9b906be71dcb8c33ed20a878f7100` |

- Both test view trees contained a backdrop layer with a `glassBackground` filter and SDF descendants, plus a portal and a vibrant color matrix. The Metal shader uses none of these private classes or filters. A separate optional Debug compositor uses private QuartzCore layers for cross-window effects. See [window glass](../README.md#experimental-macos-window-composition).
- Xcode 27.3 `metal-lipo` (macOS slice `air64_v29`) and `metal-objdump -d` showed 36 glass entries per library. The `glass_background_sdf_all_lpf` path contains a clamped circular falloff for distance-dependent displacements, logarithmic texture LOD selection, separate edge bleed and face color transforms. The foreground SDF path has separate displacement and aberration inputs. Static inspection cannot identify which variants or uniforms ran in a given frame.
- REA 6.8.0 rejected the raw metallib format. Its process capture `ev_1d2daba7efc921951f2bcb101f7e0617c0fda811ec392a46ac631bda84547a89` recorded the local analysis script reading the Xcode dumps and four light-appearance images per platform. The two selected SDF functions had matching opcode sequences across these builds. The comparison omits operands. Dark and small-view sweeps were separate shell experiments.

## Measurement

Draw a 128 pt period grayscale cosine with four quarter-cycle phase shifts. Use mean 0.5 and amplitude 0.30 on macOS or 0.26 on iOS. Overlay an empty `NSGlassEffectView` or a `UIVisualEffectView` containing `UIGlassEffect`. Capture the composited test window or simulator after settling. At each pixel compute the phase of `(I0 − I2) + i(I3 − I1)`, subtract the source phase, wrap to ±π, then multiply by 128 / (2π). Negate the right edge before averaging the two sides. Positive values mean the glass samples farther inside the shape. This measures the combined optical and compositing response.

| Light reference | Inward shift near 1 pt | Near 4 pt | Near 8 pt | Near 16 pt |
| --- | ---: | ---: | ---: | ---: |
| macOS regular | 30.9 | 18.2 | 9.3 | 1.2 |
| macOS clear | 39.4 | 23.2 | 13.2 | 3.5 |
| iOS regular | 10.1 | 6.6 | 2.9 | 0.1 |
| iOS clear | 37.4 | 22.0 | 10.9 | 0.9 |

The macOS views measured 640 × 140 pt with 50 pt corners. The iOS views measured 150 × 630 pt with 24 pt corners. Add 0.25 pt to each column inset for macOS and 0.5 pt for iOS. Radius sweeps from 8 to 70 pt on macOS and 12 to 48 pt on iOS changed straight-edge response little. Reducing height on a wide panel reduced displacement. Using the shorter dimension for both orientations is a modeling choice.

For a central gray step on macOS the regular and clear 10–90% widths were about 27 and 48 pt. On iOS, center modulation at periods 128, 64, 32, 16 and 8 pt was approximately 24, 14, 5, 1 and 0 for regular versus 63, 62, 61, 54 and 36 for clear (input amplitude 66.3/255). Dark UIKit clear gave the same result. Regular's 128 pt mean fell from 202 to 112. Dark Aqua also compressed highlights.

## Swiftal mapping and limits

1. Copy the previously painted scene at each glass band. Glass that is the first item has only the clear color behind it, so it reads one pixel instead and needs no copy. Only a profile band builds mip levels, with at most six reductions. This can add roughly one third to the backdrop allocation plus GPU work per band. Grouped contours share one capture. Explicit point controls still sample level zero and use the circular edge curve.
2. Differentiate the smooth union distance to get a screen-space normal. Blend local sizes across the bridge. Apply a circular cap for macOS or fitted power curves for iOS. All amplitudes, widths and color coefficients are Swiftal fits.
3. Sample one or two filtered scales in premultiplied color. Composite the face, tint, local edge bleed and directional reflection. Keep foreground glyphs and controls sharp. No new timers, host views, window capture or layout passes are required.
4. The Swiftal tests compare both edges at six insets for four profiles in two appearances and four smaller light panels (48 pt macOS and 44 pt iOS). In the recorded 144 comparisons the mean absolute difference was 0.27 pt and maximum 1.36 pt against rounded, side-averaged calibration values. This measures edge displacement on the fitted patterns only. The rendered light macOS step widths were 25.5 and 45 pt. Run `swift test --filter glass` on a Metal-capable Mac to check these tolerances and resource release.

The Metal model alone does not reproduce system-wide adaptive contrast, outer shadows, foreground spectral effects, sensor lighting, or WindowServer content behind a window. No physical iOS device or native GPU pass timing was measured. Empty scene pixels remain transparent. For an opaque fallback, use the explicit initializer with zero blur and refraction, opaque tint and zero specular.
