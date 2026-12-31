import Compression
import Foundation

/// Local geometry for Drive, independent of speed coverage and route costing.
/// Only inflate cells visited by the match or the forward walk.
struct DriveRoadIndex {
    static let bundled: DriveRoadIndex? = {
        guard let url = Bundle.main.url(forResource: "alabama-drive", withExtension: "bin"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return DriveRoadIndex(data: data)
    }()

    private let data: Data
    private let count: Int

    init?(data: Data) {
        guard data.count >= 8, data.prefix(4) == Data("DRV2".utf8) else { return nil }
        let count = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))) }
        guard count > 0, 8 + count * 12 < data.count else { return nil }
        self.data = data
        self.count = count
    }

    struct Edge {
        let a: DrivePoint
        let b: DrivePoint
        let way: UInt32
        let flags: UInt8
        let mph: UInt8
        var estimate: UInt8 = 0

        var postedMPH: UInt8? { (5...85).contains(mph) ? mph : nil }

        var heading: Double { DriveFollowCamera.bearing(from: a, to: b) }
        var ramp: Bool { flags & 8 != 0 }
        var circle: Bool { flags & 32 != 0 }
        var kind: DriveRoadKind {
            switch flags & 7 {
            case 0: return .interstate
            case 1: return .highway
            case 2: return .dirt
            case 3: return .neighborhood
            case 4: return .local
            default: return .service
            }
        }
    }

    private func cell(_ key: Int) -> [Edge] {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Edge] in
            func field(_ i: Int, _ column: Int = 0) -> Int {
                Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8 + i * 12 + column * 4, as: UInt32.self)))
            }
            var i = 0, high = count
            while i < high {
                let mid = (i + high) / 2
                if field(mid) < key { i = mid + 1 } else { high = mid }
            }
            guard i < count, field(i) == key else { return [] }
            let start = field(i, 1), size = field(i, 2)
            let end = i + 1 < count ? field(i + 1, 1) : bytes.count
            guard start >= 8 + count * 12, start < end, end <= bytes.count,
                  size > 0, size <= 1_048_576, size % 16 == 0 else { return [] }
            var raw = [UInt8](repeating: 0, count: size)
            let written = raw.withUnsafeMutableBufferPointer { buffer in
                compression_decode_buffer(buffer.baseAddress!, size, bytes.bindMemory(to: UInt8.self).baseAddress! + start,
                                          end - start, nil, COMPRESSION_ZLIB)
            }
            guard written == size else { return [] }
            let x = (key % 65536 - 18000) * 10000, y = (key / 65536) * 10000
            return raw.withUnsafeBytes { (record: UnsafeRawBufferPointer) -> [Edge] in
                func delta(_ offset: Int) -> Int {
                    Int(Int16(littleEndian: record.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                }
                func point(_ offset: Int) -> DrivePoint {
                    DrivePoint(lat: Double(y + delta(offset + 2)) / 1e6, lon: Double(x + delta(offset)) / 1e6)
                }
                var edges: [Edge] = []
                for offset in stride(from: 0, to: size, by: 16) {
                    let a = point(offset), b = point(offset + 4)
                    let way = UInt32(littleEndian: record.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self))
                    let flags = record[offset + 12]
                    let estimate = record[offset + 15]
                    edges.append(Edge(a: a, b: b, way: way, flags: flags, mph: record[offset + 13], estimate: estimate))
                    if flags & 16 == 0 {
                        edges.append(Edge(a: b, b: a, way: way, flags: flags, mph: record[offset + 14], estimate: estimate))
                    }
                }
                return edges
            }
        }
    }

    private func nearby(_ point: DrivePoint, visited: inout Set<Int>, visit: (Edge) -> Void) {
        guard point.valid else { return }
        let center = Int(floor(point.lat * 100)) * 65536 + Int(floor(point.lon * 100)) + 18000
        for row in -1...1 {
            for col in -1...1 {
                let key = center + row * 65536 + col
                if visited.insert(key).inserted { cell(key).forEach(visit) }
            }
        }
    }

    private struct Hit {
        let edge: Edge
        let point: DrivePoint
        let score: Double
    }

    private func match(_ position: DrivePoint, heading: Double, way: UInt32? = nil) -> Hit? {
        var cells = Set<Int>(), best: Hit?, other: Hit?
        nearby(position, visited: &cells) { edge in
            guard way == nil || edge.way == way else { return }
            let difference = DriveRoadReading.headingDifference(heading, edge.heading)
            guard difference <= 50 else { return }
            let dx = (edge.b.lon - edge.a.lon) * cos(position.lat * .pi / 180)
            let dy = edge.b.lat - edge.a.lat
            let x = (position.lon - edge.a.lon) * cos(position.lat * .pi / 180)
            let y = position.lat - edge.a.lat
            let length2 = dx * dx + dy * dy
            guard length2 > 0 else { return }
            let t = min(1, max(0, (x * dx + y * dy) / length2))
            let separation = hypot(x - t * dx, y - t * dy) * 111_320
            guard separation <= (way == nil ? 15 : 20) else { return }
            let hit = Hit(edge: edge, point: DriveFollowCamera.interpolate(edge.a, edge.b, t),
                          score: separation + difference * 0.15)
            if hit.score < (best?.score ?? .infinity) {
                if best?.edge.way != edge.way { other = best }
                best = hit
            } else if best?.edge.way != edge.way, hit.score < (other?.score ?? .infinity) {
                other = hit
            }
        }
        if let best, let other, other.score - best.score < 3,
           best.edge.b != other.edge.a, best.edge.a != other.edge.b { return nil }
        return best
    }

    func confirmedSpeedEdge(fixes: [LocationFix], way: UInt32) -> Edge? {
        guard let fix = fixes.last, let course = fix.course,
              let hit = match(DrivePoint(lat: fix.latitude, lon: fix.longitude), heading: course),
              hit.edge.way == way else { return nil }
        return confirmedSpeedEdge(fixes: fixes, hit: hit)
    }

    private func confirmedSpeedEdge(fixes: [LocationFix], hit: Hit) -> Edge? {
        guard hit.edge.postedMPH != nil || hit.edge.estimate > 0, hit.score <= 12,
              let fix = fixes.last, (0...15).contains(fix.accuracy), (fix.speed ?? 0) >= 1,
              let prior = fixes.dropLast().last, (0...15).contains(prior.accuracy),
              (0.1...5).contains(fix.timestamp.timeIntervalSince(prior.timestamp)), let bearing = prior.course,
              let previous = match(DrivePoint(lat: prior.latitude, lon: prior.longitude), heading: bearing),
              previous.score <= 12, previous.edge.way == hit.edge.way,
              previous.edge.mph == hit.edge.mph, previous.edge.estimate == hit.edge.estimate else { return nil }
        // Give the real section sources their 18 m observation window before
        // displaying any road-class guess, especially after a stop or turn.
        if hit.edge.postedMPH == nil, HighwaySpeedLimits.observationStart(fixes: fixes, endingAt: fix) == nil { return nil }
        return hit.edge
    }

    /// Fallback when the downloaded graph isn't available. A geometry match
    /// can guide the camera before two fixes agree on the posted limit.
    func reading(fixes: [LocationFix]) -> DriveRoadReading? {
        guard let fix = fixes.last, (0...25).contains(fix.accuracy), let course = fix.course,
              (0..<360).contains(course), (fix.speed ?? 0) >= DriveFollowCamera.minimumMovingSpeed,
              let hit = match(DrivePoint(lat: fix.latitude, lon: fix.longitude), heading: course) else { return nil }
        let edge = hit.edge
        var result = DriveRoadReading(point: hit.point, timestamp: fix.timestamp, id: "osm-\(edge.way)",
            kind: edge.kind, limit: nil, heading: edge.heading, learnable: !edge.ramp && !edge.circle,
            wayID: edge.way, isRamp: edge.ramp)
        let confirmed = confirmedSpeedEdge(fixes: fixes, hit: hit)
        result.allowsOnlineLimit = edge.mph == 0 && !edge.circle
        if let mph = confirmed?.postedMPH {
            result.useSupplement(Double(mph) * 0.44704, source: .osm)
        } else if edge.mph == 0, result.learnable {
            result.canRecordCruise = hit.score <= 12
            result = SpeedPacks.shared.reading(fixes: fixes, road: result) ?? result
            result.useRoadEstimate(from: confirmed)
        }
        result.learnable = false
        return result
    }

    func continuation(road: DriveRoadReading, meters: Double) -> DriveRoadAhead? {
        guard let way = road.wayID, let hit = match(road.point, heading: road.heading, way: way) else { return nil }
        var cells = Set<Int>(), outgoing: [DrivePoint: [Edge]] = [:]
        return Self.walk(from: hit.edge, road: road, meters: meters) { point in
            nearby(point, visited: &cells) { outgoing[$0.a, default: []].append($0) }
            return outgoing[point] ?? []
        }
    }

    static func walk(from start: Edge, road: DriveRoadReading, meters: Double,
                     exits: (DrivePoint) -> [Edge]) -> DriveRoadAhead {
        var edge = start, shape = [start.a, start.b], seen: Set<DrivePoint> = [start.a, start.b]
        var ways: Set<UInt32> = [start.way]
        var length = LocalRouteRefinement.distance(road.point, start.b)
        while length < meters + 200, shape.count < 1000, !edge.circle {
            let options = exits(edge.b).filter { $0.b != edge.a && !$0.circle }
            let choices = options.map { candidate in
                DriveRoadAhead.Exit(turn: DriveRoadReading.headingDifference(edge.heading, candidate.heading),
                                    sameStreet: edge.way == candidate.way,
                                    enteringRamp: !edge.ramp && candidate.ramp)
            }
            let index: Int
            if options.count == 1, choices[0].turn < 120,
               edge.way == options[0].way || (edge.ramp && options[0].ramp) {
                index = 0
            } else if let preferred = DriveRoadAhead.Exit.preferred(in: choices) {
                index = preferred
            } else { break }
            edge = options[index]
            guard seen.insert(edge.b).inserted else { break }
            ways.insert(edge.way)
            shape.append(edge.b)
            length += LocalRouteRefinement.distance(edge.a, edge.b)
        }
        return DriveRoadAhead(shape: shape, roadIDs: [road.id], wayIDs: ways)
    }
}
