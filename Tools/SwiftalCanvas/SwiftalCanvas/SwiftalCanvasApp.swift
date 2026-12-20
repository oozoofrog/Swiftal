import SwiftUI

@main
struct SwiftalCanvasApp: App {
    var body: some Scene {
        Window("Swiftal Canvas", id: "setup") {
            ContentView()
        }
        .windowResizability(.contentSize)
    }
}
