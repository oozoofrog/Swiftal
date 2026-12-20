import SwiftUI
import Swiftal

@main
struct CanvasFixtureApp: App {
    var body: some Scene {
        WindowGroup {
            FixtureSurface()
                .frame(minWidth: 320, minHeight: 280)
                .ignoresSafeArea()
        }
        #if os(macOS)
        .defaultSize(width: 480, height: 360)
        #endif
    }
}

#if os(macOS)
private struct FixtureSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        do {
            return try SwiftalHostView(root: ContentView())
        } catch {
            return NSTextField(wrappingLabelWithString: error.localizedDescription)
        }
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#else
private struct FixtureSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        do {
            return try SwiftalHostView(root: ContentView())
        } catch {
            let label = UILabel()
            label.numberOfLines = 0
            label.text = error.localizedDescription
            return label
        }
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
