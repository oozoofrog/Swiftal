import Foundation
import Swiftal

/// Cell-centred motion on a sphere, not a displacement in screen pixels.
/// A zero scale denotes signed distances to two successive grounded ice edges.
struct DriftField: Sendable {
    let scale: Float
    let width: Int
    let bytes: [UInt8]
    static let still = DriftField(scale: 0, width: 2, bytes: [128, 128, 128, 128])
    static let fields: [Int: DriftField] = {
        guard let data = Relief.resource("Drift"), let fields = decode(data) else { return [:] }
        return fields
    }()

    static func decode(_ data: Data) -> [Int: DriftField]? {
        guard data.starts(with: "ESF1".utf8) else { return nil }
        return data.withUnsafeBytes { raw -> [Int: DriftField]? in
            var offset = 4
            var result: [Int: DriftField] = [:]
            let maps = Relief.timeline
            for (a, b) in zip(maps, maps.dropFirst()) {
                let icy = a.hasIce || b.hasIce
                let plates = (600_000_000...1_800_000_000).contains(a.age)
                    || (10_000_000...540_000_000).contains(a.age)
                guard icy || plates else { continue }
                guard raw.count-offset >= 22 else { return nil }
                let first = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                let last = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset+8, as: UInt64.self))
                let bits = raw.loadUnaligned(fromByteOffset: offset+16, as: UInt32.self)
                let angle = Float(bitPattern: UInt32(littleEndian: bits))
                let w = Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset+20, as: UInt16.self)))
                offset += 22
                guard first == a.age, last == b.age, w == (icy ? 360 : 180),
                      icy ? angle == 0 : (angle > 0 && angle < 0.5),
                      raw.count-offset >= w*w else { return nil }
                result[a.age] = DriftField(scale: angle, width: w, bytes: Array(raw[offset..<(offset+w*w)]))
                offset += w*w
            }
            return raw.count == offset && !result.isEmpty ? result : nil
        }
    }

    func sample(_ site: Site) -> SIMD2<Float> {
        let step = Float(width)/360
        let px = (Globe.wrapped(site.lon)+180)*step-0.5
        let py = max(0, min(Float(width/2-1), (90-site.lat)*step-0.5))
        let col = Int(floor(px)), row = Int(py)
        let x = px-Float(col), y = py-Float(row)
        func value(_ i: Int, _ j: Int) -> SIMD2<Float> {
            let k = 2*(min(j, width/2-1)*width+(i+width)%width)
            return SIMD2(Float(bytes[k]), Float(bytes[k+1])) - 128
        }
        let top = value(col,row)*(1-x) + value(col+1,row)*x
        let bottom = value(col,row+1)*(1-x) + value(col+1,row+1)*x
        return top*(1-y) + bottom*y
    }
}

/// A single instant shared by the shader, central height reading and the
/// portable renderer. Progress is continuous across adjacent map intervals.
struct TerrainFrame: Sendable {
    let first, last: Relief
    let field: DriftField
    let fraction: Float

    init(index: Int, fraction: Float = 0) {
        let maps = Relief.timeline
        first = maps[index]
        last = maps[min(index+1, maps.count-1)]
        field = DriftField.fields[first.age] ?? .still
        self.fraction = first.age == 0 ? 0 : min(1, max(0, fraction))
    }

    var age: Int {
        first.age - Int((Double(first.age-last.age)*Double(fraction)).rounded())
    }

    var date: String {
        guard fraction > 0 else { return first.date }
        guard fraction < 1, age > 0 else { return last.date }
        // Do not imply that reconstructed frames resolve individual years.
        let step = age >= 100_000_000 ? 1_000_000 : (age >= 1_000_000 ? 100_000 : 100)
        return Relief.date(for: max(step, (age+step/2)/step*step))
    }

    /// Travel along the tangent at a geographic location, using the same
    /// great-circle rotation as advance() in Globe.shader.
    func endpoint(_ site: Site, displacement: SIMD2<Float>, by amount: Float) -> Site {
        let v = displacement*(field.scale/127)
        let length = (v*v).sum().squareRoot()
        guard length > 0.000001, amount != 0 else { return site }
        let lat = site.lat*Projection.radians
        let along = cos(length*amount), across = sin(length*amount)/length
        let up = sin(lat)*along + cos(lat)*v.y*across
        let forward = cos(lat)*along - sin(lat)*v.y*across
        let lon = site.lon + atan2(v.x*across, forward)/Projection.radians
        return Site(asin(max(-1, min(1, up)))/Projection.radians, Globe.wrapped(lon))
    }

    func sample(_ site: Site) -> (level: Float, slope: Float, ice: Float) {
        if fraction == 0 { return first.sample(site) }
        if fraction == 1 { return last.sample(site) }
        let move = field.sample(site)
        let a = first.sample(endpoint(site, displacement: move, by: -fraction))
        let b = last.sample(endpoint(site, displacement: move, by: 1-fraction))
        let f = fraction, t = 1-f
        var ice = t*a.ice + f*b.ice
        if hasIceField {
            let edge = first.hasIce && last.hasIce ? move.x*t + move.y*f : (first.hasIce ? move.x : move.y)
            let v = min(1, max(0, 0.5+edge*0.25))
            ice = v*v*(3-2*v)*((first.hasIce ? t : 0) + (last.hasIce ? f : 0))
        }
        return (t*a.level+f*b.level, t*a.slope+f*b.slope, ice)
    }

    private var hasIceField: Bool { field.width > 2 && (first.hasIce || last.hasIce) }

    func observation(at site: Site) -> String {
        guard first.available && last.available else { return "자료 없음" }
        if fraction == 0 { return first.observation(at: site) }
        if fraction == 1 { return last.observation(at: site) }
        if first.molten != last.molten { return "지각이 식는 중" }
        return first.observation(sample(site))
    }

    func uniforms(_ globe: Globe, size: Size2D) -> [SIMD4<Float>] {
        let camera = Projection(globe, in: Rect2D(origin: .zero, size: size))
        func grid(_ map: Relief) -> SIMD4<Float> {
            let dx = 1/Float(map.width), dy = 1/Float(map.height)
            return SIMD4(dx, dy, map.nodes ? dx/2 : 0, map.nodes ? dy/2 : 0)
        }
        func flags(_ map: Relief) -> (SIMD4<Float>, SIMD4<Float>) {
            let age = map.age
            let cold = (5_000_000...25_000_000).contains(age) || (285_000_000...320_000_000).contains(age)
            let green = max(0, min(1, Float(440_000_000-age) / 45_000_000))
            return (SIMD4(map.molten ? 1 : 0, map.snowball ? 1 : 0, green, age < 5_000_000 ? 1 : 0),
                    SIMD4(age >= 2_330_000_000 ? 1 : 0, cold ? 1 : 0, age >= 200_000_000 ? 1.18 : 0.85,
                          age < 5_000_000 && !map.hasIce ? 1 : 0))
        }
        let a = flags(first), b = flags(last)
        let f = fraction
        let transition = first.molten && !last.molten
        return [SIMD4(camera.sinLat, camera.cosLat, camera.longitude*Projection.radians, 1/camera.radius),
                SIMD4(size.width, size.height, f, field.scale), grid(first), grid(last),
                a.0*(1-f)+b.0*f, a.1*(1-f)+b.1*f,
                SIMD4(hasIceField && first.hasIce ? 1 : 0, hasIceField && last.hasIce ? 1 : 0,
                      transition ? 4*f*(1-f) : 0, transition ? 1 : 0)]
    }
}
