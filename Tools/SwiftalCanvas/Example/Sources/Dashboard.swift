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
import protocol SwiftUI.View
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#Preview("Swiftal · Dashboard", traits: .fixedLayout(width: 420, height: 280)) {
    do {
        let host = try SwiftalHostView(root: Dashboard()
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        // Canvas can capture the view before its Metal layer presents a frame.
        let scene = host.engine.buildSceneSync(viewport: .init(width: 420, height: 280), scale: 2)
        let image = try host.metalView.renderer.renderOffscreen(scene: scene)
        #if os(macOS)
        host.wantsLayer = true
        host.layer?.contents = image
        #else
        host.layer.contents = image
        #endif
        return host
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
#endif
