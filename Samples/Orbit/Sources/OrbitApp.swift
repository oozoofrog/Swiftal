import SwiftUI
import Swiftal

@main
struct OrbitApp: App {
    var body: some Scene {
        WindowGroup {
            OrbitSurface()
                .background(Color(red: 0.035, green: 0.047, blue: 0.098).ignoresSafeArea())
                .preferredColorScheme(.dark)
        }
        #if os(visionOS)
        .defaultSize(width: 880, height: 710)
        #endif
    }
}

private struct OrbitSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        do {
            #if os(tvOS)
            let platform = "tvOS"
            let scale: Float = 2
            #elseif os(visionOS)
            let platform = "visionOS"
            let scale: Float = 1.25
            #else
            let pad = UIDevice.current.userInterfaceIdiom == .pad
            let platform = pad ? "iPadOS" : "iOS"
            let scale: Float = pad ? 1.25 : 1
            #endif
            let root = OrbitScene(platform: platform, scale: scale, reducedMotion: UIAccessibility.isReduceMotionEnabled)
            let host = try SwiftalHostView(root: root, clearColor: .init(hex: 0x090C19))
            #if targetEnvironment(simulator)
            if let key = ProcessInfo.processInfo.environment["ORBIT_CHECK"], let id = UUID(uuidString: key) {
                Task { await OrbitCheck.run(host, platform: platform, id: id) }
            }
            #endif
            return host
        } catch {
            let message = UILabel()
            message.numberOfLines = 0
            message.text = "Swiftal could not initialize Metal. \(error)"
            message.accessibilityIdentifier = "orbit.error"
            return message
        }
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
