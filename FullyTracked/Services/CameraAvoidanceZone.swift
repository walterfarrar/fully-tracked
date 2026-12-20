import Foundation

/// One footprint drives both route verification and Valhalla exclusions.
/// Known headings use a cone; unknown headings cover every direction.
/// All mapped headings, including north (0), are retained. These are modeled
/// footprints, not measured visibility or a guarantee of camera coverage.
struct CameraAvoidanceZone {
    static let radius = 80.0
    static let spread = 70.0
    private struct XY { var x: Double; var y: Double }
    private let origin: DrivePoint
    private let longitudeScale: Double
    private let polygons: [[XY]]
    // Alerts and route intersection checks only need the local polygons.
    // Build coordinate arrays only for rendering and router requests.
    var rings: [[[Double]]] {
        polygons.map { polygon in polygon.map {
            [origin.lon + $0.x / longitudeScale, origin.lat + $0.y / 111_320]
        } }
    }

    init(camera: MappedCamera) {
        origin = camera.point
        longitudeScale = 111_320 * max(0.05, cos(camera.point.lat * .pi / 180))
        let headings = camera.directions.filter { $0.isFinite && $0 >= 0 && $0 <= 360 }
        // Circumscribe the arc by less than 10 cm, so straight polygon sides
        // do not leave gaps inside the advertised 80 m detection radius.
        let radius = Self.radius / cos(.pi / 72)
        let directions: [Double?] = headings.isEmpty ? [nil] : headings.map { Optional($0) }
        let polygons: [[XY]] = directions.map { heading in
            let steps = heading == nil ? 72 : Int(Self.spread / 5)
            let start = (heading ?? 0) - (heading == nil ? 0 : Self.spread / 2)
            let sweep = heading == nil ? 360.0 : Self.spread
            var polygon: [XY] = heading == nil ? [] : [XY(x: 0, y: 0)]
            for step in 0...steps {
                let angle = (start + sweep * Double(step) / Double(steps)) * .pi / 180
                polygon.append(XY(x: radius * sin(angle), y: radius * cos(angle)))
            }
            polygon.append(polygon[0])
            return polygon
        }
        self.polygons = polygons
    }

    func intersects(_ a: DrivePoint, _ b: DrivePoint) -> Bool {
        crossingPoint(a, b) != nil
    }

    /// A point on the actual road segment inside the camera footprint, for
    /// targeted edge exclusions when excluding whole areas overblocks roads.
    func crossingPoint(_ start: DrivePoint, _ end: DrivePoint) -> DrivePoint? {
        guard let intersection = crossingRange(start, end) else { return nil }
        return Self.interpolate(start, end, at: (intersection.lowerBound + intersection.upperBound) / 2)
    }

    func crossingRange(_ start: DrivePoint, _ end: DrivePoint) -> ClosedRange<Double>? {
        let a = XY(x: (start.lon - origin.lon) * longitudeScale, y: (start.lat - origin.lat) * 111_320)
        let b = XY(x: (end.lon - origin.lon) * longitudeScale, y: (end.lat - origin.lat) * 111_320)
        for polygon in polygons {
            let edges = zip(polygon, polygon.dropFirst())
            let area = edges.reduce(0.0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y }
            let orientation = area >= 0 ? 1.0 : -1.0
            var low = 0.0, high = 1.0
            for (c, d) in edges {
                let originSide = orientation * ((d.x - c.x) * (a.y - c.y) - (d.y - c.y) * (a.x - c.x))
                let slope = orientation * ((d.x - c.x) * (b.y - a.y) - (d.y - c.y) * (b.x - a.x))
                if abs(slope) < 1e-10 {
                    if originSide < -1e-8 { low = 2; break }
                } else {
                    let t = -originSide / slope
                    if slope > 0 { low = max(low, t) } else { high = min(high, t) }
                }
                if low > high + 1e-10 { break }
            }
            if low <= high + 1e-10 {
                let start = max(0, min(1, low))
                return start...max(start, min(1, high))
            }
        }
        return nil
    }

    static func interpolate(_ start: DrivePoint, _ end: DrivePoint, at fraction: Double) -> DrivePoint {
        DrivePoint(lat: start.lat + fraction * (end.lat - start.lat), lon: start.lon + fraction * (end.lon - start.lon))
    }
}
