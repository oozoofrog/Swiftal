import Swiftal

private struct Dashboard: SwiftalView {
    var body: some SwiftalView {
        VStack(alignment: .leading, spacing: 16) {
            Text("SWIFTAL   /   NETWORK").font(.caption).foregroundColor(.cyan)
            Text("64.8 Mbps").font(.init(size: 28, weight: .bold)).foregroundColor(.white)
            HStack(spacing: 4) {
                ForEach(0..<24) { index in
                    RoundedRect(fill: index < 16 ? .cyan : .track)
                        .frame(width: 8, height: 28)
                }
            }
        }
        .padding(24)
        .background(.surface, cornerRadius: 18)
    }
}

#if DEBUG
import struct SwiftUI.Image
import protocol SwiftUI.PreviewModifier
import protocol SwiftUI.View
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#Preview("Swiftal · Dashboard", traits: .fixedLayout(width: 420, height: 280), .modifier(DashboardStill())) {
    do {
        return try DashboardStill.host()
    } catch {
        #if os(macOS)
        return NSTextField(wrappingLabelWithString: error.localizedDescription)
        #else
        let label = UILabel()
        label.numberOfLines = 0
        label.text = error.localizedDescription
        return label
        #endif
    }
}

private struct DashboardStill: PreviewModifier {
    static func host() throws -> SwiftalHostView {
        try SwiftalHostView(root: Dashboard()
            .frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    // Canvas can capture the view before its Metal layer presents a frame.
    static func makeSharedContext() async throws -> CGImage {
        let host = try host()
        let scene = await host.engine.buildScene(viewport: .init(width: 420, height: 280), scale: 2)
        return try await host.metalView.renderer.renderOffscreen(scene: scene)
    }

    func body(content: Content, context: CGImage) -> some View {
        content.background(Image(decorative: context, scale: 2))
    }
}
#endif
