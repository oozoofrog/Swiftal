import Foundation
import Swiftal

/// Angles in degrees, with north up. Positive longitude is east.
struct Globe: Equatable, Sendable {
    var center: Site
    var zoom: Float = 1

    static func wrapped(_ angle: Float) -> Float {
        let shifted = (angle + 180).truncatingRemainder(dividingBy: 360)
        return (shifted < 0 ? shifted + 360 : shifted) - 180
    }

    func rotated(dx: Float, dy: Float, radius: Float) -> Globe {
        let gain = 65 / max(1, radius)
        return Globe(center: Site(max(-90, min(90, center.lat + dy * gain)),
                                  Globe.wrapped(center.lon - dx * gain)), zoom: zoom)
    }

    mutating func magnify(by factor: Float) {
        zoom = min(3, max(1, zoom * factor))
    }

    /// Ease over the shorter longitude change, including trips across the date line.
    static func travel(from start: Site, to end: Site, progress: Float) -> Globe {
        if progress <= 0 { return Globe(center: start) }
        if progress >= 1 { return Globe(center: end) }
        let t = progress * progress * (3 - 2 * progress)
        let lat = start.lat + (end.lat - start.lat) * t
        let lon = start.lon + wrapped(end.lon - start.lon) * t
        return Globe(center: Site(lat, wrapped(lon)))
    }
}

/// The same policy governs painting, hit testing and recentering.
enum Markers: Sendable, Equatable {
    case modern, local, reconstructed(Site), unlocated, hidden

    func site(_ index: Int, selected: Int) -> Site? {
        switch self {
        case .modern: return Moment.all[index].site
        case .local: return index == selected ? Moment.all[index].site : nil
        case .reconstructed(let point): return index == selected ? point : nil
        case .unlocated, .hidden: return nil
        }
    }
}

/// Orthographic camera shared by sampling, marker placement and hit testing.
struct Projection: Sendable {
    let frame: Rect2D
    let markers: Markers
    let radius, cosLat, sinLat, longitude: Float
    static let radians = Float.pi / 180

    init(_ globe: Globe, in frame: Rect2D, markers: Markers = .modern) {
        self.frame = frame
        self.markers = markers
        radius = max(1, min(frame.width, frame.height) * 0.4375 * globe.zoom)
        let lat = globe.center.lat * Self.radians
        cosLat = cos(lat)
        sinLat = sin(lat)
        longitude = globe.center.lon
    }

    func project(_ site: Site) -> Point2D? {
        let lat = site.lat * Self.radians
        let delta = (site.lon - longitude) * Self.radians
        let forward = cos(lat) * cos(delta)
        let z = sin(lat) * sinLat + forward * cosLat
        guard z > 0 else { return nil }
        let x = frame.midX + radius * cos(lat) * sin(delta)
        let y = frame.midY - radius * (sin(lat) * cosLat - forward * sinLat)
        guard x >= frame.x, x <= frame.maxX, y >= frame.y, y <= frame.maxY else { return nil }
        return Point2D(x: x, y: y)
    }

    /// Inverse rotation of a unit normal pointing out of the visible hemisphere.
    @inline(__always)
    func unproject(x: Float, y: Float, z: Float) -> Site {
        let latitude = asin(max(-1, min(1, y * cosLat + z * sinLat))) / Self.radians
        var lon = longitude + atan2(x, z * cosLat - y * sinLat) / Self.radians
        if lon >= 180 { lon -= 360 }
        if lon < -180 { lon += 360 }
        return Site(latitude, lon)
    }

    struct Pin: Sendable {
        let index: Int
        let point: Point2D
    }

    struct Annotation: Sendable {
        let caption: String
        let label: Rect2D
        let lens: Rect2D?

        func contains(_ point: Point2D) -> Bool {
            label.contains(point) || lens?.contains(point) == true
        }
    }

    func annotation(selected: Int, detail: Bool) -> Annotation? {
        let story = Moment.all[selected]
        guard frame.width >= 170, frame.height >= 150, markers != .hidden else { return nil }
        let p: Point2D
        if markers == .unlocated {
            guard detail else { return nil }
            p = Point2D(x: frame.midX, y: frame.midY)
        } else {
            guard let site = markers.site(selected, selected: selected),
                  let point = project(site) else { return nil }
            p = point
        }
        let name = String(story.place.prefix { $0 != "·" }).trimmingCharacters(in: .whitespaces)
        let title: String
        if detail { title = story.clue }
        else if case .reconstructed = markers { title = "당시 추정 위치" }
        else { title = name }
        let width = min(frame.width - 8, 25 + Float(title.count) * 13.5)
        let side: Float = p.x > frame.midX + 4 ? -1 : 1
        var left = p.x + (side > 0 ? 22 : -22 - width)
        var top = p.y - frame.y >= 72 ? p.y - 65 : p.y + 34
        var lens: Rect2D?
        if detail {
            let size = min(164, min(frame.width, frame.height) * 0.32)
            let cx = max(frame.x + size/2 + 4, min(frame.maxX - size/2 - 4, p.x + side * (size/2 + 32)))
            let cy = max(frame.y + size/2 + 4, min(frame.maxY - size/2 - 37, p.y - size*0.54))
            lens = Rect2D(x: cx - size/2, y: cy - size/2, width: size, height: size)
            left = cx - width/2
            top = cy + size/2 - 4
            if top < p.y + 22 && top + 30 > p.y - 22 {
                if p.y + 56 < frame.maxY { top = p.y + 22 }
                else { top = p.y - 54 }
            }
        }
        left = max(frame.x + 4, min(frame.maxX - width - 4, left))
        return Annotation(caption: title, label: Rect2D(x: left, y: top, width: width, height: 30), lens: lens)
    }

    /// The selected story wins collisions. Neighboring stops from its era
    /// come next. Omitted pins remain reachable through the six-stop index.
    func pins(selected: Int, detail: Bool = false) -> [Pin] {
        if markers != .modern {
            guard let site = markers.site(selected, selected: selected),
                  let p = project(site) else { return [] }
            return [Pin(index: selected, point: p)]
        }
        let note = annotation(selected: selected, detail: detail)
        let chapter = selected / Moment.perEra
        let ids = Moment.all.indices.filter { $0 != selected }
        let order = [selected] + ids.filter { $0 / Moment.perEra == chapter }
            + ids.filter { $0 / Moment.perEra != chapter }
        var visible = [Pin]()
        for index in order {
            guard let p = project(Moment.all[index].site) else { continue }
            if index != selected && note?.contains(p) == true { continue }
            if visible.contains(where: { pin in
                let dx = p.x - pin.point.x, dy = p.y - pin.point.y
                let distance: Float = pin.index == selected ? 27 : 14
                return dx*dx + dy*dy < distance * distance
            }) { continue }
            visible.append(Pin(index: index, point: p))
        }
        return visible
    }

    func hit(_ point: Point2D, selected: Int, detail: Bool = false) -> Int? {
        if annotation(selected: selected, detail: detail)?.contains(point) == true { return selected }
        if markers == .unlocated {
            let dx = point.x - frame.midX, dy = point.y - frame.midY
            return dx*dx + dy*dy <= radius*radius ? selected : nil
        }
        var nearest: Int?
        var best: Float = 18 * 18
        for pin in pins(selected: selected, detail: detail) {
            let dx = pin.point.x - point.x, dy = pin.point.y - point.y
            let d = dx*dx + dy*dy
            if d <= best { nearest = pin.index; best = d }
        }
        return nearest
    }
}
