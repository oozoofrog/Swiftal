import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("Swiftal Canvas", systemImage: "rectangle.split.2x1")
                .font(.largeTitle.bold())
            Text("Preview a Swiftal view in Xcode")
                .font(.title3)
                .foregroundStyle(.secondary)
            Divider()
            Label("Enable **Swiftal** in **System Settings → General → Login Items & Extensions → Xcode Source Editor**. Reopen Xcode.", systemImage: "1.circle")
            Label("In a file that imports Swiftal, select a view name like `Dashboard` or a call like `Dashboard(model: .sample)`.", systemImage: "2.circle")
            Label("Choose **Editor → Swiftal → Preview in Canvas**. Open **Editor → Canvas** if the preview is hidden.", systemImage: "3.circle")
            Divider()
            Text("The command adds an editable #Preview at the end of your file. Run it again to find the preview for that view.")
                .foregroundStyle(.secondary)
                .font(.callout)
        }
        .labelStyle(.titleAndIcon)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 400, alignment: .leading)
        .padding(28)
    }
}

#Preview {
    ContentView()
}
