# Aster

Aster is a Korean-language Swiftal sample. The five planets and their measurements are fictional. Choose a planet, watch its orbit, change the comparison metric and save an entry in the observation journal. Entries last for the current window session.

## Windows and macOS

From the repository root, run the same command on either desktop.

```sh
swift run -c release Aster
```

Windows x64 uses Win32, Direct3D 11 and GDI. Install Swift for Windows, Visual Studio C++ Build Tools and the Windows SDK. macOS 14 or later uses AppKit, Core Text and Metal. Use a Swift 6 toolchain with the macOS SDK. On Windows, close any running copy of the executable before rebuilding it in the same directory.

## Apple devices and simulators

On a Mac, open [Aster.xcodeproj](Aster.xcodeproj) in Xcode with Swift 6 support. Choose the **AsterApp** scheme, select a destination and press Run. For a physical device, select a signing team and use a bundle identifier available to that team. Keep the project in this checkout so the local Swiftal package and its shader resources resolve.

| Destination | Minimum version | Controls |
| --- | --- | --- |
| Mac | macOS 14 | Click or Tab and Return |
| iPhone and iPad | iOS and iPadOS 17 | Tap and scroll vertically |
| Apple TV | tvOS 17 | Move focus and press Select |
| Apple Vision Pro | visionOS 1 | Look and pinch in the 2D window |

[DesktopApp.swift](Sources/DesktopApp.swift) launches the native desktop host. [MobileApp.swift](Sources/MobileApp.swift) embeds the UIKit host in a SwiftUI window. All hosts use [the same screens](Sources/Explorer.swift), [catalog](Sources/Catalog.swift) and [planet geometry](Sources/PlanetArt.swift). Narrow or short windows switch to a single scrolling column with fixed tabs.

## Checks

From the repository root, exercise keyboard focus, hit testing, resize behavior and mesh data, then render through the desktop GPU backend.

```sh
swift test --filter AsterTests
swift run -c release Aster --smoke-test
```

The smoke check drives Swiftal directly. For native input, try these steps on each destination.

1. Select **Pelagos** in **행성 탐색** and open **궤도 보기**.
2. Choose **5×** and check that the day counter advances. Press **일시 정지**, then **재생**.
3. In **데이터 분석**, select **위성 수 (개)** and compare the bars with the list. Change the window size or rotate the device and check that Pelagos stays selected.
4. Open **관측 기록**, select **열기** on an entry and return to the journal to remove it. On a small display, scroll down to reach the last entry.
