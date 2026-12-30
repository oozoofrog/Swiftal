#if os(iOS) || os(tvOS) || os(visionOS)
import SwiftUI
import Swiftal
import UIKit

@main
struct MobileApp: App {
    var body: some Scene {
        WindowGroup {
            ExpeditionWindow()
                .preferredColorScheme(.dark)
                .background(Color(red: 0.024, green: 0.059, blue: 0.114).ignoresSafeArea())
        }
        #if os(visionOS)
        .defaultSize(width: 1280, height: 840)
        #endif
    }
}

private struct ExpeditionWindow: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model = Expedition()

    var body: some View {
        ExpeditionSurface(model: model, active: phase == .active, reduceMotion: reduceMotion)
    }
}

private struct ExpeditionSurface: UIViewRepresentable {
    let model: Expedition
    let active: Bool
    let reduceMotion: Bool

    func makeCoordinator() -> PlaybackLink { PlaybackLink(model: model) }

    func makeUIView(context: Context) -> UIView {
        do {
            model.setReduceMotion(reduceMotion)
            let host = try SwiftalHostView(root: EarthStory(model: model), clearColor: ink)
            model.attach(to: host.engine)
            context.coordinator.start()
            return host
        } catch {
            let message = UILabel()
            message.numberOfLines = 0
            message.text = "Metal 초기화 실패\n\(error)"
            return message
        }
    }

    func updateUIView(_ view: UIView, context: Context) {
        model.setReduceMotion(reduceMotion)
        context.coordinator.setVisible(active)
    }

    static func dismantleUIView(_ view: UIView, coordinator: PlaybackLink) {
        coordinator.stop()
    }
}
#endif
