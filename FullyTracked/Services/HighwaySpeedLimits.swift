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

    static func observationStart(fixes: [LocationFix], endingAt fix: LocationFix) -> LocationFix? {
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        guard point.valid, (fix.speed ?? 0) >= 2 else { return nil }
        return fixes.dropLast().reversed().first {
            let age = fix.timestamp.timeIntervalSince($0.timestamp)
            return age > 0 && age <= 8 && $0.accuracy >= 0 && $0.accuracy <= 15 &&
                LocalRouteRefinement.distance(point, DrivePoint(lat: $0.latitude, lon: $0.longitude)) >= 18
        }
    }

    /// Keep the route identity across speed zones, but require two readings
    /// in the same zone before displaying a section limit.
    func reading(fixes: [LocationFix], road: DriveRoadReading? = nil, allowSectionLimit: Bool = true,
                 overture: Bool = false) -> DriveRoadReading? {
        guard let fix = fixes.last, fix.accuracy >= 0, fix.accuracy <= 15,
              let course = fix.course, (0..<360).contains(course),
              let prior = Self.observationStart(fixes: fixes, endingAt: fix) else { return nil }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let start = DrivePoint(lat: prior.latitude, lon: prior.longitude)
        let dx = (point.lon - start.lon) * cos(point.lat * .pi / 180)
        let bearing = (atan2(dx, point.lat - start.lat) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        guard start.valid, DriveRoadReading.headingDifference(bearing, course) <= 25,
              let section = match(point, heading: course, kind: road?.kind, overture: overture),
              let priorSection = match(start, heading: bearing, kind: road?.kind, overture: overture),
              priorSection.route == section.route else { return nil }
        let useLimit = allowSectionLimit && road?.limit == nil && priorSection == section
        if var road {
            guard road.learnable, road.applies(to: fix),
                  match(road.point, heading: road.heading, kind: road.kind, overture: overture) == section else { return nil }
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

    private func match(_ point: DrivePoint, heading: Double, kind: DriveRoadKind?, overture: Bool) -> Section? {
        let scale = cos(point.lat * .pi / 180)
        var result: Section?
        let unambiguous = visit(near: point, radius: 1) { a, b, system, candidate in
            // Overture uses our own class codes. Keep motorway and arterial
            // signs off frontage streets. Secondary roads are classified as
            // local by Valhalla and highway by the bundled OSM graph.
            if overture && system == 4 {
                // This code is exclusive to service streets in Overture packs.
                // Never project a service-road sign onto an adjacent main road.
                guard kind == .service else { return true }
            } else if overture {
                switch kind {
                case .service, .dirt: return true
                case .interstate where system != 1,
                     .highway where ![2, 3, 5].contains(system),
                     .local where system < 5, .neighborhood where system != 7,
                     nil where system < 5: return true
                default: break
                }
            } else {
                switch kind {
                case .service, .dirt: return true
                case .neighborhood where system < 5, .local where system < 3,
                     .interstate where system > 3, .highway where system > 5: return true
                default: break
                }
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

    /// Use the matched section only to find the starting segment. At a junction
    /// the street can continue straight while the numbered highway turns.
    func continuation(road: DriveRoadReading, route: UInt16) -> DriveRoadAhead? {
        var neighbors: [DrivePoint: [DrivePoint: UInt16]] = [:]
        var start: (from: DrivePoint, to: DrivePoint, separation: Double)?
        _ = visit(near: road.point, radius: 3) { a, b, _, section in
            neighbors[a, default: [:]][b] = section.route
            neighbors[b, default: [:]][a] = section.route
            guard section.route == route else { return true }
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
        var ids: Set<String> = [road.id, "hpms-\(route)"]
        var currentRoute = route
        while let last = shape.last, let adjacent = neighbors[last], shape.count < 500 {
            let previous = shape[shape.count - 2]
            let incoming = DriveFollowCamera.bearing(from: previous, to: last)
            let options: [(DrivePoint, UInt16)] = adjacent.compactMap { point, id in
                point == previous ? nil : (point, id)
            }
            let exits = options.map { point, id in
                DriveRoadAhead.Exit(turn: DriveRoadReading.headingDifference(incoming,
                    DriveFollowCamera.bearing(from: last, to: point)), sameRoute: id == currentRoute)
            }
            guard let index = DriveRoadAhead.Exit.preferred(in: exits) else { break }
            let (next, id) = options[index]
            guard seen.insert(next).inserted else { break }
            shape.append(next)
            currentRoute = id
            ids.insert("hpms-\(id)")
        }
        return DriveRoadAhead(shape: shape, roadIDs: ids)
    }

    /// Binary search the rows of the bundled 0.01-degree grid. Return false
    /// when the caller stops early (e.g. conflicting nearby speed sections).
    private func visit(near point: DrivePoint, radius: Int,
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
