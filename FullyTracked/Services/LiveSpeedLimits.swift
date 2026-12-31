import Foundation

/// Download a fixed public map square. Neither the GPS trace nor a route or
/// road identifier is part of the request. A margin covers turns at tile edges.
struct SpeedArea: Hashable, Sendable {
    let x: Int
    let y: Int

    init?(_ point: DrivePoint) {
        guard point.valid else { return nil }
        let mainland = (24...50).contains(point.lat) && (-125 ... -66).contains(point.lon)
        let alaska = (51...72).contains(point.lat) && (point.lon < -129 || point.lon > 172)
        let hawaii = (18...23).contains(point.lat) && (-161 ... -154).contains(point.lon)
        let caribbean = (17.5...18.6).contains(point.lat) && (-67.4 ... -64.5).contains(point.lon)
        guard mainland || alaska || hawaii || caribbean else { return nil }
        x = Int(floor(point.lon * 50))
        y = Int(floor(point.lat * 50))
    }

    enum Feed: String, CaseIterable, Sendable {
        case osm, hpms2025
    }

    func url(_ feed: Feed) -> URL {
        let west = String(max(-180.0, Double(x * 20 - 2) / 1000))
        let east = String(min(180.0, Double(x * 20 + 22) / 1000))
        let south = String(Double(y * 20 - 2) / 1000)
        let north = String(Double(y * 20 + 22) / 1000)
        var parts: URLComponents
        let query: [String: String]
        switch feed {
        case .osm:
            parts = URLComponents(string: "https://services6.arcgis.com/Do88DoK2xjTUCXd1/arcgis/rest/services/OSM_NA_Highways/FeatureServer/0/query")!
            // Include unsigned roads too. Otherwise an adjacent highway can
            // look like the closest road to an unsigned frontage street.
            let classes = ["motorway", "trunk", "primary", "secondary", "tertiary"]
            let roads = classes + classes.map { $0 + "_link" } +
                ["residential", "living_street", "unclassified", "road", "service", "track"]
            query = ["where": "highway IN ('" + roads.joined(separator: "','") + "')",
                     "geometry": [west, south, east, north].joined(separator: ","),
                     "geometryType": "esriGeometryEnvelope", "spatialRel": "esriSpatialRelIntersects",
                     "inSR": "4326", "outSR": "4326", "geometryPrecision": "6", "returnGeometry": "true",
                     "outFields": "osm_id2,highway,maxspeed,access,service,junction,oneway,surface", "f": "json"]
        case .hpms2025:
            parts = URLComponents(string: "https://datahub.transportation.gov/resource/6uzi-vq42.json")!
            let polygon = "\(west) \(south),\(east) \(south),\(east) \(north),\(west) \(north),\(west) \(south)"
            query = ["$select": "stateid,route_id,f_system,speed_limit,line", "$limit": "1001",
                     "$where": "facility_type=2 AND speed_limit IS NOT NULL AND intersects(line, 'POLYGON((\(polygon)))')"]
        }
        parts.queryItems = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
        return parts.url!
    }
}

struct SpeedRoads: Sendable {
    private struct OSM: Decodable {
        struct Feature: Decodable {
            struct Attributes: Decodable {
                let osm_id2: String
                let highway: String
                let maxspeed, access, service, junction, oneway, surface: String?
            }
            struct Geometry: Decodable { let paths: [[[Double]]] }
            let attributes: Attributes
            let geometry: Geometry
        }
        let features: [Feature]
        let exceededTransferLimit: Bool?
    }

    private struct Section: Decodable {
        struct Line: Decodable { let type: String; let coordinates: [[Double]] }
        let stateid, route_id, f_system, speed_limit: String?
        let line: Line?
    }

    struct Road: Equatable, Sendable {
        let id: String
        let kind: DriveRoadKind
        let mph: Int?
        let ramp: Bool
        let direction: Int
        var allowsSection = false
    }
    private struct Segment: Sendable {
        let road: Int
        let a, b: DrivePoint
        let heading: Double
    }
    private var roads: [Road] = []
    private var segments: [Segment] = []

