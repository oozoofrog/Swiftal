import Swiftal

struct ContentView: SwiftalView {
    // Select LevelMeter's initializer below and run Editor → Swiftal → Preview in Canvas.
    private let meter = LevelMeter(initialLevel: 72)

    var body: some SwiftalView {
        meter.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LevelMeter: SwiftalView {
    private let level: Signal<Double>

    init(initialLevel: Double) {
        level = Signal(initialLevel)
    }

    var body: some SwiftalView {
        let value = level.value
        let tint: ColorRGBA = value >= 90 ? .amber : .cyan
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("OUTPUT LEVEL").font(.caption).foregroundColor(tint)
                Spacer()
                Text("\(Int(value))%").font(.readout).foregroundColor(.white)
            }
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<25) { index in
                    RoundedRect(fill: Double(index * 4) < value ? tint : .track)
                        .frame(width: 6, height: Float(12 + index * 2))
                }
            }
            Slider(value: value, in: 0...100, step: 1, fillColor: tint, label: "Output level") {
                level.value = $0
            }
        }
        .frame(width: 246)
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

#Preview("Swiftal · ContentView", traits: .fixedLayout(width: 420, height: 280), .modifier(ContentViewStill())) {
    do {
        return try ContentViewStill.host()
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

private struct ContentViewStill: PreviewModifier {
    static func host() throws -> SwiftalHostView {
        try SwiftalHostView(root: ContentView()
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
