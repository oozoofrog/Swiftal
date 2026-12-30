import Foundation
import Swiftal

// Emissive geometry keeps these hand-shaded illustrations independent of scene lighting.
private typealias RGB = SIMD3<Float>
private func rgb(_ c: ColorRGBA) -> RGB { RGB(c.r, c.g, c.b) }
private func limit(_ x: Float) -> Float { max(0, min(1, x)) }

private struct SkyMesh {
    var mesh = Mesh3D()
    var seed: UInt32 = 3917

    mutating func random() -> Float {
        seed = seed &* 1664525 &+ 1013904223
        return Float(seed >> 8) / 16777216
    }

    mutating func grid(_ cols: Int, _ rows: Int,
                       vertex: (Float, Float) -> (Float, Float, RGB, Float)) {
        let stride = UInt32(cols + 1)
        for j in 0...rows {
            for i in 0...cols {
                let (x, y, c, a) = vertex(Float(i) / Float(cols), Float(j) / Float(rows))
                let n = UInt32(mesh.vertices.count)
                // Metal's opaque mesh pass ignores vertex alpha. Bake the tint against
                // the dark sky so stars and rings use the same colors on Direct3D.
                let shade = rgb(ink) + (c - rgb(ink)) * limit(a)
                let color = ColorRGBA(r: shade.x, g: shade.y, b: shade.z)
                var vertex = Vertex3D(position: [x, y, 0], normal: [0, 0, 1], color: color, emissive: 1)
                vertex.isUnlit = true
                mesh.vertices.append(vertex)
                if i < cols && j < rows {
                    mesh.indices += [n, n+1, n+stride, n+stride, n+1, n+stride+1]
                }
            }
        }
    }

    mutating func sky(_ frame: Rect2D, center: Float, tint: RGB) {
        grid(96, 52) { u, v in
            let x = (u - center) * 1.7, y = v - 0.5
            let d = x*x + y*y
            let haze = sin(26*x + sin(18*y)) + 0.5*sin(53*y + 35*x)
            let cloud = y + x * 0.6 + 0.03*haze
            let dust = exp(-cloud*cloud*22) * (0.8 + 0.15*haze)
            var c = RGB(0.033, 0.045, 0.083) + RGB(0.043, 0.066, 0.127) * exp(-3*d)
            c += (RGB(0.05, 0.046, 0.108) * dust + tint * (0.13 * exp(-8*d))) * limit(3*u)
            return (frame.x + u*frame.width, frame.y + v*frame.height, c, 1)
        }
        for _ in 0..<640 {
            let x = frame.x + random()*frame.width, y = frame.y + random()*frame.height
            let power = random()
            let size = 0.5 + 1.4 * power * power
            let alpha = (0.12 + 0.78*power) * (x < frame.width*0.4 ? 0.36 : 1)
            grid(1, 1) { u, v in (x + size*u, y + size*v, [0.89, 0.91, 1], alpha) }
            if power > 0.977 {
                grid(2, 2) { u, v in
                    let dx = u-0.5, dy = v-0.5
                    return (x+dx*3+1, y+dy*15+1, [0.8, 0.85, 1], alpha*(1-2*abs(dy)))
                }
                grid(2, 2) { u, v in (x+(u-0.5)*11+1, y+2*v, [0.85, 0.88, 1], alpha*(1-2*abs(u-0.5))) }
            }
        }
    }

