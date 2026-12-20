# SwiftalPreview on macOS and iOS

## Preview a view in Xcode Canvas

[Swiftal Canvas](../Tools/SwiftalCanvas) is a macOS source editor extension.
It works with a target that links `Swiftal` and a Swift file that imports it.
The extension edits the current buffer. Xcode builds the preview in your target.
You can use it without linking the separate `SwiftalPreview` product.

1. Open [SwiftalCanvas.xcodeproj](../Tools/SwiftalCanvas/SwiftalCanvas.xcodeproj)
   in Xcode. The project was created and tested in Xcode 27.3.
   Use the same [development signing team](https://developer.apple.com/documentation/xcodekit/creating-a-source-editor-extension)
   for the app and the extension. Run the **SwiftalCanvas** scheme on My Mac.
2. Enable **Swiftal** under **Xcode Source Editor** in System Settings.
   On recent macOS versions, look under **General → Login Items & Extensions**.
   Reopen Xcode.
3. Select one type name such as `Dashboard`, a simple `struct Dashboard: SwiftalView`
   declaration, or a single-line call such as `Dashboard(model: .sample)`.
   A name or declaration uses the zero-argument initializer. Supply a call
   with sample data if the view needs arguments. It must work at file scope.
4. Choose **Editor → Swiftal → Preview in Canvas**. If the [canvas](https://developer.apple.com/documentation/xcode/adding-previews-to-your-interface-files)
   is hidden, choose **Editor → Canvas** and resume the preview.

The command appends a `#if DEBUG` block and selects the name in the preview
title. Invoking it again finds that title and preserves any edits. Edit the
initializer in the block to change the sample data. Undo removes an insertion.
XcodeKit cannot open a hidden canvas or infer your app's dependencies.

### Try the Xcode fixture

1. Open [CanvasFixture.xcodeproj](../Tools/SwiftalCanvas/CanvasFixture/CanvasFixture.xcodeproj)
   in the Swiftal checkout. Keep the directory structure intact so Xcode can find
   the local package at `../../..`. Choose **CanvasFixture** and **My Mac** or an iOS simulator.
2. Open [ContentView.swift](../Tools/SwiftalCanvas/CanvasFixture/CanvasFixture/ContentView.swift)
   and show **Editor → Canvas**. The included **Swiftal · ContentView** preview
   starts at 72% and works without the extension. Run the app and move the slider
   to 90% or higher to turn the meter amber.
3. With the extension enabled, select just `LevelMeter(initialLevel: 72)` in the
   stored property and choose **Editor → Swiftal → Preview in Canvas**. The new
   **Swiftal · LevelMeter** preview appears alongside the original. Change `72`
   to `95` in the new preview to compare the two states. Running the command
   again selects the existing title and keeps your change.

![The generated LevelMeter preview at 72% in Xcode Canvas on macOS](swiftal-canvas.png)

The [SwiftPM example](../Tools/SwiftalCanvas/Example/Package.swift) shows a
network meter in [Dashboard.swift](../Tools/SwiftalCanvas/Example/Sources/Dashboard.swift).
To check the editor command against both examples and build the SwiftPM example,
run `Tools/SwiftalCanvas/Tests/check.sh` from the repository root on a Mac with Xcode selected.

## Live sharing and local compilation

[Live view sharing](#share-one-running-swiftal-view) works on macOS and iOS. Local source compilation and native module loading are available on macOS only.

A development host can build an adapter with a project's existing view sources and mount the result in its own window. Pointer events, text input and Metal drawing happen locally in that window. The application target continues to use its usual entry point and dependencies. Only the development host needs the `SwiftalPreview` product.

## Write a preview adapter

Compile a small Swift file alongside the project's views. Exclude the application entry point from this build. The adapter supplies one factory and can use the same internal model and view types as the application.

```swift
import AppKit
import Swiftal

@MainActor
func makePreview() throws -> NSViewController {
    let controller = NSViewController()
    controller.view = try SwiftalHostView(
        root: Text("Local preview"),
        clearColor: .clear,
        context: SwiftalMetalContext.shared()
    )
    controller.preferredContentSize = NSSize(width: 320, height: 160)
    return controller
}
```

Use a fresh model for each invocation. If a view can write preferences, send a notification or perform a destructive action, supply a test implementation for that operation. Release observers, rendering resources and other model leases when the host removes the controller.

## Build from trusted source

A developer build of the host needs to export the Swiftal symbols that previews use. Pass the host executable, the directory containing the matching Swiftal modules, and a private output directory to `PreviewCompiler(host:modules:output:)`. Compilation is synchronous and invokes the local Xcode toolchain. Perform it off the main actor.

- For a single reviewed string containing the view and adapter, use `compile(source:)`.
- To reuse existing sources, use `compile(project:adapter:)`. Put the factory in the adapter's `Sources/` directory and the following description in its `preview.json`. The adapter can live outside the project.

```json
{
  "libraries": [
    { "name": "Model", "sources": "Sources/Model" }
  ],
  "sources": "Sources/Views",
  "resourceDirectories": ["Resources", "Fonts"]
}
```

List dependent Swift libraries in build order. Source directories are relative to the project root. Resource directories are relative to the primary views directory. Use empty arrays when a project has no libraries or resources. The compiler skips `main.swift`, generates a `Bundle.module` accessor and compiles each build with a unique module name.

Check the product's `hostSHA256` against `compiler.hostDigest()` before reusing an existing build. Rebuild if the host changes. Use `product.bundle` and `product.sha256` when mounting, and retain the adjacent assets for as long as the preview can read them.

## Load and mount the compiled module

The compiler includes `PreviewModule.entrySource` as a separate Swift file in the same module as `makePreview()`. It supplies the versioned C entry symbol `swiftal_make_preview_v1`. The generated function transfers one retained controller on success or a retained error on failure. The loader consumes that reference and propagates factory errors to the caller.

The loader takes the file URL of a single Mach-O executable and the SHA-256 digest recorded when the build completed. Call it on the main actor.

```swift
import AppKit
import SwiftalPreview

@MainActor
func mount(in parent: NSViewController, executable: URL, digest: String) throws -> NSViewController {
    let child = try PreviewLoader.load(bundle: executable, sha256: digest)
    parent.addChild(child)
    child.view.frame = parent.view.bounds
    child.view.autoresizingMask = [.width, .height]
    parent.view.addSubview(child.view)
    return child
}
```

To unmount, call `child.view.removeFromSuperview()`, then `child.removeFromParent()` and release the host's reference. Repeated loads verify the file again and invoke the factory anew. Swift metadata and Objective-C classes can outlive the controller, so loaded images stay in memory until the host exits. Give every distinct build its own immutable path and Swift module name. Restart the host to reclaim code from previous builds.

## Trust boundary

Building and loading a preview executes native code with the host's permissions. Only use trusted local sources and a private build directory. Never let an incoming session or project manifest trigger execution automatically. The digest detects changes to the main executable since compilation. It cannot authenticate a project, validate its dependencies or protect against concurrent writes to the build directory. Keep the artifact and its resources read-only while loading. The application's host and the adapter must share a compatible Swiftal build and toolchain.

## Move a source document between environments

`PreviewTransfer` accepts one nonempty UTF-8 string of at most 1,048,576 bytes. The recipient gets a string to inspect. Receiving never starts a compiler, writes a file, loads a module or grants trust. Both Macs can use different local build paths because each recipient compiles the reviewed source against its own host.

### Any carrier that preserves bytes

```swift
let envelope = try PreviewTransfer.seal(source: source)
// Deliver envelope.ciphertext as bytes. Share envelope.key separately.
let reviewedText = try PreviewTransfer.open(envelope.ciphertext, key: envelope.key)
```

The binary format uses a fresh random 256-bit key, expressed as padded standard Base64. Keep the key on a separate trusted channel. The envelope consists of a 12-byte nonce, the ChaCha20-Poly1305 ciphertext and a 16-byte authentication tag, in that order. The authenticated additional data is the UTF-8 encoding of `SwiftalPreview/source/v1`. A receiver can implement this format independently of Swift. The envelope carries no clock, expiration time, addresses, filesystem paths or executable commands. Anyone who keeps both the bytes and the key can open it again.

For text-only channels on macOS, use `PreviewText.encode(source:)` and `PreviewText.decode(_:key:)`. Each line holds a numbered, printable part of the envelope. Deliver all lines, in any order, preserving each line's contents. Files, removable storage, message queues and one-way links can relay the same document without simultaneous connectivity.

### Direct TCP transfer

Call each method from a user action. Use separate tasks on the sender and receiver.

```swift
// Sender
try await PreviewTransfer.share(source: source) { port, key in
    // Present the temporary port and key privately to the user.
}

// Receiver
let receivedText = try await PreviewTransfer.receive(host: host, port: port, key: key)
```

The sender binds an automatically allocated port for up to 120 seconds. The first TCP connection consumes the invitation, including an unsuccessful authentication attempt. The receiver sends an authenticated empty ChaCha20-Poly1305 record with its own nonce and UTF-8 additional data `SwiftalPreview/tcp/receiver/v1`. The sender verifies this 28-byte record, sends one binary envelope and ends the stream. The shared key never traverses this connection. The transfer timeout is 30 seconds. Cancelling either active task closes its local socket.

Use an IPv4 address, IPv6 address or DNS name reachable from the receiver. Direct TCP depends on network routing and firewall rules. For isolated networks, carry the sealed document across an available medium. Share only the source needed for the view, redact proprietary data and secrets, and require a separate explicit review before building any received source.

### Local XPC on macOS

Embed a signed XPC service at `Contents/XPCServices/<Name>.xpc` in the developer host. Use its bundle identifier as `serviceName`, `CFBundlePackageType` of `XPC!`, and an `XPCService` dictionary with `ServiceType` set to `Application` and `RunLoopType` set to `dispatch_main`. Link the service entry point with SwiftalPreview.

```swift
import SwiftalPreview

@main
enum PreviewService {
    static func main() { PreviewXPC.runService() }
}
```

Invoke each client operation from its own user action. The host can check that its service is a separate process by comparing the reported PID with its own.

```swift
let service = "org.example.DeveloperHost.PreviewService"
let pid = try await PreviewXPC.servicePID(serviceName: service)
let key = try await PreviewXPC.share(source: source, serviceName: service)
// Later, on a new connection, after the user supplies the key
let receivedText = try await PreviewXPC.receive(key: key, serviceName: service)
```

The service name belongs to the containing application. For processes connected through an existing trusted XPC channel, retain a `PreviewXPC.LocalMailbox()` and pass its `endpoint` over that channel as an `NSXPCListenerEndpoint`. Both processes can then use `share(source:endpoint:)` and `receive(key:endpoint:)`. Both paths require the same effective user ID. Neither requires registering a persistent launch agent or opening a network port.

Each mailbox holds one encrypted document in memory for at most 120 seconds. A second deposit fails with `.busy` until the first is collected or expires. The service holds an XPC transaction during that interval. Each client request has an eight-second timeout. A process exit loses the in-memory document. A cancelled or interrupted client may miss a reply after the service has already accepted a request.

The sender uses a fresh envelope key and deposits the SHA-256 hash of a one-time proof alongside the ciphertext. The receiver computes the proof as HMAC-SHA256 over the UTF-8 bytes of `SwiftalPreview/xpc/redeem/v1` with the envelope key. A wrong proof leaves the slot intact. A matching proof consumes the slot before the encrypted bytes are returned, so only one competing receiver can collect them. The key and source stay with the clients. Keep the key private and inspect received code before choosing to compile it.

## Live preview transport on macOS and iOS

Use a separate `PreviewLiveLink` on each side. An explicit share action calls `listen(onReady:onConnect:onMessage:)` and presents the temporary port and private Base64 key from `onReady`. The invited viewer enters the address, port and key and calls `connect(host:port:key:onConnect:onMessage:)`. Both calls stay suspended until the session ends. Keep an obvious stop action on both sides and call `stop()` when the shared view closes or the viewer leaves. Cancelling the task also ends its session.

Only start sending the selected view after `onConnect`. Call `send(_:)` with one encoded frame from the host or one view event from the viewer. The transport supplies raw bytes to `onMessage`. The host must validate each event and restrict it to the selected view. Do not forward events to system input services or interpret them as executable commands. Share only a view whose displayed data and actions are appropriate for the invited viewer.

- The invitation expires after two minutes. The first connection closes the listener, even if authentication fails. The handshake allows 15 seconds and an authenticated session lasts at most 15 minutes.
- The peers exchange fresh random challenges and role-specific HMAC proofs of the invitation key. HKDF derives separate frame and event keys from the handshake. ChaCha20-Poly1305 authenticates each payload and its four-byte length with the next expected sequence number. Packet lengths and timing remain visible. Whoever has the invitation key can authenticate, so pass it over a separate trusted channel.
- The host accepts frames up to 4 MiB. While a write is in progress the application queue keeps only the latest subsequent frame. The viewer can send events up to 4,096 bytes each. A backlog of 256 waiting events causes the session to terminate on the next enqueue, preserving event order without silently dropping inputs. Invalid message sizes, failed authentication and out-of-order records also end the session.

## Share one running Swiftal view

The local development copy of a menu bar app can call `LiveApplicationSharing.install()` once on the main actor after AppKit starts. This adds an opt-in menu. The user chooses one visible Swiftal surface and grants the invited viewer control. Installation alone opens no listener. To embed sharing in a different host, keep a `PreviewLiveSession` on each side.

- `PreviewLiveSession()` defaults to `transport: .automatic`. Existing callers require no migration and `PreviewInvitation` keeps the same `(host, port, key)` format.
- `.automatic` starts a dual-stack host on the same port number (QUIC over UDP + TCP fallback) using one fresh 256-bit secret. The first peer to connect claims the single-use invitation and closes the sibling listener. An `.automatic` viewer tries QUIC + hardware VideoToolbox HEVC (`IOSurface` zero-copy, per-GOP stream reuse, and a 150 ms debounced lossless LZFSE idle settle frame) and falls back to TCP only when QUIC transport is refused or unavailable (never on authentication failure). Over TCP fallback or TCP-only relays, an `.automatic` viewer advertises `{"cap":"hevc1"}`; a matching host upgrades to `.tcpVideo` (hardware HEVC + 150 ms lossless settle over the authenticated ChaCha20-Poly1305 TCP stream with GOP-ordered queuing), while legacy hosts ignore the capability message and continue streaming `.tcpLossless` LZFSE frames.
- Callers can override the mode with `PreviewLiveSession(transport: .quicVideo)`, `PreviewLiveSession(transport: .tcpVideo)`, or `PreviewLiveSession(transport: .tcpLossless)`. Inspect `activeTransport` after connection to see which transport won.
- The sender awaits `share(root:onReady:onConnect:)`. Supply a view containing exactly one visible Swiftal host. Display the port and key privately until a connection arrives. Keep a visible stop control available.
- The receiver awaits `connect(host:port:key:onConnect:)`. Mount the controller passed to the callback, size its view to the container and remove it when the call returns. Invoke `stop()` to disconnect from either end.
- In `.tcpLossless` mode, the sender taps the actual final Metal pass, including effects, at up to 15 frames per second using lossless LZFSE-compressed BGRA8 frames (maximum decoded size 8,388,608 pixels, compressed record limit 4 MiB). In `.quicVideo` and `.tcpVideo` modes, the sender streams zero-copy `IOSurface` frames through hardware VideoToolbox HEVC at up to 60 fps and sends a lossless LZFSE settle frame after 150 ms of inactivity when it fits within the 4 MiB limit.
- Clicks, pointer movement, drags and two-axis scroll return to the source view's Swiftal handlers. The selected application's actions have their normal effects. Keep sensitive controls out of the selected view. Other windows, menus, native text editors, system shortcuts and keyboard input stay local. An app view that detaches requires a new invitation.

Code transfer and live interaction are independent. A source file runs on the receiving Mac after review. During a live session, the original process owns the model and handles every interaction. The receiving side needs no app source.

### iPhone touch controls and lifecycle

On macOS, construct `PreviewInvitationView(port:key:)` inside the sharing session’s ready callback to display a QR code with a selectable host. Remove it when a peer connects or the invitation expires. On iOS, parse a scanner result with `PreviewInvitation(text:)`, display the destination and let the user confirm it before calling `connect`. The invitation contains a bearer key. Do not log the scanner payload or turn it into a URL.

Call the same main-actor APIs from UIKit. An iPhone viewer receives a standard `UIViewController` from `connect(host:port:key:onConnect:)`. An iOS sender supplies a `UIView` containing one visible `SwiftalHostView` to `share(root:onReady:onConnect:)`. Include a meaningful `NSLocalNetworkUsageDescription` in the app when using the local network. Keep invitation keys out of preferences, logs and restored state.

- Tap and release inside the image to click. Touches beginning in a letterbox have no effect.
- Move one finger at least eight points to scroll. Scrolling never sends a click.
- Hold for 0.4 seconds before moving eight points to drag. Leaving the image, rotating the viewer, adding another finger or interrupting a gesture releases a drag.

The session ends when the viewer detaches, the shared host leaves its window, the active app is interrupted, or the app enters the background. Supply a fresh invitation to reconnect.

### Host-approved sharing on macOS

A development host with its own approval interface may check `LiveApplicationSharing.canShareSingleView` before presenting a request. The check opens no listener and grants no permission. Obtain explicit approval for the visible view and the actions that the recipient may take. Only then call `LiveApplicationSharing.shareApprovedView(onReady:onConnect:)` in a task the host can cancel.

The call requires exactly one visible Swiftal surface and excludes concurrent menu sharing. The ready callback receives a port bound to IPv4 loopback and a private single-use key. Return the invitation only to the approved recipient over your existing authenticated channel. Throw from the callback if the delivery fails or the approval is no longer valid. The sharing menu displays the current state and allows stopping the session without exposing its invitation.

Cancel the task on approval revocation. The invitation expires after two minutes and a connected session ends after 15 minutes at most. Losing the selected view, hiding its window or quitting the app also ends the session. The library does not open an external listener or initiate an outbound connection in this mode.
