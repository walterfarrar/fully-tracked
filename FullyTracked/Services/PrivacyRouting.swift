import CoreLocation
import Combine
import Foundation
import MapKit

struct DrivePoint: Hashable, Sendable {
    var lat: Double
    var lon: Double
    var isDragged = false
    var isSteering = false
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var valid: Bool { lat.isFinite && lon.isFinite && abs(lat) <= 90 && abs(lon) <= 180 }
}

struct MappedCamera: Identifiable, Sendable, Equatable {
    var id: String
    var point: DrivePoint
    var brand: String
    var operatorName: String
    var directions: [Double] = []
}

struct CameraLoad: Sendable {
    var points: [MappedCamera]
    var source = "OpenStreetMap / Overpass"
}

struct CameraIndexFreshness {
    let checkedAt: Date
    let savedAt: Date
    let fallback: Bool

    func canReuse(at now: Date) -> Bool {
        // An offline lookup should not delay recovery for a full hour.
        now.timeIntervalSince(checkedAt) < (fallback ? 300 : 3600)
    }
}

private actor CameraSnapshots {
    static let shared = CameraSnapshots()
    private struct CachedIndex { var freshness: CameraIndexFreshness; var points: [MappedCamera] }
    private var cache: [String: CachedIndex] = [:]
    private struct Metadata: Decodable { var version: Int; var count: Int; var build: String; var brands: [String] }
    private struct SavedIndex: Codable { var savedAt: Date; var metadata: Data; var index: Data }

    func cameras(in bounds: CameraBounds, refresh: Bool = false) async throws -> CameraLoad {
        var points: [MappedCamera] = []
        var downloads: [CameraIndexFreshness] = []
        for country in ["us", "ca"] {
            let index: CachedIndex
            if !refresh, let cached = cache[country], cached.freshness.canReuse(at: Date()) {
                index = cached
            } else {
                let base = "https://tiles.dontgetflocked.com/cameras-\(country)-hourly-index"
                var request = URLRequest(url: URL(string: "\(base).json")!)
                if refresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
                request.timeoutInterval = 8
                let folder = try OfflineRoadFiles.directory().appendingPathComponent("Cameras", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let disk = folder.appendingPathComponent("\(country).json")
                do {
                    let (metadataData, metadataResponse) = try await URLSession.shared.data(for: request)
                    guard (metadataResponse as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingFailure("Camera services unavailable.") }
                    let metadata = try JSONDecoder().decode(Metadata.self, from: metadataData)
                    guard metadata.version == 1, metadata.count > 0 else { throw RoutingFailure("Camera index incomplete.") }
                    var components = URLComponents(string: "\(base).bin")!
                    components.queryItems = [URLQueryItem(name: "build", value: metadata.build)]
                    request.url = components.url!
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingFailure("Camera services unavailable.") }
                    let all = try PrivacyRouting.decodeCameraIndex(data, count: metadata.count, brands: metadata.brands, country: country)
                    let saved = SavedIndex(savedAt: Date(), metadata: metadataData, index: data)
                    try JSONEncoder().encode(saved).write(to: disk, options: .atomic)
                    index = CachedIndex(freshness: CameraIndexFreshness(checkedAt: saved.savedAt, savedAt: saved.savedAt, fallback: false), points: all)
                } catch {
                    try Task.checkCancellation()
                    guard let previous = try? JSONDecoder().decode(SavedIndex.self, from: Data(contentsOf: disk)) else {
                        throw RoutingFailure("Connect to the internet once to download camera data before using camera avoidance offline.")
                    }
                    let metadata = try JSONDecoder().decode(Metadata.self, from: previous.metadata)
                    guard metadata.version == 1 else { throw RoutingFailure("Saved camera data is incompatible. Connect to refresh it.") }
                    let all = try PrivacyRouting.decodeCameraIndex(previous.index, count: metadata.count, brands: metadata.brands, country: country)
                    index = CachedIndex(freshness: CameraIndexFreshness(checkedAt: Date(), savedAt: previous.savedAt, fallback: true), points: all)
                }
                cache[country] = index
            }
            downloads.append(index.freshness)
            points += index.points.filter { bounds.contains($0.point) }
        }
        let oldest = downloads.map(\.savedAt).min() ?? Date()
        let status = downloads.contains(where: \.fallback) ? "Refresh failed · Using data saved" : "Downloaded"
        return CameraLoad(points: points, source: "FlockHopper US/Canada · \(status) \(oldest.formatted(date: .abbreviated, time: .shortened))")
    }
}

struct DriveRoute: Identifiable {
    let id = UUID()
    let shape: [DrivePoint]
    var legs: [[DrivePoint]]
    var instructions: [String]
    var miles: Double
    var seconds: Double
    var roadWarning: Bool
    var usesTolls = false
    var usesUnpaved = false
    var cameraEncounters = 0
    var cameraCoverageUnknown = false
    var usesReasonableAvoidance = false
    var cameraPenaltyMiles = 0.0
    var fallbackWarnings: [String] = []
    var maneuvers: [DriveManeuver] = []
    var roads: [DriveRoadSpan] = []
    var roadMetadataStatus = ""
    var cameraStrategy: DriveCameraStrategy?
    var isFallback: Bool { !fallbackWarnings.isEmpty }
    var fallbackSummary: String { "Best available route: " + fallbackWarnings.joined(separator: "; ") + "." }
    var cameraAdjustedMiles: Double { miles + Double(cameraEncounters) * cameraPenaltyMiles }
    var cameraTradeoffSummary: String {
        if cameraCoverageUnknown { return "Camera penalty cannot be verified: camera data unavailable." }
        let penalty = Double(cameraEncounters) * cameraPenaltyMiles
        return "\(cameraEncounters) mapped camera\(cameraEncounters == 1 ? "" : "s") · "
            + String(format: "%.1f mi score (%.1f mi driving + %.1f mi camera penalty).", cameraAdjustedMiles, miles, penalty)
    }
}

