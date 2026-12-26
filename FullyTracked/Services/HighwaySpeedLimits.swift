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

    /// Keep the route identity across speed zones, but require two readings
    /// in the same zone before displaying a section limit.
    func reading(fixes: [LocationFix], road: DriveRoadReading? = nil, allowSectionLimit: Bool = true) -> DriveRoadReading? {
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
              let priorSection = match(start, heading: bearing, kind: road?.kind),
              priorSection.route == section.route else { return nil }
        let useLimit = allowSectionLimit && road?.limit == nil && priorSection == section
        if var road {
            guard road.learnable, road.applies(to: fix),
                  match(road.point, heading: road.heading, kind: road.kind) == section else { return nil }
            road.sectionRoute = section.route
            if useLimit {
                road.limit = Double(section.mph) * 0.44704
                road.isSectionLimit = true
                road.learnable = false
            }
            return road
        }
        return DriveRoadReading(point: point, timestamp: fix.timestamp, id: "hpms-\(section.route)",
            kind: .local, limit: useLimit ? Double(section.mph) * 0.44704 : nil, heading: course,
            learnable: false, isSectionLimit: useLimit, sectionRoute: section.route)
    }

    private func match(_ point: DrivePoint, heading: Double, kind: DriveRoadKind?) -> Section? {
        let scale = cos(point.lat * .pi / 180)
        var result: Section?
        let unambiguous = visit(near: point, radius: 1) { a, b, system, candidate in
            switch kind {
            case .service, .dirt: return true
            case .neighborhood where system < 5, .local where system < 3,
                 .interstate where system > 3, .highway where system > 5: return true
            default: break
            }
            let ax = (a.lon - point.lon) * scale, ay = a.lat - point.lat
            let dx = (b.lon - a.lon) * scale, dy = b.lat - a.lat
            let length2 = dx * dx + dy * dy
            guard length2 > 0 else { return true }
            let t = min(1, max(0, -(ax * dx + ay * dy) / length2))
            let distance = hypot(ax + t * dx, ay + t * dy) * 111_320
            guard distance <= (kind == nil ? 8 : 12) else { return true }
            let angle = DriveRoadReading.headingDifference(heading, atan2(dx, dy) * 180 / .pi)
            guard min(angle, 180 - angle) <= 25 else { return true }
            if let result, result != candidate { return false }
            result = candidate
            return true
        }
        return unambiguous ? result : nil
    }

    /// Follow connected geometry in either inventory direction. A speed-zone
    /// boundary is fine, but never jump a gap or guess which branch to take.
    func continuation(road: DriveRoadReading, route: UInt16) -> DriveRoadAhead? {
        var neighbors: [DrivePoint: Set<DrivePoint>] = [:]
        var start: (from: DrivePoint, to: DrivePoint, separation: Double)?
        _ = visit(near: road.point, radius: 3, route: route) { a, b, _, _ in
            neighbors[a, default: []].insert(b)
            neighbors[b, default: []].insert(a)
            let shape = [a, b]
            guard let match = DriveGeometry.match(road.point, shape: shape,
                distances: DriveGeometry.distances(shape), near: nil),
                match.separation <= 12, match.separation < (start?.separation ?? .infinity) else { return true }
            let angle = DriveRoadReading.headingDifference(road.heading, match.heading)
            if angle <= 25 { start = (a, b, match.separation) }
            else if angle >= 155 { start = (b, a, match.separation) }
            return true
        }
        guard let start else { return nil }
        var shape = [start.from, start.to]
        var seen: Set<DrivePoint> = [start.from, start.to]
        while let last = shape.last, let adjacent = neighbors[last], adjacent.count == 2,
              let next = adjacent.first(where: { !seen.contains($0) }), shape.count < 500 {
            seen.insert(next)
            shape.append(next)
        }
        return DriveRoadAhead(shape: shape, roadIDs: [road.id, "hpms-\(route)"])
    }

    /// Binary search the rows of the bundled 0.01-degree grid. Return false
    /// when the caller stops early (e.g. conflicting nearby speed sections).
    private func visit(near point: DrivePoint, radius: Int, route: UInt16? = nil,
                       body: (DrivePoint, DrivePoint, UInt8, Section) -> Bool) -> Bool {
        let row = Int(floor(point.lat * 100)), col = Int(floor(point.lon * 100)) + 18000
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            func key(_ index: Int) -> Int {
                Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8 + index * 16, as: UInt32.self)))
            }
            for r in (row - radius)...(row + radius) {
                let center = r * 65536 + col
                var i = 0, high = count
                while i < high {
                    let mid = (i + high) / 2
                    if key(mid) < center - radius { i = mid + 1 } else { high = mid }
                }
                while i < count, key(i) <= center + radius {
                    let cell = key(i), offset = 8 + i * 16
                    i += 1
                    let system = bytes[offset + 14], mph = Int(bytes[offset + 15])
                    guard (1...7).contains(system), (5...85).contains(mph) else { continue }
                    let id = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 12, as: UInt16.self))
                    if let route, route != id { continue }
                    func delta(_ field: Int) -> Double {
                        Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + field, as: Int16.self)))
                    }
                    let x = Double(cell % 65536 - 18000) * 10000
                    let y = Double(r) * 10000
                    let a = DrivePoint(lat: (y + delta(6)) / 1e6, lon: (x + delta(4)) / 1e6)
                    let b = DrivePoint(lat: (y + delta(10)) / 1e6, lon: (x + delta(8)) / 1e6)
                    if !body(a, b, system, Section(route: id, mph: mph)) { return false }
                }
            }
            return true
        }
    }
}
