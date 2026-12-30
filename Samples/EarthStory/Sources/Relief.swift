import Foundation
import Swiftal

/// A north-first global grid. The square-root elevation scale
/// puts sea level between 127 and 128. The first two illustrations encode heat.
struct Relief: Sendable, CustomStringConvertible {
    let age: Int
    let width: Int
    let grid: [UInt8]
    private let ice: [UInt8]
    let nodes: Bool
    var height: Int { width/2 + (nodes ? 1 : 0) }
    var description: String { "\(date) · \(kind), \(width)×\(height)" }
    var available: Bool { !grid.isEmpty }

    var hasIce: Bool { !ice.isEmpty }

    static func resource(_ name: String, ext: String = "bin") -> Data? {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: name, withExtension: ext) else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    static let shared: Relief? = {
        guard let data = resource("Relief"), data.count == 2880 * 1440 else { return nil }
        return Relief(age: 0, width: 2880, grid: Array(data), ice: [], nodes: false)
    }()

    /// Unpack the two PackBits span types emitted by paleogeography.py.
    /// Both counts are bounded before touching either buffer.
    private static func unpack(_ data: UnsafeRawBufferPointer, count: Int) -> [UInt8]? {
        var grid = [UInt8](repeating: 0, count: count)
        let valid = grid.withUnsafeMutableBytes { dest -> Bool in
            var i = 0, j = 0
            while i < data.count {
                let code = Int(data[i])
                i += 1
                let n = code < 128 ? code + 1 : 257 - code
                guard code != 128 && j+n <= count else { return false }
                if code < 128 {
                    guard i+n <= data.count else { return false }
                    dest.baseAddress!.advanced(by: j).copyMemory(from: data.baseAddress!.advanced(by: i), byteCount: n)
                    i += n
                } else {
                    guard i < data.count else { return false }
                    dest.baseAddress!.advanced(by: j).initializeMemory(as: UInt8.self, repeating: data[i], count: n)
                    i += 1
                }
                j += n
            }
            return j == count
        }
        return valid ? grid : nil
    }