struct DriveOptions: Equatable {
    var avoidCameras = true
    var avoidTolls = true
    var avoidDirt = true
    var reasonableCameraAvoidance = false
    var cameraPenaltyMiles = 1.0
    // Internal fallback searches retain the distance objective even when a
    // particular query permits camera roads to discover mixed-exposure routes.
    var distanceCosting = false
    var usesReasonableAvoidance: Bool { avoidCameras && reasonableCameraAvoidance }
    var usesDistanceCosting: Bool { usesReasonableAvoidance || distanceCosting }
    static func boundedCameraPenalty(_ miles: Double) -> Double { miles.isFinite ? max(0, min(20, miles)) : 1 }
}

enum DriveCameraStrategy: String, CaseIterable, Identifiable {
    case minimum, reasonable, unrestricted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .minimum: "Fewest cameras"
        case .reasonable: "Be reasonable"
        case .unrestricted: "Ignore cameras"
        }
    }
    func options(from base: DriveOptions) -> DriveOptions {
        var value = base
        value.avoidCameras = self != .unrestricted
        value.reasonableCameraAvoidance = self == .reasonable
        return value
    }
}

struct CameraBounds: Equatable {
    var south: Double
    var west: Double
    var north: Double
    var east: Double

    init(points: [DrivePoint], padding: Double, limitQuerySize: Bool = true) throws {
        guard let first = points.first, points.allSatisfy(\.valid) else { throw RoutingFailure("Choose valid route points.") }
        let latPadding = padding / 111_320
        let lonPadding = latPadding / max(0.05, cos(first.lat * .pi / 180))
        south = max(-90, points.map(\.lat).min()! - latPadding)
        north = min(90, points.map(\.lat).max()! + latPadding)
        west = max(-180, points.map(\.lon).min()! - lonPadding)
        east = min(180, points.map(\.lon).max()! + lonPadding)
        guard !limitQuerySize || (north - south <= 1.5 && east - west <= 3) else {
            throw RoutingFailure("Plan a shorter trip. Camera-aware routing supports local trips (about 100 miles).")
        }
    }

    var query: String {
        let area = "\(south),\(west),\(north),\(east)"
        return "[out:json][timeout:25];(nwr[\"man_made\"=\"surveillance\"][\"surveillance:type\"~\"^(ALPR|ANPR)$\",i](\(area));nwr[\"man_made\"=\"surveillance\"][\"surveillance:brand\"~\"flock\",i](\(area));nwr[\"man_made\"=\"surveillance\"][\"brand\"~\"flock\",i](\(area)););out center tags;"
    }

    var ring: [[Double]] { [[west, south], [east, south], [east, north], [west, north], [west, south]] }
    func contains(_ p: DrivePoint) -> Bool { p.lat >= south && p.lat <= north && p.lon >= west && p.lon <= east }

    func intersects(_ a: DrivePoint, _ b: DrivePoint) -> Bool {
        var low = 0.0, high = 1.0
        for (origin, delta, lower, upper) in [(a.lon, b.lon - a.lon, west, east), (a.lat, b.lat - a.lat, south, north)] {
            if delta == 0 {
                if origin < lower || origin > upper { return false }
            } else {
                let x = (lower - origin) / delta, y = (upper - origin) / delta
                low = max(low, min(x, y)); high = min(high, max(x, y))
                if low > high { return false }
            }
        }
        return true
    }
}

struct RoutingFailure: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum PrivacyRouting {
    static let metersPerMile = 1609.344
    static let cameraBuffer = CameraAvoidanceZone.radius
    static let anchorSnapDistance = 30.0
    // radius=0 keeps the closest road candidate; increasing the search cutoff
    // permits off-road finger positions without admitting every road nearby.
    // Match the local engine's normal location-search limit.
    static let draggedRoadSearchDistance = 35_000.0
    static let anchorFailure = "No drivable road route reaches this stop in the downloaded map. Move the point or select a larger road region."

    static func reachesAnchors(_ route: DriveRoute, points: [DrivePoint]) -> Bool {
        guard points.count >= 2 else { return false }
        let anchors = points.indices.filter { points[$0].isDragged || ($0 > 0 && $0 < points.count - 1) }
        guard !anchors.isEmpty else { return true }
        guard route.legs.count == points.count - 1 else { return false }
        for index in anchors {
            let target = CLLocation(latitude: points[index].lat, longitude: points[index].lon)
            let boundaries = (index > 0 ? [route.legs[index - 1].last] : []) + (index < points.count - 1 ? [route.legs[index].first] : [])
            let tolerance = points[index].isDragged ? draggedRoadSearchDistance : anchorSnapDistance
            for boundary in boundaries {
                guard let boundary, boundary.valid,
                      target.distance(from: CLLocation(latitude: boundary.lat, longitude: boundary.lon)) <= tolerance + 0.5 else { return false }
            }
            // Both adjoining legs must meet at the same snapped stop, even
            // when the finger was well away from its nearest drivable road.
            if boundaries.count == 2, let incoming = boundaries[0], let outgoing = boundaries[1] {
                guard CLLocation(latitude: incoming.lat, longitude: incoming.lon).distance(from:
                    CLLocation(latitude: outgoing.lat, longitude: outgoing.lon)) <= 5 else { return false }
            }
        }
        return true
    }