    init(_ data: Data, feed: SpeedArea.Feed) throws {
        let decoder = JSONDecoder()
        switch feed {
        case .osm:
            let result = try decoder.decode(OSM.self, from: data)
            guard result.exceededTransferLimit != true else { throw URLError(.dataLengthExceedsMaximum) }
            for feature in result.features {
                let a = feature.attributes
                let ramp = a.highway.hasSuffix("_link")
                let cls = ramp ? String(a.highway.dropLast(5)) : a.highway
                let dirt = ["dirt", "unpaved", "gravel", "ground", "sand", "earth", "compacted", "mud", "fine_gravel"]
                let kind: DriveRoadKind
                if cls == "track" || dirt.contains(a.surface ?? "") { kind = .dirt }
                else if cls == "service" { kind = .service }
                else if cls == "living_street" { kind = .neighborhood }
                else { kind = .classify(roadClass: cls, unpaved: false, use: "road") }
                let restricted = ["no", "private"].contains(a.access ?? "") || a.junction == "roundabout"
                    || ["parking_aisle", "driveway", "alley", "drive-through"].contains(a.service ?? "")
                let tag = (a.maxspeed ?? "").lowercased().trimmingCharacters(in: .whitespaces)
                let value = tag.hasSuffix("mph") ? Int(String(tag.dropLast(3)).trimmingCharacters(in: .whitespaces)) : nil
                let mph = value.flatMap { !restricted && (5...85).contains($0) ? $0 : nil }
                let direction = a.oneway == "-1" ? -1 : (["yes", "1", "true"].contains(a.oneway ?? "") ? 1 : 0)
                let road = Road(id: a.osm_id2, kind: kind, mph: mph, ramp: ramp, direction: direction,
                                allowsSection: !restricted && !ramp && tag.isEmpty && kind != .service && kind != .dirt)
                for path in feature.geometry.paths { try add(road, points: path) }
            }
        case .hpms2025:
            let result = try decoder.decode([Section].self, from: data)
            guard result.count <= 1000 else { throw URLError(.dataLengthExceedsMaximum) }
            for section in result {
                guard let state = section.stateid, let route = section.route_id, !route.isEmpty,
                      let system = Int(section.f_system ?? ""), (1...7).contains(system),
                      let mph = Int(section.speed_limit ?? ""), (5...85).contains(mph),
                      let line = section.line, line.type == "LineString" else { continue }
                let kind: DriveRoadKind = system == 1 ? .interstate : (system <= 4 ? .highway : .local)
                try add(Road(id: state + "-" + route, kind: kind, mph: mph, ramp: false, direction: 0),
                        points: line.coordinates)
            }
        }
    }

    private mutating func add(_ road: Road, points: [[Double]]) throws {
        let index = roads.count
        roads.append(road)
        var previous: DrivePoint?
        for pair in points {
            guard pair.count >= 2 else { throw URLError(.cannotParseResponse) }
            let point = DrivePoint(lat: pair[1], lon: pair[0])
            guard point.valid else { throw URLError(.cannotParseResponse) }
            if let a = previous, a != point {
                segments.append(Segment(road: index, a: a, b: point, heading: DriveFollowCamera.bearing(from: a, to: point)))
            }
            previous = point
        }
    }

    private func nearest(_ p: DrivePoint, heading: Double) -> Road? {
        let scale = cos(p.lat * .pi / 180)
        var candidate: Road?
        for s in segments {
            guard p.lat >= min(s.a.lat, s.b.lat) - 0.0001, p.lat <= max(s.a.lat, s.b.lat) + 0.0001,
                  p.lon >= min(s.a.lon, s.b.lon) - 0.0003, p.lon <= max(s.a.lon, s.b.lon) + 0.0003 else { continue }
            let angle = DriveRoadReading.headingDifference(s.heading, heading)
            guard min(angle, 180 - angle) <= 25 else { continue }
            let x = (p.lon - s.a.lon) * scale, y = p.lat - s.a.lat
            let dx = (s.b.lon - s.a.lon) * scale, dy = s.b.lat - s.a.lat
            let t = min(1, max(0, (x * dx + y * dy) / (dx * dx + dy * dy)))
            guard hypot(x - t * dx, y - t * dy) * 111_320 <= 8 else { continue }
            let road = roads[s.road]
            if (angle > 90 && road.direction == 1) || (angle < 90 && road.direction == -1) { continue }
            if let candidate, candidate != road { return nil }
            candidate = road
        }
        return candidate
    }

    func match(_ fixes: [LocationFix]) -> Road? {
        guard let fix = fixes.last, (0...15).contains(fix.accuracy), let heading = fix.course,
              (0..<360).contains(heading), let prior = HighwaySpeedLimits.observationStart(fixes: fixes, endingAt: fix) else { return nil }
        let a = DrivePoint(lat: prior.latitude, lon: prior.longitude)
        let b = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let bearing = DriveFollowCamera.bearing(from: a, to: b)
        guard DriveRoadReading.headingDifference(heading, bearing) <= 25,
              let road = nearest(b, heading: heading), nearest(a, heading: bearing) == road else { return nil }
        return road
    }
}

