#if os(iOS) || os(tvOS) || os(visionOS)
import SwiftUI
import Swiftal
import UIKit

@main
struct MobileApp: App {
    var body: some Scene {
        WindowGroup {
            ObservatoryWindow()
                .preferredColorScheme(.dark)
                .background(Color(red: 0.035, green: 0.047, blue: 0.082).ignoresSafeArea())
        }
        #if os(visionOS)
        .defaultSize(width: 1240, height: 804)
        #endif
    }
}

private struct ObservatoryWindow: View {
    @Environment(\.scenePhase) private var phase
    @State private var model = Observatory()

    var body: some View {
        ObservatorySurface(model: model)
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(60))
                    if !Task.isCancelled { model.tick() }
                }
            }
    }
}

private struct ObservatorySurface: UIViewRepresentable {
    let model: Observatory

    func makeUIView(context: Context) -> UIView {
        do {
            model.playing.value = !UIAccessibility.isReduceMotionEnabled
            let host = try SwiftalHostView(root: Aster(model: model), clearColor: ink)
            model.attach(to: host.engine)
            return host
        } catch {
            let message = UILabel()
            message.numberOfLines = 0
            message.text = "Metal 초기화 실패\n\(error)"
            return message
        }
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