    static func snappedPoints(for route: DriveRoute, requested: [DrivePoint]) -> [DrivePoint]? {
        guard reachesAnchors(route, points: requested) else { return nil }
        var points = requested
        for index in points.indices where points[index].isDragged {
            let boundary = index == 0 ? route.legs.first?.first : route.legs[index - 1].last
            guard var boundary else { return nil }
            boundary.isDragged = true
            points[index] = boundary
        }
        return points
    }

    static func decodeCameraIndex(_ data: Data, count: Int, brands: [String], country: String) throws -> [MappedCamera] {
        let bytes = [UInt8](data)
        func uint32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        guard bytes.count >= 16, String(bytes: bytes.prefix(4), encoding: .ascii) == "FHIX",
              uint32(4) == 1, count >= 0, count <= 1_000_000,
              Int(uint32(8)) == count, bytes.count == 16 + count * 9 else { throw RoutingFailure("Camera index incomplete. Please retry.") }
        return try (0..<count).map { index in
            let lat = Double(Int32(bitPattern: uint32(16 + index * 4))) / 1e6
            let lon = Double(Int32(bitPattern: uint32(16 + count * 4 + index * 4))) / 1e6
            let brandID = Int(bytes[16 + count * 8 + index]), point = DrivePoint(lat: lat, lon: lon)
            guard point.valid, brands.indices.contains(brandID) else { throw RoutingFailure("Invalid camera index. Please retry.") }
            return MappedCamera(id: "index:\(country):\(index):\(lat):\(lon)", point: point,
                brand: brandID == 0 ? "ALPR (brand unknown)" : brands[brandID], operatorName: "")
        }
    }

    private struct Overpass: Decodable {
        var remark: String?
        var elements: [Element]
        struct Element: Decodable {
            var type: String
            var id: Int64
            var lat: Double?
            var lon: Double?
            var center: Center?
            var tags: [String: String]?
        }
        struct Center: Decodable { var lat: Double; var lon: Double }
    }

