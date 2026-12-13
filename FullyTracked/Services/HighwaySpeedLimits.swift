import Foundation

/// Public FHWA Highway Performance Monitoring System data. A section's
/// predominant daytime automobile limit is less specific than a mapped sign.
struct HighwaySpeedLimits {
    static let bundled: HighwaySpeedLimits? = {
        guard let url = Bundle.main.url(forResource: "alabama-hpms-2024", withExtension: "bin"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return HighwaySpeedLimits(data: data)
    }()

    private let data: Data
    private let count: Int

    init?(data: Data) {
        guard data.count >= 8, data.prefix(4) == Data("HPM1".utf8) else { return nil }
        let count = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))) }
        guard count > 0, data.count == 8 + count * 16 else { return nil }
        self.data = data
        self.count = count
    }

    private struct Section: Equatable {
        let route: UInt16
        let mph: Int
    }

    /// Do not snap a single position to the nearest road with a known limit.
    /// Require travel along the same route and within the same speed zone.
    func reading(fixes: [LocationFix], road: DriveRoadReading? = nil) -> DriveRoadReading? {
        guard let fix = fixes.last, fix.accuracy >= 0, fix.accuracy <= 15,
              let course = fix.course, (0..<360).contains(course), (fix.speed ?? 0) >= 2 else { return nil }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        guard point.valid, let prior = fixes.dropLast().reversed().first(where: {
            let age = fix.timestamp.timeIntervalSince($0.timestamp)
            return age > 0 && age <= 8 && $0.accuracy >= 0 && $0.accuracy <= 15 &&
                LocalRouteRefinement.distance(point, DrivePoint(lat: $0.latitude, lon: $0.longitude)) >= 18
        }) else { return nil }
        let start = DrivePoint(lat: prior.latitude, lon: prior.longitude)
        let dx = (point.lon - start.lon) * cos(point.lat * .pi / 180)
        let bearing = (atan2(dx, point.lat - start.lat) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        guard start.valid, DriveRoadReading.headingDifference(bearing, course) <= 25,
              let section = match(point, heading: course, kind: road?.kind),
              match(start, heading: bearing, kind: road?.kind) == section else { return nil }
        if let road {
            guard road.limit == nil, road.learnable, road.applies(to: fix),
                  match(road.point, heading: road.heading, kind: road.kind) == section else { return nil }
        }
        return DriveRoadReading(point: point, timestamp: fix.timestamp, id: "hpms-\(section.route)",
            kind: road?.kind ?? .local, limit: Double(section.mph) * 0.44704, heading: course,
            learnable: false, isSectionLimit: true)
    }

    private func match(_ point: DrivePoint, heading: Double, kind: DriveRoadKind?) -> Section? {
        // See routing/build_speed_limits.py. Binary-search the three nearby
        // rows of 0.01° cells, then project onto the candidate line segments.
        let row = Int(floor(point.lat * 100)), col = Int(floor(point.lon * 100)) + 18000
        let scale = cos(point.lat * .pi / 180)
        var result: Section?
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Section? in
            func key(_ index: Int) -> Int {
                Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8 + index * 16, as: UInt32.self)))
            }
            for r in (row - 1)...(row + 1) {
                let center = r * 65536 + col
                var i = 0, high = count
                while i < high {
                    let mid = (i + high) / 2
                    if key(mid) < center - 1 { i = mid + 1 } else { high = mid }
                }
                while i < count, key(i) <= center + 1 {
                    let cell = key(i), offset = 8 + i * 16
                    i += 1
                    let system = bytes[offset + 14], mph = Int(bytes[offset + 15])
                    guard (1...7).contains(system), (5...85).contains(mph) else { continue }
                    switch kind {
                    case .service, .dirt: continue
                    case .neighborhood where system < 5, .local where system < 3,
                         .interstate where system > 3, .highway where system > 5: continue
                    default: break
                    }
                    func delta(_ field: Int) -> Double {
                        Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + field, as: Int16.self)))
                    }
                    let x = Double(cell % 65536 - 18000) * 10000 - point.lon * 1e6
                    let y = Double(r) * 10000 - point.lat * 1e6
                    let ax = (x + delta(4)) * scale, ay = y + delta(6)
                    let dx = (delta(8) - delta(4)) * scale, dy = delta(10) - delta(6)
                    let length2 = dx * dx + dy * dy
                    guard length2 > 0 else { continue }
                    let t = min(1, max(0, -(ax * dx + ay * dy) / length2))
                    let distance = hypot(ax + t * dx, ay + t * dy) * 0.11132
                    guard distance <= (kind == nil ? 8 : 12) else { continue }
                    let angle = DriveRoadReading.headingDifference(heading, atan2(dx, dy) * 180 / .pi)
                    guard min(angle, 180 - angle) <= 25 else { continue }
                    let route = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 12, as: UInt16.self))
                    let candidate = Section(route: route, mph: mph)
                    if let result, result != candidate { return nil }
                    result = candidate
                }
            }
            return result
        }
    }
}