    mutating func globe(_ p: Planet, x: Float, y: Float, radius: Float) {
        let large = radius > 60, tint = rgb(p.tint)
        let tilt: Float = p.ringed ? -0.38 : 0.24
        let ca = cos(tilt), sa = sin(tilt)
        func point(_ a: Float, _ b: Float, _ c: RGB, _ alpha: Float = 1) -> (Float, Float, RGB, Float) {
            (x + radius*(a*ca - b*sa), y + radius*(a*sa + b*ca), c, alpha)
        }
        func rings(_ front: Bool, _ art: inout SkyMesh) {
            guard p.ringed else { return }
            // Split the ring at the limb so the far side disappears behind the disc.
            for (inner, outer, opacity) in [(Float(1.19), Float(1.47), Float(0.34)),
                                           (1.49, 1.84, 0.94), (1.89, 2.12, 0.76), (2.155, 2.17, 0.48)] {
                let rows = max(2, Int((outer - inner) * (large ? 195 : 28)))
                art.grid(large ? 112 : 44, rows) { u, v in
                    let a = u * .pi, r = inner + v * (outer - inner)
                    let dx = cos(a)*r, dy = sin(a)*r*(front ? 0.26 : -0.26)
                    let grain = 0.08*sin(r*280) + 0.11*sin(r*153) + 0.05*cos(r*97)
                    let shine = (front || dx < 0.8) ? 1 : 0.46 + 0.5*limit((dx-1.18)*2)
                    let c = (tint * 0.55 + RGB(0.43, 0.44, 0.49)) * (0.84 + grain) * shine
                    return point(dx, dy, c, opacity * (0.93 + grain))
                }
            }
        }
        rings(false, &self)
        grid(large ? 124 : 32, large ? 244 : 37) { u, v in
            let latitude = (v - 0.5) * .pi
            let b = sin(latitude), a = (2*u-1) * cos(latitude)
            let z = sqrt(max(0, 1-a*a-b*b))
            let light = max(0, -0.64*a - 0.64*b + 0.42*z)
            let rim = pow(1-z, 3)
            let h = b + 0.26*z
            let curl = 0.017*sin(10*a + 24*h) + 0.006*sin(32*a-16*b) + 0.004*sin(82*a)
            let t = h + curl
            var texture: Float
            if p.surface != .mottled {
                texture = 0.065*sin(30*h) + 0.09*cos(15*t) + 0.055*sin(57*t)
                texture += 0.04*sin(137*t) + 0.024*sin(240*h) + 0.025*cos(407*t)
            } else {
                texture = 0.13*cos(24*t+sin(6*a)*3) + 0.12*sin(8*a+15*b)
                texture += 0.09*sin(40*t+cos(20*a)) + 0.05*cos(87*t+sin(50*a))
            }
            var c = tint * (0.89 + texture) + RGB(repeating: max(0, texture + 0.08))
            c = c * (0.085 + 0.95 * pow(light, 0.62)) + RGB(0.03, 0.04, 0.08)
            c += (RGB(repeating: 0.10) + tint * 0.29) * (rim * (0.23 + light))
            if p.ringed && h > 0.019 && h < 0.14 { c *= 0.67 }
            return point(a, b, c)
        }
        rings(true, &self)
    }

    static func portrait(_ p: Planet, in r: Rect2D, heroCenter: Float?) -> Mesh3D {
        var art = SkyMesh()
        let center = heroCenter ?? 0.5
        let scale = p.ringed ? Float(0.23) : 0.41
        let radius = min(r.height * (heroCenter == nil ? 0.41 : 0.345), r.width * (center > 0.5 ? 0.55 : 1) * scale)
        let x = r.x + r.width * center
        if heroCenter != nil {
            art.sky(r, center: center, tint: rgb(p.tint))
            if p.moons > 0 {
                art.globe(Planet.all[4], x: x - radius*1.25, y: r.midY-radius*0.84, radius: radius*0.085)
            }
        }
        art.globe(p, x: x, y: r.midY, radius: radius)
        return art.mesh
    }
}

struct Portrait: SwiftalView {
    let id: String
    let planet: Planet
    var heroCenter: Float? = nil

    var body: some SwiftalView {
        Viewport3D(id: id, depthBuffer: .off) {
            Scene3D(id: id + "-art") { r in SkyMesh.portrait(planet, in: r, heroCenter: heroCenter) }
        }
    }
}
