#if os(Windows) && !canImport(simd)
import Foundation

// Swift provides SIMD vectors on Windows, but the Apple matrix module is absent.
func simd_dot<V: SIMD>(_ a: V, _ b: V) -> V.Scalar where V.Scalar: FloatingPoint { (a * b).sum() }
func simd_length_squared<V: SIMD>(_ a: V) -> Float where V.Scalar == Float { simd_dot(a, a) }
func simd_length<V: SIMD>(_ a: V) -> Float where V.Scalar == Float { sqrt(simd_length_squared(a)) }
func simd_normalize<V: SIMD>(_ a: V) -> V where V.Scalar == Float { a / simd_length(a) }
func simd_min<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar == Float { a.replacing(with: b, where: b .< a) }
func simd_max<V: SIMD>(_ a: V, _ b: V) -> V where V.Scalar == Float { a.replacing(with: b, where: b .> a) }
func simd_cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(a.y*b.z - a.z*b.y, a.z*b.x - a.x*b.z, a.x*b.y - a.y*b.x)
}

struct simd_quatf {
    let angle: Float
    let axis: SIMD3<Float>
}

func simd_act(_ rotation: simd_quatf, _ v: SIMD3<Float>) -> SIMD3<Float> {
    let axis = rotation.axis, c = cos(rotation.angle)
    return v * c + simd_cross(axis, v) * sin(rotation.angle) + axis * (simd_dot(axis, v) * (1 - c))
}

public struct simd_float3x3: Equatable, Sendable {
    public typealias Vector = SIMD3<Float>
    public var columns: (Vector, Vector, Vector) = (.zero, .zero, .zero)

    public static func == (a: Self, b: Self) -> Bool { a.columns == b.columns }
    public static func * (m: Self, v: Vector) -> Vector {
        m.columns.0 * v.x + m.columns.1 * v.y + m.columns.2 * v.z
    }
    public static func * (a: Self, b: Self) -> Self {
        Self(columns: (a * b.columns.0, a * b.columns.1, a * b.columns.2))
    }
    public var determinant: Float { simd_dot(columns.0, simd_cross(columns.1, columns.2)) }
    public var inverse: Self {
        let (a, b, c) = columns
        let d = determinant
        let x = simd_cross(b, c) / d, y = simd_cross(c, a) / d, z = simd_cross(a, b) / d
        return Self(columns: (Vector(x.x,y.x,z.x), Vector(x.y,y.y,z.y), Vector(x.z,y.z,z.z)))
    }
}

let matrix_identity_float4x4 = simd_float4x4(diagonal: SIMD4(repeating: 1))

public struct simd_float4x4: Equatable, Sendable {
    public typealias Vector = SIMD4<Float>
    public var columns: (Vector, Vector, Vector, Vector)

    public init(columns: (Vector, Vector, Vector, Vector)) { self.columns = columns }
    public init(diagonal d: Vector) {
        columns = (Vector(d.x,0,0,0), Vector(0,d.y,0,0), Vector(0,0,d.z,0), Vector(0,0,0,d.w))
    }
    public static func == (a: Self, b: Self) -> Bool { a.columns == b.columns }
    public static func * (m: Self, v: Vector) -> Vector {
        let xy = m.columns.0 * v.x + m.columns.1 * v.y
        return xy + m.columns.2 * v.z + m.columns.3 * v.w
    }
    public static func * (a: Self, b: Self) -> Self {
        Self(columns: (a * b.columns.0, a * b.columns.1, a * b.columns.2, a * b.columns.3))
    }
    public var inverse: Self {
        // Gauss-Jordan elimination on columns with partial pivoting.
        var a = [columns.0, columns.1, columns.2, columns.3]
        let id = matrix_identity_float4x4.columns
        var b = [id.0, id.1, id.2, id.3]
        for i in 0..<4 {
            let pivot = (i..<4).max { abs(a[$0][i]) < abs(a[$1][i]) }!
            a.swapAt(i, pivot)
            b.swapAt(i, pivot)
            let scale = a[i][i]
            a[i] /= scale
            b[i] /= scale
            for j in 0..<4 where j != i {
                let factor = a[j][i]
                a[j] -= a[i] * factor
                b[j] -= b[i] * factor
            }
        }
        return Self(columns: (b[0], b[1], b[2], b[3]))
    }
}
#endif
