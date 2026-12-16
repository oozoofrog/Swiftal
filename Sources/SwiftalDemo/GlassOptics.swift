import Swiftal

struct GlassOptics: Equatable {
    var preset: Backdrop? = .waves
    var strength: Float = 100
    var index: Float = 1.50
    var blur: Float = 6
    var showBackdrop = true
    var clear = false

    var material: WindowGlass {
        WindowGlass(clear ? .clear : .regular, strength: strength / 100,
                    refractiveIndex: index, blurRadius: blur)
    }

    var displacement: Float { 13 * material.displacementScale }
}
