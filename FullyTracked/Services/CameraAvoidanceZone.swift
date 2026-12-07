import Foundation

/// One footprint drives both route verification and Valhalla exclusions.
/// Known headings cover the facing half of the buffer; unknown headings cover
/// every direction. All mapped headings, including north (0), are retained.
struct CameraAvoidanceZone {
    private struct XY { var x: Double; var y: Double }
    private let origin: DrivePoint
    private let longitudeScale: Double
    private let polygons: [[XY]]
    let rings: [[[Double]]]

    init(camera: MappedCamera) {
        origin = camera.point
        longitudeScale = 111_320 * max(0.05, cos(camera.point.lat * .pi / 180))
        let headings = camera.directions.filter { $0.isFinite && $0 >= 0 && $0 <= 360 }
        // Circumscribe the arc by less than 10 cm, so straight polygon sides
        // do not leave gaps inside the advertised 80 m detection radius.
        let radius = PrivacyRouting.cameraBuffer / cos(.pi / 72)
        let directions: [Double?] = headings.isEmpty ? [nil] : headings.map { Optional($0) }
        let polygons: [[XY]] = directions.map { heading in
            let steps = heading == nil ? 72 : 36
            let start = (heading ?? 0) - (heading == nil ? 0 : 90)
            let sweep = heading == nil ? 360.0 : 180.0
            var polygon: [XY] = heading == nil ? [] : [XY(x: 0, y: 0)]
            for step in 0...steps {
                let angle = (start + sweep * Double(step) / Double(steps)) * .pi / 180
                polygon.append(XY(x: radius * sin(angle), y: radius * cos(angle)))
            }
            polygon.append(polygon[0])
            return polygon
        }
        self.polygons = polygons
        let lonScale = longitudeScale
        rings = polygons.map { polygon in polygon.map {
            [camera.point.lon + $0.x / lonScale, camera.point.lat + $0.y / 111_320]
        } }
    }

    func intersects(_ a: DrivePoint, _ b: DrivePoint) -> Bool {
        let a = XY(x: (a.lon - origin.lon) * longitudeScale, y: (a.lat - origin.lat) * 111_320)
        let b = XY(x: (b.lon - origin.lon) * longitudeScale, y: (b.lat - origin.lat) * 111_320)
        return polygons.contains { polygon in
            if Self.contains(a, polygon) || Self.contains(b, polygon) { return true }
            return zip(polygon, polygon.dropFirst()).contains { Self.crosses(a, b, $0.0, $0.1) }
        }
    }

    private static func contains(_ point: XY, _ polygon: [XY]) -> Bool {
        var inside = false
        for (a, b) in zip(polygon, polygon.dropFirst()) where (a.y > point.y) != (b.y > point.y) {
            if point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
        }
        return inside
    }

    private static func cross(_ a: XY, _ b: XY, _ c: XY) -> Double {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    private static func crosses(_ a: XY, _ b: XY, _ c: XY, _ d: XY) -> Bool {
        guard max(a.x, b.x) + 1e-8 >= min(c.x, d.x), max(c.x, d.x) + 1e-8 >= min(a.x, b.x),
              max(a.y, b.y) + 1e-8 >= min(c.y, d.y), max(c.y, d.y) + 1e-8 >= min(a.y, b.y) else { return false }
        let abC = cross(a, b, c), abD = cross(a, b, d), cdA = cross(c, d, a), cdB = cross(c, d, b)
        return abC * abD <= 1e-8 && cdA * cdB <= 1e-8
    }
}