    // ESG2 records store years before present (UInt64), width, flags (both
    // UInt16), grid byte length (UInt32), elevation bytes and optional ice bits.
    static func decode(_ data: Data) -> [Relief]? {
        guard data.starts(with: "ESG2".utf8) else { return nil }
        return data.withUnsafeBytes { bytes -> [Relief]? in
            var frames = [Relief]()
            var offset = 4
            while offset < bytes.count {
                guard bytes.count - offset >= 16 else { return nil }
                let years = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                let width = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset+8, as: UInt16.self)))
                let flags = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset+10, as: UInt16.self))
                let length = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset+12, as: UInt32.self)))
                offset += 16
                guard let age = Int(exactly: years), age > 0, age < (frames.last?.age ?? Int.max),
                      [360, 720, 1080].contains(width), flags <= 7 else { return nil }
                let nodes = flags & 2 != 0
                let count = width * (width/2 + (nodes ? 1 : 0))
                let end = offset + length
                let next = end + (flags & 1 == 1 ? count / 8 : 0)
                guard bytes.count >= next else { return nil }
                let terrain: [UInt8]
                if flags & 4 != 0 {
                    let packed = UnsafeRawBufferPointer(rebasing: bytes[offset..<end])
                    guard let grid = unpack(packed, count: count) else { return nil }
                    terrain = grid
                } else {
                    guard length == count else { return nil }
                    terrain = Array(bytes[offset..<end])
                }
                let cover = Array(bytes[end..<next])
                frames.append(Relief(age: age, width: width, grid: terrain, ice: cover, nodes: nodes))
                offset = next
            }
            guard frames.first?.age == 4_540_000_000, frames.last?.age == 2_500 else { return nil }
            return frames
        }
    }

    // Always keep a valid selection, even in an incomplete resource bundle.
    // Never silently substitute modern coastlines for a missing reconstruction.
    static let timeline: [Relief] = {
        let empty = Relief(age: 0, width: 0, grid: [], ice: [], nodes: false)
        guard let data = resource("Paleogeography"), let maps = decode(data) else { return [empty] }
        return maps + [shared ?? empty]
    }()

    static func closest(to years: Double) -> Int {
        let maps = timeline
        var lo = 0, hi = maps.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if Double(maps[mid].age) > years { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0 && Double(maps[lo-1].age) - years < years - Double(maps[lo].age) { return lo-1 }
        return lo
    }

    func isLand(_ site: Site) -> Bool {
        available && !molten && sample(site).level > 0
    }

    func isGlaciated(_ site: Site) -> Bool { !ice.isEmpty && sample(site).ice > 0.5 }

    // Show rounded model values only where the underlying grid measures
    // heights. Early conceptual surfaces have qualitative readings.
    func observation(at site: Site) -> String {
        guard available else { return "자료 없음" }
        return observation(sample(site))
    }

    func observation(_ value: (level: Float, slope: Float, ice: Float)) -> String {
        if molten { return value.level > 0 ? "녹은 암석" : "식어 가는 표면" }
        if snowball { return value.level > 0 ? "얼음 덮인 땅" : "얼음과 바다" }
        if illustrative { return value.level > 0 ? "육지 추정" : "바다 추정" }
        let land = value.level > 0
        let unit = max(0, (abs(value.level) - 0.5) / 127)
        let metres = unit * unit * (land ? 7000 : 9000)
        let scale: Float = metres < 500 ? 10 : 100
        let rounded = Int((metres/scale).rounded()*scale)
        if rounded == 0 { return land ? "해안 저지대" : "얕은 바다" }
        let prefix = value.ice >= 0.5 ? "빙상" : (land ? "해발" : "수심")
        return "\(prefix) 약 \(rounded)m"
    }

    @inline(__always)
    private func frozen(_ i: Int) -> Float {
        Float((ice[i >> 3] >> (i & 7)) & 1)
    }

    /// Share the four neighbouring samples for bilinear elevation, local
    /// slope and grounded ice. Wrap east/west but clamp at the poles.
    @inline(__always)
    func sample(_ site: Site) -> (level: Float, slope: Float, ice: Float) {
        let density = Float(width) / 360
        let shift: Float = nodes ? 0 : 0.5
        var u = (site.lon + 180) * density - shift
        if u < 0 { u += Float(width) }
        if u >= Float(width) { u -= Float(width) }
        let v = max(0, min(Float(height-1), (90 - site.lat) * density - shift))
        let row = Int(v), col = Int(u)
        let a = row*width + col, b = col == width-1 ? a-col : a+1
        let jump = row == height-1 ? 0 : width
        let c = a+jump, d = b+jump
        let x = u - Float(col), y = v - Float(row)
        let nw = Float(grid[a]), ne = Float(grid[b]), sw = Float(grid[c]), se = Float(grid[d])
        let n = nw + (ne-nw)*x, s = sw + (se-sw)*x
        let level = n + (s-n)*y - 127.5
        let dx = (ne-nw)*(1-y) + (se-sw)*y
        let slope = max(-0.36, min(0.49, (dx + s-n) * 0.012))
        var cover: Float = 0
        if !ice.isEmpty {
            let north = frozen(a)*(1-x) + frozen(b)*x
            let south = frozen(c)*(1-x) + frozen(d)*x
            cover = north*(1-y) + south*y
        }
        return (level, slope, cover)
    }

    typealias RGB = SIMD3<Float>

    @inline(__always)
    private func mix(_ a: RGB, _ b: RGB, _ amount: Float) -> RGB {
        a + (b - a) * max(0, min(1, amount))
    }

    // Warm, dry regions in an otherwise cool hypsometric palette.
    private func sand(_ p: Site) -> Float {
        func patch(_ lat: Float, _ lon: Float, _ h: Float, _ w: Float) -> Float {
            let v = (p.lat - lat) / h, u = (p.lon - lon) / w
            return (1 - u*u - v*v) * 1.8
        }
        if p.lon < -50 {
            return max(patch(34, -111, 14, 16), patch(-24, -70, 14, 7))
        }
        if p.lat < 0 {
            return max(patch(-25, 134, 15, 24), patch(-23, 18, 10, 12))
        }
        return max(patch(23, 12, 14, 40), patch(25, 48, 12, 24), patch(42, 82, 12, 36))
    }

    // Illustrative colour variation for ancient terrain. Work in degrees of
    // latitude and whole longitudinal cycles so the palette wraps at 180°.
    private func aridity(_ p: Site, relief: Float) -> Float {
        if age < 5_000_000 { return sand(p) }
        let lat = p.lat * Projection.radians, lon = p.lon * Projection.radians
        let a = sin(lon*3 + lat*8) + 0.7*sin(lon*7 - lat*9)
        let b = sin(lon*13 + lat*17) + 0.6*sin(lon*23 - lat*19)
        let belt = abs(p.lat + a*4.8 + b*2.4 + (relief - 0.28)*13)
        let drying = (1 - abs(belt-26)/20) * (age >= 200_000_000 ? 1.18 : 0.85)
        return drying + b*0.08 + (relief-0.25)*0.55
    }

    // A little grain breaks up broad, flat shelves at high zoom. It is
    // anchored to the surface and never changes the sign of the elevation.
    @inline(__always)
    private func stone(_ p: Site) -> Float {
        let i = UInt32((90 - p.lat) * 11), j = UInt32((180 + p.lon) * 11)
        var h = (i &* 0x1f1f1f1f) ^ (j &* 0x45d9f3b)
        h = (h ^ (h >> 16)) &* 0x45d9f3b
        return Float((h >> 16) & 255) / 255 - 0.5
    }

    private func lava(_ heat: Float, slope: Float, sun: Float, z: Float) -> RGB {
        // Hot cracks are self-luminous, even on the night side.
        var crust = mix(RGB(33, 28, 44), RGB(112, 62, 49), heat * 2)
        crust *= (0.36 + 0.91*sun) * (1 + slope)
        var fire = mix(RGB(154, 22, 9), RGB(255, 82, 10), (heat - 0.36)*3.2)
        fire = mix(fire, RGB(255, 174, 38), (heat - 0.65)*4.5)
        fire = mix(fire, RGB(255, 247, 175), (heat - 0.83)*6)
        var color = mix(crust, fire, (heat - 0.26)*4)
        let rim = 1-z
        color += RGB(157, 34, 1) * (rim*rim)
        return mix(color, RGB(255, 188, 73), rim*rim*rim*rim)
    }

    private func terrain(_ site: Site, x: Float, y: Float, z: Float, transition: TerrainFrame?) -> RGB {
        let (level, slope, ice) = transition?.sample(site) ?? sample(site)
        let sun = max(0, -0.46 * x + 0.51 * y + 0.76 * z)
        let noise = stone(site)
        if molten {
            return lava((level + 127.5) / 255 + 0.043*noise, slope: slope, sun: sun, z: z)
        }
        let relief = abs(level) / 128
        let latitude = abs(site.lat)
        var color: RGB
        if level > 0 {
            let ochre = RGB(222, 168, 103)
            if age > 430_000_000 {
                color = mix(RGB(223, 184, 125), RGB(147, 77, 51), relief*2)
                if age >= 2_330_000_000 {
                    color = mix(RGB(92, 63, 63), RGB(215, 117, 62), relief*2.4)
                }
            } else {
                color = mix(RGB(41, 143, 102), RGB(153, 178, 105), relief * 1.35)
                color = mix(color, ochre, aridity(site, relief: relief))
                color = mix(color, RGB(184, 144, 107), (relief - 0.32)*2)
            }
            var frost = (relief - 0.69) * 4
            if age < 5_000_000 && self.ice.isEmpty {
                var polar = (latitude - 66)*0.1 + relief*0.65
                if site.lat > 60 && site.lon > -62 && site.lon < -23 { polar += 0.46 }
                if site.lat < -63 { polar += 0.7 }
                frost = max(frost, polar)
            }
            // Stylized southern polar snow. Only the PaleoMIST frames have
            // measured model ice heights and a separate grounded ice mask.
            if (5_000_000...25_000_000).contains(age) || (285_000_000...320_000_000).contains(age) {
                frost = max(frost, (-site.lat - 65)*0.11 + relief*0.66)
            }
            color = mix(color, RGB(229, 246, 249), frost)
            let shading = illustrative ? slope : max(-0.38, min(0.48, slope * 1.18))
            color *= 1 + shading + noise * 0.14
        } else {
            color = mix(RGB(49, 194, 190), RGB(15, 103, 166), relief*2.7)
            color = mix(color, RGB(8, 42, 99), (relief - 0.32)*2.1)
            if age >= 1_800_000_000 {
                color = mix(color, RGB(10, 73, 82), 0.31)
            }
            color *= 1 + slope*0.62 + noise*0.04
            let glint = max(0, -0.35*x + 0.32*y + 0.88*z)
            let g4 = glint*glint*glint*glint, g16 = g4*g4*g4*g4
            color += RGB(29, 50, 44) * g16*g16
        }
        if snowball {
            let shelf = level > 0 ? RGB(240, 250, 255) : RGB(158, 210, 237)
            let frozen = shelf * (1 + slope*0.65 + noise*0.07)
            color = mix(color, frozen, level > 0 ? 0.88 : (latitude + 6) * 0.045 + relief*0.48)
        } else if ice > 0 {
            color = mix(color, RGB(218, 241, 250) * (1 + 0.67*slope + noise*0.04), ice*1.8)
        }
        let guide = min(abs(site.lat - (site.lat / 15).rounded() * 15),
                        abs(site.lon - (site.lon / 30).rounded() * 30))
        color = mix(color, RGB(161, 232, 245), 0.17 - 0.6 * guide)
        color *= 0.42 + 0.69 * sun
        let rim = 1 - z, rim2 = rim * rim
        color += RGB(8, 42, 75) * rim2
        return mix(color, RGB(117, 222, 255), rim2 * rim2 * (0.60 + 0.4*sun))
    }

    private func sky(_ distance: Float, _ x: Int, _ y: Int) -> RGB {
        let halo = 1 / (1 + 17 * distance)
        var color = RGB(6, 15, 29) + (molten ? RGB(227, 65, 6) : RGB(14, 77, 146)) * halo * halo
        color += (molten ? RGB(120, 95, 27) : RGB(24, 81, 79)) * max(0, 1 - distance * 130)
        var hash = UInt32(truncatingIfNeeded: x &* 1_664_525 &+ y &* 101_390_423)
        hash = (hash ^ (hash >> 16)) &* 0x45D9F3B
        hash ^= hash >> 16
        if hash < 5_200_000 {
            color += RGB(142, 184, 221) * (0.18 + Float(hash % 93) / 143)
        }
        return color
    }

    func render(_ globe: Globe, width: Int, height: Int, transition: TerrainFrame? = nil) -> [UInt8] {
        let frame = Rect2D(x: 0, y: 0, width: Float(width), height: Float(height))
        let camera = Projection(globe, in: frame)
        let scale = 1 / camera.radius
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            let y = (frame.midY - Float(row) - 0.5) * scale
            for col in 0..<width {
                let x = (Float(col) + 0.5 - frame.midX) * scale
                let d2 = x*x + y*y
                let rgb: RGB
                if d2 <= 1 {
                    let z = sqrt(1 - d2)
                    let site = camera.unproject(x: x, y: y, z: z)
                    rgb = terrain(site, x: x, y: y, z: z, transition: transition)
                } else {
                    rgb = sky(sqrt(d2) - 1, col, row)
                }
                let k = (row * width + col) * 4
                pixels[k] = UInt8(clamping: Int(rgb.z))
                pixels[k + 1] = UInt8(clamping: Int(rgb.y))
                pixels[k + 2] = UInt8(clamping: Int(rgb.x))
            }
        }
        return pixels
    }
}
