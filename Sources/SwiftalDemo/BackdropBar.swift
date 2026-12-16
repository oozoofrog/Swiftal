import AppKit
import Swiftal
import UniformTypeIdentifiers
import ImageIO

enum Backdrop: String, CaseIterable {
    case waves = "파도"
    case sunset = "노을"
    case grid = "격자"
    case midnight = "단색"
}

struct BackdropBar: SwiftalView {
    static let height: CGFloat = 148
    let hasCompositor: Bool
    let settings: Signal<GlassOptics>
    let tune: @MainActor @Sendable (GlassOptics) -> Void
    let apply: @MainActor @Sendable (CGImage) throws -> Void

    private func change(_ edit: (inout GlassOptics) -> Void) {
        var next = settings.peek()
        edit(&next)
        settings.value = next
        MainActor.assumeIsolated { tune(next) }
    }

    @MainActor private func choose(_ preset: Backdrop?) {
        do {
            if let image = try preset.map(GlassDemo.background) ?? Self.openPhoto() {
                try apply(image)
                change { $0.preset = preset; $0.showBackdrop = true }
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "배경을 불러올 수 없습니다"
            alert.runModal()
        }
    }

    var body: some SwiftalView {
        let state = settings.value
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                SegmentedControl(options: ["창 유리", "투명 유리"], selectedIndex: state.clear ? 1 : 0) { i in
                    change { $0.clear = i == 1; $0.blur = i == 1 ? 0.5 : 6 }
                }
                Spacer()
                Toggle(isOn: state.showBackdrop, label: "샘플 배경") { on in change { $0.showBackdrop = on } }
                SegmentedControl(options: Backdrop.allCases.map(\.rawValue),
                                 selectedIndex: state.showBackdrop ? state.preset.flatMap { Backdrop.allCases.firstIndex(of: $0) } ?? -1 : -1) { i in
                    MainActor.assumeIsolated { choose(Backdrop.allCases[i]) }
                }
                Button(state.preset == nil ? "사진 변경…" : "사진 열기…") { MainActor.assumeIsolated { choose(nil) } }
            }
            HStack(alignment: .center, spacing: 20) {
                control("강도", state.strength, 0...100, 1, "%.0f%%") { v in change { $0.strength = v } }
                control("굴절률", state.index, 1...2.5, 0.01, "%.2f") { v in change { $0.index = v } }
                control("흐림", state.blur, 0...24, 0.5, hasCompositor && !state.showBackdrop && state.blur == 0 ? "최소" : "%.1f pt") { v in change { $0.blur = v } }
                Button("초기화") { change { $0 = GlassOptics(preset: $0.preset, showBackdrop: $0.showBackdrop) } }
            }
            Text(state.showBackdrop
                 ? "창을 움직여 배경의 굴절을 확인하세요. 원을 좌우로 드래그하면 유리가 합쳐집니다."
                 : hasCompositor ? "실험 모드 · macOS가 창 뒤 화면을 합성합니다. 테두리 깨짐을 막기 위해 흐림을 최소로 낮춰도 약간 남습니다."
                 : "다른 앱은 그대로 비칩니다. 샘플 배경을 켜면 이미지에 굴절과 흐림이 적용됩니다.")
                .font(.init(size: 12)).foregroundColor(.muted)
        }.padding(horizontal: 22, vertical: 14)
    }

    private func control(_ name: String, _ value: Float, _ range: ClosedRange<Double>,
                         _ step: Double, _ format: String,
                         update: @escaping @Sendable (Float) -> Void) -> some SwiftalView {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(name)
                Spacer()
                Text(String(format: format, value)).font(.init(size: 13, weight: .medium, monospacedDigits: true))
                stepButton("−") { update(max(Float(range.lowerBound), value - Float(step))) }
                stepButton("+") { update(min(Float(range.upperBound), value + Float(step))) }
            }
            Slider(value: Double(value), in: range, step: step, label: name) { update(Float($0)) }
        }.frame(width: 201)
    }

    private func stepButton(_ label: String, action: @escaping @Sendable () -> Void) -> some SwiftalView {
        Button(action: action) {
            Text(label).padding(horizontal: 7, vertical: 2).background(.surface, cornerRadius: 5)
        }
    }

    @MainActor private static func openPhoto() throws -> CGImage? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3200
        ]
        let width = Int(GlassDemo.backdropSize.width * 2)
        let height = Int(GlassDemo.backdropSize.height * 2)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileReadCorruptFile) }
        let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
        ctx.draw(image, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.28))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = ctx.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
}