    static func cameras(in bounds: CameraBounds, refresh: Bool = false) async throws -> CameraLoad {
        if bounds.west >= -180, bounds.east <= -50, bounds.south >= 15, bounds.north <= 84 {
            return try await CameraSnapshots.shared.cameras(in: bounds, refresh: refresh)
        }
        var request = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "data", value: bounds.query)]
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let data: Data
        do {
            let response = try await URLSession.shared.data(for: request)
            guard (response.1 as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingFailure("Camera service unavailable. Please retry.") }
            data = response.0
        } catch {
            try Task.checkCancellation()
            guard bounds.west >= -180, bounds.east <= -50, bounds.south >= 15, bounds.north <= 84 else { throw error }
            return try await CameraSnapshots.shared.cameras(in: bounds)
        }
        let result = try JSONDecoder().decode(Overpass.self, from: data)
        guard result.remark == nil else { throw RoutingFailure("Camera data was incomplete. Please retry.") }
        var seen = Set<String>()
        let points: [MappedCamera] = result.elements.compactMap { element in
            guard let lat = element.lat ?? element.center?.lat, let lon = element.lon ?? element.center?.lon else { return nil }
            let point = DrivePoint(lat: lat, lon: lon), id = "\(element.type)/\(element.id)"
            guard point.valid, seen.insert(id).inserted else { return nil }
            return MappedCamera(id: id, point: point,
                brand: element.tags?["surveillance:brand"] ?? element.tags?["brand"] ?? "ALPR (brand unknown)",
                operatorName: element.tags?["operator"] ?? "")
        }
        return CameraLoad(points: points)
    }

    static func prepareOfflineCameras() async throws {
        _ = try await CameraSnapshots.shared.cameras(in: CameraBounds(points: [DrivePoint(lat: 40, lon: -90)], padding: 0))
    }

    static func payload(points: [DrivePoint], options: DriveOptions, cameras: [MappedCamera], roadPoints: [DrivePoint] = [],
                        roadCosts: [RouteFallbackPlanner.RoadCost] = []) throws -> [String: Any] {
        guard points.count >= 2, points.count <= 12, points.allSatisfy(\.valid) else { throw RoutingFailure("Choose 2–12 route points.") }
        let rings: [[[Double]]]
        if options.avoidCameras { rings = cameras.flatMap { CameraAvoidanceZone(camera: $0).rings } }
        else { rings = [] }
        let locations: [[String: Any]] = points.enumerated().map { index, point in
            // Automatic detours must continue through the selected side road.
            // A normal break can turn around and drive back past the camera.
            let type = point.isSteering ? "break_through" : "break"
            var location: [String: Any] = ["lat": point.lat, "lon": point.lon, "type": type]
            if point.isDragged || point.isSteering || (index > 0 && index < points.count - 1) {
                location["search_cutoff"] = point.isDragged ? draggedRoadSearchDistance : anchorSnapDistance
                location["radius"] = 0
                location["node_snap_tolerance"] = 0
            }
            return location
        }
        let excludedRoads: [[String: Any]] = options.avoidCameras ? roadPoints.map {
            ["lat": $0.lat, "lon": $0.lon, "radius": 0, "search_cutoff": 10, "minimum_reachability": 0]
        } : []
        var body: [String: Any] = ["locations": locations, "exclude_locations": excludedRoads,
                                   "costing": "auto", "units": "miles", "language": "en-US", "alternates": points.count == 2 ? 2 : 0,
                                   "costing_options": ["auto": ["exclude_tolls": options.avoidTolls, "exclude_unpaved": options.avoidDirt]],
                                   "exclude_polygons": rings]
        if options.usesDistanceCosting {
            var costing: [String: Any] = ["exclude_tolls": options.avoidTolls, "exclude_unpaved": options.avoidDirt]
            // use_distance keeps linear camera costs active; shortest ignores
            // those factors in the pinned local engine.
            costing["use_distance"] = 1.0
            body["costing_options"] = ["auto": costing]
        }
        if options.avoidCameras, !roadCosts.isEmpty {
            body["linear_cost_factors"] = roadCosts.map { feature -> [String: Any] in
                ["type": "Feature", "properties": ["factor": feature.factor],
                 "geometry": ["type": "LineString", "coordinates": [[feature.start.lon, feature.start.lat], [feature.end.lon, feature.end.lat]]]]
            }
        }
        return body
    }

    static func tracePayload(legs: [[DrivePoint]], options: DriveOptions) throws -> [String: Any] {
        var samples: [[String: Any]] = []
        var previous: DrivePoint?
        for leg in legs {
            guard leg.count >= 2, let first = leg.first, leg.allSatisfy(\.valid),
                  previous.map({ LocalRouteRefinement.distance($0, first) <= 5 }) ?? true
            else { throw RoutingFailure("Could not reconnect the detour to the trip.") }
            for (index, point) in leg.enumerated() {
                let boundary = index == 0 || index == leg.count - 1
                // The previous leg already records the shared stop.
                if index == 0 && previous != nil { continue }
                if previous == point, !boundary { continue }
                samples.append(["lat": point.lat, "lon": point.lon, "type": boundary ? "break" : "via"])
                previous = point
            }
        }
        return ["shape": samples, "shape_match": "map_snap", "costing": "auto", "units": "miles", "language": "en-US",
                "trace_options": ["search_radius": 12, "gps_accuracy": 3, "interpolation_distance": 12],
                "costing_options": ["auto": ["exclude_tolls": options.avoidTolls, "exclude_unpaved": options.avoidDirt]]]
    }

    static func plan(points: [DrivePoint], options: DriveOptions) async throws -> (routes: [DriveRoute], cameras: [MappedCamera], source: String) {
        // Validate a downloaded region before performing any data download.
        let (region, _) = try OfflineRoadFiles.active()
        guard points.allSatisfy(region.contains) else { throw RoutingFailure("Select a downloaded road region covering all route points.") }
        var result = try await RouteFallbackPlanner.search(points: points, requested: options, loadCameras: { box in
            try await cameras(in: box)
        }, loadDirections: { cameras in
            try await CameraAimTiles.shared.enrich(cameras)
        }, requestRoutes: { points, applied, blocked in
            let body = try payload(points: points, options: applied, cameras: blocked.cameras, roadPoints: blocked.roads, roadCosts: blocked.roadCosts)
            let data = try await OnDeviceRouter.shared.route(payload: body, points: points)
            return try decodeRoutes(data, options: options)
        }, matchTrace: { legs, applied in
            let body = try tracePayload(legs: legs, options: applied)
            let response = try await OnDeviceRouter.shared.route(payload: body, points: legs.flatMap { $0 }, matchingTrace: true)
            guard let route = try decodeRoutes(response, options: options).first else {
                throw RoutingFailure("Could not reconnect the detour to the trip.")
            }
            return route
        })
        // Enrich only the retained alternatives, after the avoidance search.
        // A metadata failure must not discard an otherwise usable route.
        for index in result.routes.indices {
            try Task.checkCancellation()
            let metadata = await DriveRoadMetadata.load(for: result.routes[index])
            result.routes[index].roads = metadata.spans
            result.routes[index].roadMetadataStatus = metadata.status
        }
        return result
    }

    static func decodeRoutes(_ data: Data, options: DriveOptions) throws -> [DriveRoute] {
        let result = try JSONDecoder().decode(RouteResponse.self, from: data)
        return try ([result.trip] + (result.alternates ?? []).map(\.trip)).map { try $0.route(options: options) }
    }

    static func decodePolyline(_ encoded: String) throws -> [DrivePoint] {
        let bytes = Array(encoded.utf8)
        var index = 0, lat = 0, lon = 0, points: [DrivePoint] = []
        func component() throws -> Int {
            var result = 0, shift = 0, byte = 0
            repeat {
                guard index < bytes.count, bytes[index] >= 63, bytes[index] <= 126, shift <= 30 else { throw RoutingFailure("Invalid route geometry.") }
                byte = Int(bytes[index]) - 63; index += 1
                result |= (byte & 31) << shift; shift += 5
            } while byte >= 32
            return result & 1 != 0 ? ~(result >> 1) : result >> 1
        }
        while index < bytes.count {
            lat += try component(); lon += try component()
            let point = DrivePoint(lat: Double(lat) / 1e6, lon: Double(lon) / 1e6)
            guard point.valid else { throw RoutingFailure("Invalid route geometry.") }
            points.append(point)
        }
        guard points.count >= 2 else { throw RoutingFailure("Invalid route geometry.") }
        return points
    }

    private struct RouteResponse: Decodable {
        var trip: Trip
        var alternates: [Alternate]?
        struct Alternate: Decodable { var trip: Trip }
        struct Trip: Decodable {
            var status: Int
            var summary: Summary
            var legs: [Leg]
            struct Summary: Decodable { var length: Double; var time: Double; var has_toll: Bool? }
            struct Leg: Decodable {
                var shape: String
                var maneuvers: [Maneuver]
            }
            struct Maneuver: Decodable {
                var instruction: String; var toll: Bool?; var unpaved: Bool?; var rough: Bool?
                var begin_shape_index: Int?
                var verbal_pre_transition_instruction: String?
            }
            func route(options: DriveOptions) throws -> DriveRoute {
                guard status == 0, !legs.isEmpty else { throw RoutingFailure("No route found with these settings.") }
                let shapes = try legs.map { try PrivacyRouting.decodePolyline($0.shape) }
                let toll = summary.has_toll == true || legs.contains { $0.maneuvers.contains { $0.toll == true } }
                let unpaved = legs.contains { $0.maneuvers.contains { $0.unpaved == true || $0.rough == true } }
                var offset = 0.0
                var maneuvers: [DriveManeuver] = []
                for (leg, shape) in zip(legs, shapes) {
                    let distances = DriveGeometry.distances(shape)
                    for maneuver in leg.maneuvers {
                        guard let index = maneuver.begin_shape_index, distances.indices.contains(index) else { continue }
                        maneuvers.append(DriveManeuver(instruction: maneuver.instruction,
                            spoken: maneuver.verbal_pre_transition_instruction ?? maneuver.instruction,
                            distance: offset + distances[index]))
                    }
                    offset += distances.last ?? 0
                }
                return DriveRoute(shape: shapes.flatMap { $0 }, legs: shapes,
                    instructions: legs.flatMap { $0.maneuvers.map(\.instruction) }, miles: summary.length, seconds: summary.time,
                    roadWarning: (options.avoidTolls && toll) || (options.avoidDirt && unpaved), usesTolls: toll, usesUnpaved: unpaved,
                    maneuvers: maneuvers)
            }
        }
    }
}

