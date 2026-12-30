import Swiftal

let rotation = Signal<Float>(0.55)
let engine = SwiftalEngine(viewport: Size2D(width: 720, height: 520), scale: 1) {
    VStack(spacing: 18) {
        Text("Swiftal   /   Direct3D 11").font(FontSpec(size: 24, weight: .semibold))
        Viewport3D(id: "stage") {
            Scene3D(id: "cube", transform: Transform3D(rotationEuler: SIMD3(-0.42, rotation.value, 0))) { rect in
                Mesh3D.box(center: SIMD3(rect.midX, rect.midY, 0), size: SIMD3(repeating: 148),
                           color: .cyan, topColor: ColorRGBA(hex: 0xB5FBFF))
            }
        }.frame(width: 420, height: 300)
        Button("Rotate cube") { rotation.value += 0.35 }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
}
let host = SwiftalWindowsHost(engine: engine)
if CommandLine.arguments.contains("--smoke-test") {
    let pixels = try host.renderOffscreen()
    let center = (260 * 720 + 360) * 4
    precondition(pixels[center + 1] > pixels[center + 2] + 30, "Expected the cyan cube at the center")
    print("Direct3D 11 frame verified")
} else {
    try host.run(title: "Swiftal • Windows")
}