/// Cache the providers' public responses, never GPS fixes or individual matches.
/// The engine reads existing tiles synchronously on this actor. A cache miss
/// starts a separate task, so even a slow server cannot hold up road tracking.
actor LiveSpeedLimits {
    static let shared = LiveSpeedLimits()
    static let preference = "drive.onlineLimits"
    typealias Fetch = @Sendable (URL) async throws -> Data
    private typealias Feed = SpeedArea.Feed
    private let directory: URL
    private let fetch: Fetch
    private let lifetime: TimeInterval = 30 * 86400
    private var memory: [Feed: (area: SpeedArea, date: Date, data: SpeedRoads)] = [:]
    private var pending: [Feed: Task<Void, Never>] = [:]
    private var retry: [Feed: Date] = [:]
    private static let session = URLSession(configuration: .ephemeral)

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("DriveSpeedAreas-v1", isDirectory: true),
         fetch: @escaping Fetch = LiveSpeedLimits.download) {
        self.directory = directory
        self.fetch = fetch
    }

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("FullyTracked/1.0 (iOS offline speed lookup)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 4_000_000 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    func reading(fixes: [LocationFix], road: DriveRoadReading?, online: Bool) -> DriveRoadReading? {
        guard !Task.isCancelled, let fix = fixes.last, (0...15).contains(fix.accuracy),
              let course = fix.course, (0..<360).contains(course), (fix.speed ?? 0) >= 2,
              fixes.count >= 2 else { return road }
        if let road {
            guard road.allowsOnlineLimit, road.limit == nil || road.source?.isEstimate == true,
                  road.sectionRoute == nil, road.timestamp == fix.timestamp else { return road }
        }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        guard let area = SpeedArea(point) else { return road }
        let osm = tile(.osm, area: area, online: online)
        let federal = tile(.hpms2025, area: area, online: online)
        guard let street = osm?.match(fixes) else { return road }
        if let way = road?.wayID, String(way) != street.id { return road }
        if let road, road.wayID == nil, road.kind != street.kind || road.isRamp != street.ramp { return road }

        let source: LimitSource
        let mph: Int
        if let speed = street.mph {
            source = .osm
            mph = speed
        } else if street.allowsSection, let section = federal?.match(fixes),
                  section.kind == street.kind || (street.kind == .neighborhood && section.kind == .local),
                  let speed = section.mph {
            source = .fhwa
            mph = speed
        } else { return road }
        var result = road ?? DriveRoadReading(point: point, timestamp: fix.timestamp, id: "osm-" + street.id,
            kind: street.kind, limit: nil, heading: course, learnable: false, wayID: UInt32(street.id), isRamp: street.ramp)
        result.useSupplement(Double(mph) * 0.44704, source: source)
        return result
    }

    private func tile(_ feed: Feed, area: SpeedArea, online: Bool) -> SpeedRoads? {
        let now = Date()
        let file = directory.appendingPathComponent("\(feed.rawValue)-\(area.x)-\(area.y).json")
        if memory[feed]?.area != area {
            memory[feed] = nil
            if let attributes = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
               let date = attributes.contentModificationDate, (0..<lifetime).contains(now.timeIntervalSince(date)),
               let size = attributes.fileSize, size <= 4_000_000, let bytes = try? Data(contentsOf: file),
               let data = try? SpeedRoads(bytes, feed: feed) {
                memory[feed] = (area, date, data)
            }
        }
        let age = now.timeIntervalSince(memory[feed]?.date ?? .distantPast)
        if online, age >= 86400, pending[feed] == nil, now >= (retry[feed] ?? .distantPast) {
            retry[feed] = now.addingTimeInterval(10)
            pending[feed] = Task {
                defer { if !Task.isCancelled { pending[feed] = nil } }
                do {
                    let bytes = try await fetch(area.url(feed))
                    try Task.checkCancellation()
                    let data = try SpeedRoads(bytes, feed: feed)
                    memory[feed] = (area, Date(), data)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    prune()
                } catch {
                    if !Task.isCancelled { retry[feed] = Date().addingTimeInterval(90) }
                }
            }
        }
        return (0..<lifetime).contains(age) ? memory[feed]?.data : nil
    }

    func cancelDownloads() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        retry.removeAll()
    }

    func clear() {
        cancelDownloads()
        memory.removeAll()
        prune(maxBytes: 0)
    }

    private func prune(maxBytes: Int = 48_000_000) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var entries: [(file: URL, date: Date, size: Int)] = []
        for file in files where file.pathExtension == "json" {
            guard let info = try? file.resourceValues(forKeys: keys) else { continue }
            entries.append((file, info.contentModificationDate ?? .distantPast, info.fileSize ?? 0))
        }
        var total = 0
        for entry in entries.sorted(by: { $0.date > $1.date }) {
            total += entry.size
            if maxBytes == 0 || total > maxBytes || entry.date.timeIntervalSinceNow < -lifetime {
                try? fm.removeItem(at: entry.file)
            }
        }
    }
}