@MainActor
final class PrivacyMapModel: ObservableObject {
    typealias RoutePlan = (routes: [DriveRoute], cameras: [MappedCamera], source: String)

    @Published var cameras: [MappedCamera] = []
    @Published var routes: [DriveRoute] = []
    @Published var selected = 0
    @Published var cameraStatus = "Allow location to find nearby cameras."
    @Published var routeStatus = ""
    @Published var busy = false
    @Published var isDraggingRoute = false
    @Published private(set) var preserveRouteViewport = false
    @Published private(set) var dragPreviewRoute: DriveRoute?
    @Published var from = "Current location"
    @Published var to = ""
    @Published private(set) var fromPlace: RoutePlace?
    @Published private(set) var toPlace: RoutePlace?
    @Published var options = DriveOptions()
    @Published var showCameras = true
    @Published var showCameraAim = true
    @Published private(set) var cameraAimCones: [CameraAimCone] = []
    @Published private(set) var cameraAimStatus = "Cones show approximate mapped aim. Actual visibility varies."
    @Published var radiusMiles = 5
    @Published var monitorCameras = false
    @Published private(set) var routeChoiceErrors: [DriveCameraStrategy: String] = [:]
    var points: [DrivePoint] = []
    private var cameraTask: Task<Void, Never>?
    private var cameraLoading = false
    private var cameraToken = UUID()
    private var routeTask: Task<Void, Never>?
    private struct DragPreview { var points: [DrivePoint]; var options: DriveOptions }
    private var pendingPreview: DragPreview?
    private var previewTask: Task<Void, Never>?
    private var previewToken = UUID()
    private var cameraAimTask: Task<Void, Never>?
    private var cameraAimKey = ""
    private var cameraAimAt = Date.distantPast
    private var cameraAimRegion: MKCoordinateRegion?
    private var nearbyKey = ""
    private var nearbyAt = Date.distantPast
    private var nearbyRetryAfter = Date.distantPast
    private var nearbyCenter: DrivePoint?
    private var nearbyCameras: [MappedCamera] = []
    private var nearbySelection: (origin: CLLocation, margin: Double)?
    private var nearbyRadius = 0
    private var nearbySource = "OpenStreetMap / Overpass"
    private let planRoute: ([DrivePoint], DriveOptions) async throws -> RoutePlan
    private let loadCameras: (CameraBounds, Bool) async throws -> CameraLoad
    private let recentPlaces: RouteRecentPlaces
    private let preferences: UserDefaults
    private var compareCameraModes = false
    private var preferredCameraStrategy = DriveCameraStrategy.minimum
    static let reasonableKey = "route.reasonableCameraAvoidance.v1"
    static let penaltyKey = "route.cameraPenaltyMiles.v1"
    var activeRoute: DriveRoute? { routes.indices.contains(selected) ? routes[selected] : nil }
    var activeOptions: DriveOptions { activeRoute?.cameraStrategy?.options(from: options) ?? options }

    init(recentPlaces: RouteRecentPlaces? = nil, preferences: UserDefaults = .standard,
         loadCameras: @escaping (CameraBounds, Bool) async throws -> CameraLoad = { try await PrivacyRouting.cameras(in: $0, refresh: $1) },
         planRoute: @escaping ([DrivePoint], DriveOptions) async throws -> RoutePlan = { points, options in
        try await PrivacyRouting.plan(points: points, options: options)
    }) {
        self.planRoute = planRoute
        self.loadCameras = loadCameras
        self.recentPlaces = recentPlaces ?? .shared
        self.preferences = preferences
        options.reasonableCameraAvoidance = preferences.bool(forKey: Self.reasonableKey)
        if preferences.object(forKey: Self.penaltyKey) != nil {
            options.cameraPenaltyMiles = DriveOptions.boundedCameraPenalty(preferences.double(forKey: Self.penaltyKey))
        }
    }

    // TextField can write its current value again when focus changes or a sheet
    // closes. Only a real edit should cancel a request or remove its result.
    func editFrom(_ value: String) {
        guard value != from else { return }
        from = value
        fromPlace = nil
        invalidate(clearPoints: true)
    }

    func editTo(_ value: String) {
        guard value != to else { return }
        to = value
        toPlace = nil
        invalidate(clearPoints: true)
    }

    func editOptions(_ value: DriveOptions) {
        var value = value
        value.cameraPenaltyMiles = DriveOptions.boundedCameraPenalty(value.cameraPenaltyMiles)
        guard value != options else { return }
        options = value
        preferences.set(value.reasonableCameraAvoidance, forKey: Self.reasonableKey)
        preferences.set(value.cameraPenaltyMiles, forKey: Self.penaltyKey)
        invalidate()
    }

