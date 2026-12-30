import Foundation
import Swiftal

extension PrimitiveEmitter {
    mutating func dot(_ x: Float, _ y: Float, _ radius: Float, _ color: ColorRGBA, ring: Float = 0) {
        circle(Rect2D(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2),
               fill: color, ringWidth: ring)
    }

    mutating func stroke(_ x: Float, _ y: Float, _ x2: Float, _ y2: Float, _ color: ColorRGBA,
                         _ weight: Float = 1.5) {
        line(from: Point2D(x: x, y: y), to: Point2D(x: x2, y: y2), color: color, width: weight, glow: 0)
    }

    mutating func star(_ x: Float, _ y: Float, _ radius: Float, _ color: ColorRGBA) {
        for k in 0..<5 {
            let a = Float(k) * .pi * 0.4
            stroke(x, y, x + radius*sin(a), y - radius*cos(a), color, radius * 0.47)
        }
        dot(x, y, radius * 0.56, color)
    }
}

/// Small illustrated field notes drawn entirely with Swiftal primitives.
struct Stamp: SwiftalView {
    let symbol: Emblem
    var body: some SwiftalView {
        Canvas { r, e in symbol.draw(in: r, into: &e) }
    }
}

extension Emblem {
    func draw(in r: Rect2D, into e: inout PrimitiveEmitter) {
        let scale = min(r.width, r.height) / 100
        let x = r.midX, y = r.midY
        let gold = honey, sea = mint, light = ColorRGBA(hex: 0xEEFAFF)
        let dark = ColorRGBA(hex: 0x10283A)
        func dot(_ u: Float, _ v: Float, _ size: Float, _ color: ColorRGBA, _ ring: Float = 0) {
            e.dot(x+u*scale, y+v*scale, scale*size, color, ring: ring*scale)
        }
        func line(_ a: Float, _ b: Float, _ c: Float, _ d: Float, _ color: ColorRGBA, _ width: Float = 2.5) {
            e.stroke(x+a*scale, y+b*scale, x+c*scale, y+d*scale, color, max(0.7, width*scale))
        }
        func box(_ u: Float, _ v: Float, _ w: Float, _ h: Float, _ color: ColorRGBA, _ rounding: Float = 2) {
            e.roundedRect(Rect2D(x: x+u*scale, y: y+v*scale, width: w*scale, height: h*scale),
                          fill: color, cornerRadius: rounding*scale)
        }
        func sparkle(_ a: Float, _ b: Float, _ size: Float, _ color: ColorRGBA) {
            line(a-size*0.7, b, a+size*0.7, b, color, 2)
            line(a, b-size, a, b+size, color, 2)
        }
        dot(0, 0, 46, dark)
        dot(0, 0, 45, sea.opacity(0.23), 1)
        dot(0, 0, 40, sea.opacity(0.11), 1)
        sparkle(-31, -19, 4, light)
        sparkle(29, 22, 3.5, gold)
        dot(-26, 21, 1.35, light)
        dot(18, -30, 1.5, sea)
        switch self {
        case .meteor:
            for i in -2...2 {
                let n = Float(i)
                let end = 25 - abs(n)*5
                line(-10 + n*4, 11 + n*4, end+n*4, -end+n*4, gold.opacity(0.38), 6)
                line(-10 + n*4, 11 + n*4, end+n*4, -end+n*4, gold, 1.3)
            }
            dot(-10, 11, 17, gold)
            dot(-12, 12, 14, ColorRGBA(hex: 0xB35D42))
            dot(-16, 8, 4, gold)
            dot(-7, 17, 3, gold.opacity(0.7))
        case .moon, .eclipse:
            for j in 0..<20 {
                let a = Float(j) * .pi / 10
                line(sin(a)*25, cos(a)*25, sin(a)*30, cos(a)*30, gold.opacity(0.46), 1.7)
            }
            dot(0, 0, 24, self == .moon ? light : gold)
            if self == .moon {
                dot(-9, -9, 6, muted)
                dot(-5, 10, 3, muted)
                dot(6, -1, 4, muted)
                dot(26, -1, 21, dark)
            } else {
                dot(0, 0, 21, ink)
                sparkle(18, -14, 7, light)
            }
        case .crystal:
            for (u, size, tint) in [(-14, 17, sea), (16, 12, gold), (0, 27, light)] {
                let a = Float(u), h = Float(size), w = h*0.34
                line(a-w, 19, a-w, 4-h, tint)
                line(a+w, 19, a+w, 4-h, tint)
                line(a-w, 4-h, a, -h-5, tint)
                line(a+w, 4-h, a, -h-5, tint)
                line(a-w, 19, a+w, 19, tint)
                line(a, -h-5, a, 18, tint, 1.5)
            }
        case .strata, .mountain:
            for j in 0..<5 {
                let v = Float(j)*6 - 7
                let tint = j < 2 ? light : (j == 2 ? gold : sea)
                if self == .mountain {
                    line(-27, 20, 0, v-15, tint)
                    line(0, v-15, 27, 20, tint)
                } else {
                    line(-26, v+5, -10, v-4, tint)
                    line(-10, v-4, 8, v, tint)
                    line(8, v, 26, v-9, tint)
                }
            }
            dot(-16, -18, 5, gold)
        case .dickinsonia:
            for i in -9...9 {
                let v = Float(i)*3
                let w = 17*sqrt(1-Float(i*i)/100)
                line(-w,v,0,v+3,sea,2.2)
                line(0,v+3,w,v,sea,2.2)
            }
            line(0,-26,0,29,gold,1.7)
        case .opabinia:
            for i in 0..<9 {
                let s = Float(i)
                let a = -7+s*4, b = 3+sin(s/3)*4
                dot(a,b,9-s*0.62,sea)
                line(a,b+3,a-3,b+11-s*0.5,gold,2.4)
            }
            dot(-13,0,11,sea)
            for j in -2...2 {
                let a = -13+Float(j)*6, b = -20+Float(abs(j))*3
                line(-13,-4,a,b,sea)
                dot(a,b,3.3,light)
                dot(a-1,b,1.6,ink)
            }
            line(-19,3,-29,9,sea,4); line(-29,9,-27,16,sea,4)
            line(-27,16,-22,18,gold,2); line(-27,16,-26,21,gold,2)
        case .knots:
            line(-29,-18,29,-18,gold,4)
            for i in -3...3 {
                let u = Float(i)*8
                let length = (i+5)*7 % 19
                line(u,-17,u,10+Float(length),sea,2)
                for j in 0...length/7 { dot(u,Float(7*j)-5,3,gold) }
            }
        case .pyramid:
            for i in -28...28 {
                let a = Float(i)
                line(a,19,a,abs(a)*1.55-24,a < 0 ? gold : light,1.3)
            }
            for v in [-8,0,8,16] {
                let h = Float(v), w = (h+22)/1.55
                line(-w,h,w,h,dark.opacity(0.45),1.2)
            }
        case .hangul:
            box(-22,-22,44,44,light,2)
            box(-15,-15,30,30,dark,0)
            line(-15,0,15,0,gold,2)
            dot(-15,0,2.5,gold); dot(15,0,2.5,gold)
        case .jupiter:
            dot(-2,0,15,gold)
            for v in [-9,-5,3,8] {
                let y1 = Float(v), w = sqrt(205-y1*y1)
                line(-2-w,y1,-2+w,y1,light,2)
            }
            dot(1,6,3,ColorRGBA(hex: 0xC25238))
            for u: Float in [-32,-21,22,31] { dot(u,u*0.16,2.6,light) }
        case .chocolate:
            box(-16,-25,32,50,gold,4)
            for i in 0..<2 { for j in 0..<3 {
                box(Float(14*i-13),Float(14*j-22),12,12,ColorRGBA(hex: 0x965039))
            } }
            box(-17,-2,34,26,sea)
            line(-12,11,12,11,dark,4)
        case .link:
            dot(-12,-9,15,gold,4); dot(12,9,15,sea,4)
            line(-11,-8,11,8,light,4)
        case .paleDot:
            for i in -5...5 {
                let u = Float(i)*2
                line(-29+u,-24,12+u,34,gold.opacity(0.12),2.3)
            }
            dot(-11,3,5,sea.opacity(0.17))
            dot(-11,3,2.2,light)
        case .gibbous:
            dot(0,0,28,edge)
            for v in -26...26 {
                let w = sqrt(729 - Float(v*v))
                line(-w, Float(v), w*0.32, Float(v), light, 1.6)
            }
            dot(-14,-7,6,muted); dot(-6,10,4,muted); dot(2,-5,3,muted)
        case .feather, .leaf, .grain:
            line(-18, 28, 15, -26, light)
            for i in 0..<7 {
                let v = Float(i) * 6 - 21, a = -0.61*v
                let w = 7 + 6*sin(Float(i)*0.54)
                let tint = self == .grain ? gold : sea
                let stroke: Float = self == .grain ? 5 : 3
                line(a+2, v, a+w+2, v-3, tint, stroke)
                line(a-2, v-2, a-4, v-w, tint, stroke)
            }
        case .fire:
            for j in 0..<3 {
                let u = Float(j-1) * 10
                line(u-3, 8, u+3, -16-abs(u)/2, ColorRGBA(hex: 0xEF7456), 9)
                dot(u-2, 9, 9, gold)
            }
            dot(0, 9, 8, light)
            line(-21, 24, 21, 20, sea)
        case .foot:
            for (u,v) in [(-11, 8), (11, -9)] {
                let a = Float(u), b = Float(v)
                box(a-7,b-12,14,20,gold,6)
                box(a-6,b+10,12,8,gold,3)
                for i in 0..<3 { line(a-5, b-6+Float(i)*5, a+5, b-6+Float(i)*5, dark, 2) }
            }
        case .tablet, .book, .scroll:
            box(-22,-23,44,46,gold,5)
            box(-18,-19,36,38,dark)
            for i in 0..<4 {
                let v = Float(i)*8-12
                line(-13,v,i == 3 ? 3 : 13,v,light,2)
            }
            if self == .scroll {
                box(-26,-25,52,7,gold,3); box(-26,18,52,7,gold,3)
            } else if self == .book {
                line(0,-22,0,22,gold,5)
            } else {
                for i in -1...1 { line(Float(i)*8,-16,Float(i)*8+3,16,sea,3) }
            }
        case .home:
            box(-23,-6,46,26,sea)
            box(-6,3,12,18,dark)
            line(-30,-4,0,-24,gold,4); line(0,-24,30,-4,gold,4)
            for i in [-16,16] { box(Float(i)-3,2,6,8,dark) }
        case .orbit, .stars:
            if self == .orbit {
                dot(0,0,13,gold)
                dot(-4,-3,4,light)
                dot(0,0,26,sea,1.7)
                dot(21,-15,5,light)
            } else {
                for i in 0..<25 {
                    let a = Float(i)*2.4, r = 6*sqrt(Float(i))
                    dot(r*cos(a), r*sin(a), 1.5, i % 3 == 1 ? gold : sea)
                }
                sparkle(-11,10,8,light); sparkle(11,-10,6,light)
            }
        case .lens, .clock, .wheel:
            if self == .lens {
                line(5,5,23,23,gold,7)
                dot(-6,-6,20,dark); dot(-6,-6,20,sea,3)
                for i in [-12,0] { for j in [-12,0] { box(Float(i)-4,Float(j)-4,9,9,light,3) } }
            } else {
                dot(0,0,24,sea,3)
                for j in 0..<12 {
                    let angle = Float(j) * .pi / 6
                    let a = sin(angle), b = cos(angle)
                    let wheel = self == .wheel
                    line(a*(wheel ? 5 : 17), b*(wheel ? 5 : 17), a*(wheel ? 30 : 21), b*(wheel ? 30 : 21), light, 2)
                }
                dot(0,0,4,gold)
                if self == .clock { line(0,0,15,0,gold,3); line(0,0,-9,5,gold,3) }
            }
        case .wing:
            line(-28,-12,25,-12,gold,4); line(-24,8,26,8,gold,4)
            for i in -2...2 { line(Float(i)*9,-10,Float(i)*9,8,light) }
            line(-23,17,17,17,sea,3); line(-12,8,-10,16,sea); line(6,8,8,16,sea)
        case .chip:
            for i in -2...2 {
                let v = Float(i)*7
                line(-28,v,28,v,sea); line(v,-28,v,28,sea)
            }
            box(-20,-20,40,40,gold,4)
            box(-17,-17,34,34,dark)
            box(-9,-9,18,18,sea)
        }
    }
}