    func chooseFrom(_ place: RoutePlace) {
        guard place.point.valid else { return }
        recentPlaces.record(place)
        guard fromPlace != place else { return }
        from = place.title; fromPlace = place
        invalidate(clearPoints: true)
    }

    func chooseTo(_ place: RoutePlace) {
        guard place.point.valid else { return }
        recentPlaces.record(place)
        guard toPlace != place else { return }
        to = place.title; toPlace = place
        invalidate(clearPoints: true)
    }

    func updateCameraAim(in region: MKCoordinateRegion, refresh: Bool = false) {
        cameraAimRegion = region
        guard (showCameras && showCameraAim) || monitorCameras else {
            cameraAimTask?.cancel(); cameraAimKey = ""
            if !cameraAimCones.isEmpty { cameraAimCones = [] }
            return
        }
        // At wider zoom these small geographic cones are not legible. Fetch
        // direction details only for a bounded, street-level view.
        guard region.span.latitudeDelta <= 0.2, region.span.longitudeDelta <= 0.3 else {
            cameraAimTask?.cancel(); cameraAimKey = ""
            if !cameraAimCones.isEmpty { cameraAimCones = [] }
            let message = "Zoom in to see mapped camera aim."
            if cameraAimStatus != message { cameraAimStatus = message }
            return
        }
        let key = CameraAimTiles.coverageKey(in: region)
        guard refresh || key != cameraAimKey || Date().timeIntervalSince(cameraAimAt) >= 3600 else { return }
        cameraAimKey = key; cameraAimAt = Date(); cameraAimTask?.cancel()
        cameraAimTask = Task {
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                let corners = [
                    DrivePoint(lat: region.center.latitude - region.span.latitudeDelta / 2, lon: region.center.longitude - region.span.longitudeDelta / 2),
                    DrivePoint(lat: region.center.latitude + region.span.latitudeDelta / 2, lon: region.center.longitude + region.span.longitudeDelta / 2),
                ]
                let bounds = try CameraBounds(points: corners, padding: 0)
                let aims = try await CameraAimTiles.shared.load(bounds: bounds, refresh: refresh)
                try Task.checkCancellation()
                cameras = CameraAimTiles.applying(aims: aims, to: cameras)
                nearbyCameras = CameraAimTiles.applying(aims: aims, to: nearbyCameras)
                cameraAimCones = aims.flatMap(CameraAimCone.make)
                cameraAimStatus = "Cones show approximate mapped aim. Actual visibility varies."
            } catch {
                guard !Task.isCancelled else { return }
                cameraAimCones = []; cameraAimKey = ""
                cameraAimStatus = "Camera aim details unavailable. Camera locations and routing still work."
            }
        }
    }

    private func selectNearby(from origin: CLLocation, radius: Double) {
        // Until we've moved as far as the closest camera to the radius
        // boundary, no camera can have entered or left the selection.
        if let nearbySelection, origin.distance(from: nearbySelection.origin) < nearbySelection.margin { return }
        var margin = Double.infinity
        let selected = nearbyCameras.filter { camera in
            let distance = origin.distance(from: CLLocation(latitude: camera.point.lat, longitude: camera.point.lon))
            margin = min(margin, abs(distance - radius))
            return distance <= radius
        }
        nearbySelection = (origin, margin)
        if cameras != selected { cameras = selected }
        let status = "\(selected.count) mapped ALPR cameras within \(nearbyRadius) miles · \(nearbySource)"
        if cameraStatus != status { cameraStatus = status }
    }

    func nearby(_ point: DrivePoint?, force: Bool = false, now: Date = Date()) {
        if force, let cameraAimRegion { updateCameraAim(in: cameraAimRegion, refresh: true) }
        guard showCameras || monitorCameras else {
            if cameraLoading { cameraTask?.cancel(); cameraToken = UUID(); cameraLoading = false }
            nearbySelection = nil
            if !cameras.isEmpty { cameras = [] }
            if cameraStatus != "Cameras hidden" { cameraStatus = "Cameras hidden" }
            return
        }
        guard let point else { cameraStatus = "Allow location to find nearby cameras."; return }
        guard force || !cameraLoading else { return }
        guard force || now >= nearbyRetryAfter else { return }
        let requestedRadius = radiusMiles
        let radius = Double(requestedRadius) * PrivacyRouting.metersPerMile
        let origin = CLLocation(latitude: point.lat, longitude: point.lon)
        if !force, let nearbyCenter, nearbyRadius == radiusMiles, now.timeIntervalSince(nearbyAt) < 600,
           origin.distance(from: CLLocation(latitude: nearbyCenter.lat, longitude: nearbyCenter.lon)) < radius * 0.2 {
            selectNearby(from: origin, radius: radius)
            return
        }
        let key = "\((point.lat * 1000).rounded()),\((point.lon * 1000).rounded()),\(radiusMiles)"
        guard force || key != nearbyKey || now.timeIntervalSince(nearbyAt) >= 600 else { return }
        nearbyKey = key
        cameraTask?.cancel()
        cameraLoading = true
        let token = UUID(); cameraToken = token
        cameraTask = Task {
            defer { if cameraToken == token { cameraLoading = false } }
            cameraStatus = "Loading mapped cameras…"
            do {
                let result = try await loadCameras(CameraBounds(points: [point], padding: radius * 1.25), force)
                try Task.checkCancellation()
                nearbyCameras = result.points; nearbyCenter = point; nearbyRadius = requestedRadius; nearbyAt = now; nearbySource = result.source
                nearbyRetryAfter = .distantPast
                nearbySelection = nil
                selectNearby(from: origin, radius: radius)
                if let cameraAimRegion {
                    // Reapply directions to the new index using cached tiles.
                    cameraAimKey = ""
                    updateCameraAim(in: cameraAimRegion, refresh: force)
                }
            } catch {
                guard !Task.isCancelled else { return }
                nearbyKey = ""; nearbyRetryAfter = now.addingTimeInterval(30)
                cameraStatus = error.localizedDescription + (cameras.isEmpty ? "" : " Using previously loaded cameras.")
            }
        }
    }

    func invalidate(clearPoints: Bool = false) {
        endRouteDrag()
        routeTask?.cancel(); routes = []; routeChoiceErrors = [:]; busy = false
        if clearPoints { points = [] }
        routeStatus = "Route changed. Tap Find route to calculate."
    }

    func find(current: DrivePoint?, compareCameraModes: Bool = false) {
        self.compareCameraModes = compareCameraModes
        preserveRouteViewport = false
        let previousStart = points.first, previousEnd = points.last
        let viaPoints = Array(points.dropFirst().dropLast())
        invalidate(clearPoints: true)
        let startText = from, endText = to
        let startPlace = fromPlace, endPlace = toPlace
        busy = true; routeStatus = "Looking up places…"
        routeTask = Task {
            do {
                var start = try await resolve(startText, current: current, place: startPlace)
                var end = try await resolve(endText, current: current, place: endPlace)
                if let previousStart, previousStart.lat == start.lat, previousStart.lon == start.lon { start.isDragged = previousStart.isDragged }
                if let previousEnd, previousEnd.lat == end.lat, previousEnd.lon == end.lon { end.isDragged = previousEnd.isDragged }
                try Task.checkCancellation()
                points = [start] + viaPoints + [end]
                try await calculate()
            } catch { if !Task.isCancelled { routeStatus = error.localizedDescription; busy = false } }
        }
    }

    func reverse(current: DrivePoint?, compareCameraModes: Bool? = nil) {
        if let compareCameraModes { self.compareCameraModes = compareCameraModes }
        preserveRouteViewport = false
        (from, to) = (to, from)
        (fromPlace, toPlace) = (toPlace, fromPlace)
        guard points.count >= 2 else { find(current: current, compareCameraModes: self.compareCameraModes); return }
        points.reverse(); updatePointLabels(); recalculate()
    }

    func moveHandle(leg: Int?, pointIndex: Int?, to coordinate: CLLocationCoordinate2D) {
        let point = DrivePoint(lat: coordinate.latitude, lon: coordinate.longitude, isDragged: true)
        guard let edited = editedPoints(leg: leg, pointIndex: pointIndex, point: point) else {
            if leg != nil, points.count >= 12 { routeStatus = "At most 12 route points are supported. Remove a via point before adding another." }
            return
        }
        endRouteDrag(); points = edited
        preserveRouteViewport = true
        updatePointLabels(); recalculate()
    }

    private func editedPoints(leg: Int?, pointIndex: Int?, point: DrivePoint) -> [DrivePoint]? {
        guard point.valid, points.count >= 2 else { return nil }
        var edited = points
        if let leg {
            guard leg >= 0, leg < points.count - 1, points.count < 12 else { return nil }
            edited.insert(point, at: leg + 1)
        }
        else if let pointIndex, points.indices.contains(pointIndex) { edited[pointIndex] = point }
        else { return nil }
        return edited
    }

    func beginRouteDrag() {
        guard !isDraggingRoute else { return }
        routeTask?.cancel(); busy = false
        isDraggingRoute = true; preserveRouteViewport = true
        routeStatus = "Drag to preview the route. Release to set the point."
    }

    func endRouteDrag() {
        previewToken = UUID(); pendingPreview = nil
        previewTask?.cancel(); previewTask = nil
        dragPreviewRoute = nil; isDraggingRoute = false
    }

    func previewHandle(leg: Int?, pointIndex: Int?, to coordinate: CLLocationCoordinate2D) {
        let point = DrivePoint(lat: coordinate.latitude, lon: coordinate.longitude, isDragged: true)
        guard isDraggingRoute, let edited = editedPoints(leg: leg, pointIndex: pointIndex, point: point) else { return }
        pendingPreview = DragPreview(points: edited, options: activeOptions)
        guard previewTask == nil else { return }
        let token = previewToken
        previewTask = Task {
            defer { if previewToken == token { previewTask = nil } }
            while !Task.isCancelled, isDraggingRoute, pendingPreview != nil {
                do {
                    // Coalesce pointer changes without repeatedly canceling a
                    // calculation that is already running on the local engine.
                    try await Task.sleep(nanoseconds: 250_000_000)
                    guard let request = pendingPreview else { return }
                    pendingPreview = nil
                    let result = try await planRoute(request.points, request.options)
                    try Task.checkCancellation()
                    guard isDraggingRoute, previewToken == token else { return }
                    if let preview = result.routes.first(where: { PrivacyRouting.reachesAnchors($0, points: request.points) }) {
                        dragPreviewRoute = preview
                        let summary = preview.usesReasonableAvoidance ? preview.cameraTradeoffSummary : "Route preview."
                        routeStatus = (preview.isFallback ? preview.fallbackSummary + " " : "") + summary + " Release to set the point."
                    } else { routeStatus = PrivacyRouting.anchorFailure }
                } catch {
                    guard !Task.isCancelled, previewToken == token else { return }
                    routeStatus = error.localizedDescription
                }
            }
        }
    }

    func removeViaPoint(at index: Int) {
        guard index > 0, index < points.count - 1 else { return }
        points.remove(at: index); preserveRouteViewport = true
        updatePointLabels(); recalculate()
    }

    func selectRoute(_ index: Int) {
        guard routes.indices.contains(index) else { return }
        preserveRouteViewport = false; selected = index
        if let strategy = activeRoute?.cameraStrategy { preferredCameraStrategy = strategy }
        if let snapped = PrivacyRouting.snappedPoints(for: routes[index], requested: points), snapped != points {
            points = snapped; updatePointLabels()
        }
        updateRouteStatus()
    }

    private func updateRouteStatus() {
        guard let route = activeRoute else { return }
        if route.usesReasonableAvoidance {
            routeStatus = (route.isFallback ? route.fallbackSummary + " " : "") + "Be reasonable: " + route.cameraTradeoffSummary
        } else if route.isFallback { routeStatus = route.fallbackSummary }
        else { routeStatus = activeOptions.avoidCameras ? "Avoids mapped camera zones (80 m, direction-aware). Drag + handles on the map to change the route." : "Camera avoidance is off. Drag + handles to change the route." }
    }

    private func updatePointLabels() {
        guard let first = points.first, let last = points.last else { return }
        if fromPlace?.point.lat != first.lat || fromPlace?.point.lon != first.lon { fromPlace = nil }
        if toPlace?.point.lat != last.lat || toPlace?.point.lon != last.lon { toPlace = nil }
        from = fromPlace?.title ?? "\(first.lat), \(first.lon)"
        to = toPlace?.title ?? "\(last.lat), \(last.lon)"
    }

    private func recalculate() {
        invalidate()
        busy = true
        routeTask = Task {
            do { try await calculate() }
            catch { if !Task.isCancelled { busy = false; routeStatus = error.localizedDescription } }
        }
    }

    private func calculate() async throws {
        routeStatus = "Finding routes with your avoidance settings…"
        let requestedPoints = points
        if compareCameraModes {
            try await calculateDriveChoices(points: requestedPoints)
            return
        }
        let result = try await planRoute(requestedPoints, options)
        try Task.checkCancellation()
        let matching = result.routes.filter { PrivacyRouting.reachesAnchors($0, points: requestedPoints) }
        guard !matching.isEmpty else { throw RoutingFailure(PrivacyRouting.anchorFailure) }
        if showCameras && options.avoidCameras {
            nearbySelection = nil
            cameraTask?.cancel(); cameras = result.cameras
            cameraStatus = "\(cameras.count) mapped cameras in the route search area · \(result.source)"
        }
        routes = matching; selected = 0; busy = false
        if let route = activeRoute, let snapped = PrivacyRouting.snappedPoints(for: route, requested: requestedPoints), snapped != points {
            points = snapped; updatePointLabels()
        }
        updateRouteStatus()
    }

    private func calculateDriveChoices(points requested: [DrivePoint]) async throws {
        let base = options
        var choices: [DriveRoute] = []
        var errors: [DriveCameraStrategy: String] = [:]
        var loaded: [String: MappedCamera] = [:]
        // The local engine is serial. Each policy gets its own search and keeps
        // the same road preferences, anchors, and camera penalty setting.
        for strategy in DriveCameraStrategy.allCases {
            routeStatus = "Finding route: \(strategy.title)…"
            do {
                let result = try await planRoute(requested, strategy.options(from: base))
                try Task.checkCancellation()
                guard var best = result.routes.first(where: { PrivacyRouting.reachesAnchors($0, points: requested) }) else {
                    throw RoutingFailure(PrivacyRouting.anchorFailure)
                }
                best.cameraStrategy = strategy
                choices.append(best)
                for camera in result.cameras { loaded[camera.id] = camera }
            } catch {
                try Task.checkCancellation()
                errors[strategy] = error.localizedDescription
            }
        }
        try Task.checkCancellation()
        routeChoiceErrors = errors
        guard !choices.isEmpty else { throw RoutingFailure(errors[.minimum] ?? "No route is available with the downloaded roads.") }
        if showCameras || monitorCameras {
            nearbySelection = nil
            cameras = Array(loaded.values)
        }
        routes = choices
        selected = choices.firstIndex { $0.cameraStrategy == preferredCameraStrategy } ?? 0
        busy = false
        if let route = activeRoute, let snapped = PrivacyRouting.snappedPoints(for: route, requested: requested) {
            points = snapped
        }
        updateRouteStatus()
    }

    private func resolve(_ text: String, current: DrivePoint?, place: RoutePlace?) async throws -> DrivePoint {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let place, place.title == text, place.point.valid { return place.point }
        if text.lowercased() == "current location" {
            guard let current else { throw RoutingFailure("Allow location or enter a start address.") }
            return current
        }
        guard !text.isEmpty else { throw RoutingFailure("Enter a destination place or address.") }
        let pieces = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if pieces.count == 2, let lat = Double(pieces[0]), let lon = Double(pieces[1]) {
            let point = DrivePoint(lat: lat, lon: lon)
            if point.valid {
                recentPlaces.record(RoutePlace(title: text, subtitle: "Coordinates", point: point))
                return point
            }
        }
        let request = MKLocalSearch.Request(); request.naturalLanguageQuery = text
        request.resultTypes = [.address, .pointOfInterest]
        if let current { request.region = MKCoordinateRegion(center: current.coordinate, latitudinalMeters: 80_000, longitudinalMeters: 80_000) }
        let response = try await MKLocalSearch(request: request).start()
        guard let item = response.mapItems.first else { throw RoutingFailure("Place not found. Try adding a city, a fuller address, or coordinates.") }
        let place = RoutePlace(item: item, fallbackTitle: text)
        guard place.point.valid else { throw RoutingFailure("That place has no map location.") }
        recentPlaces.record(place)
        return place.point
    }
}
