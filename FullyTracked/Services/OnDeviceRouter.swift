import Foundation
import Valhalla

/// One serial executor owns the C++ engine and its mmapped road archive. Route
/// calculation never runs on the main actor or calls a hosted routing endpoint.
actor OnDeviceRouter {
    static let shared = OnDeviceRouter()
    private var engine: Valhalla?
    private var loadedVersion: String?

    func close() {
        engine?.close()
        engine = nil; loadedVersion = nil
    }

    func route(payload: [String: Any], points: [DrivePoint]) throws -> Data {
        try Task.checkCancellation()
        let (region, archive) = try OfflineRoadFiles.active()
        guard points.allSatisfy(region.contains) else {
            throw RoutingFailure("This trip leaves the selected \(region.name) road region. Select a region covering the whole trip in Road maps.")
        }
        let key = "\(region.id):\(region.version):\(region.sha256)"
        if engine == nil || loadedVersion != key {
            close()
            let config = try configuration(archive: archive)
            let url = try OfflineRoadFiles.directory().appendingPathComponent("engine-config.json")
            try JSONSerialization.data(withJSONObject: config).write(to: url, options: .atomic)
            engine = try Valhalla(configPath: url.path)
            loadedVersion = key
        }
        let input = try JSONSerialization.data(withJSONObject: payload)
        guard let request = String(data: input, encoding: .utf8), let engine else { throw RoutingFailure("The on-device router could not start.") }
        let response: String
        do { response = try engine.route(rawRequest: request) }
        catch {
            if points.count > 2 || points.contains(where: \.isDragged) { throw RoutingFailure(PrivacyRouting.anchorFailure) }
            throw RoutingFailure("No route found in the downloaded road map with these avoidance settings. Move a route point or select a larger region.")
        }
        try Task.checkCancellation()
        guard let data = response.data(using: .utf8) else { throw RoutingFailure("The on-device router returned an unreadable route.") }
        return data
    }

    private func configuration(archive: URL) throws -> [String: Any] {
        guard let resource = Bundle.main.url(forResource: "offline-routing-default", withExtension: "json"),
              var config = try JSONSerialization.jsonObject(with: Data(contentsOf: resource)) as? [String: Any] else {
            throw RoutingFailure("The offline routing configuration is missing from this build.")
        }
        var mjolnir = config["mjolnir"] as? [String: Any] ?? [:]
        mjolnir["tile_extract"] = archive.path
        mjolnir["tile_dir"] = archive.deletingLastPathComponent().appendingPathComponent("unused-tiles").path
        mjolnir["max_cache_size"] = 64_000_000
        mjolnir["use_lru_mem_cache"] = true
        mjolnir["lru_mem_cache_hard_control"] = true
        // No lazy tile downloads: routes use exactly the installed region.
        for key in ["tile_url", "traffic_extract", "admin", "timezone", "landmarks"] { mjolnir.removeValue(forKey: key) }
        config["mjolnir"] = mjolnir
        var loki = config["loki"] as? [String: Any] ?? [:]
        loki["use_connectivity"] = false
        config["loki"] = loki
        var limits = config["service_limits"] as? [String: Any] ?? [:]
        limits["max_exclude_polygons_length"] = 1_000_000_000
        limits["max_exclude_polygons_vertices"] = 1_000_000
        limits["max_exclude_locations"] = 10_000
        limits["allow_hard_exclusions"] = true
        config["service_limits"] = limits
        config["logging"] = ["type": "std_out", "color": false]
        return config
    }
}

/// Bin the camera buffers once, then test nearby buffers against every route
/// segment. Dense camera maps do not require a camera × shape-point scan.
struct RouteCameraIndex {
    private struct Cell: Hashable { var row: Int; var column: Int }
    private let cameras: [MappedCamera]
    private var buffers: [CameraBounds] = []
    private var zones: [CameraAvoidanceZone] = []
    private var buckets: [Cell: [Int]] = [:]
    private static let degrees = 0.01

    init(cameras: [MappedCamera]) throws {
        self.cameras = cameras
        buffers = try cameras.map { try CameraBounds(points: [$0.point], padding: PrivacyRouting.cameraBuffer + 1) }
        zones = cameras.map(CameraAvoidanceZone.init)
        for (index, buffer) in buffers.enumerated() {
            for cell in Self.cells(south: buffer.south, west: buffer.west, north: buffer.north, east: buffer.east) {
                buckets[cell, default: []].append(index)
            }
        }
    }

    func encounters(_ shape: [DrivePoint]) -> [MappedCamera] {
        var matches = Set<Int>()
        for (a, b) in zip(shape, shape.dropFirst()) {
            for cell in Self.cells(south: min(a.lat, b.lat), west: min(a.lon, b.lon), north: max(a.lat, b.lat), east: max(a.lon, b.lon)) {
                for index in buckets[cell] ?? [] where !matches.contains(index) {
                    if buffers[index].intersects(a, b), zones[index].intersects(a, b) { matches.insert(index) }
                }
            }
        }
        return matches.sorted().map { cameras[$0] }
    }

    func exclusionPoints(_ shape: [DrivePoint], cameraIDs: Set<String>? = nil) -> [DrivePoint] {
        let hits = Set(encounters(shape).map(\.id))
        var result: [DrivePoint] = []
        for (index, camera) in cameras.enumerated() where hits.contains(camera.id) && (cameraIDs?.contains(camera.id) ?? true) {
            for (a, b) in zip(shape, shape.dropFirst()) where buffers[index].intersects(a, b) {
                if let point = zones[index].crossingPoint(a, b) { result.append(point); break }
            }
        }
        return result
    }

    private static func cells(south: Double, west: Double, north: Double, east: Double) -> [Cell] {
        let firstRow = Int(floor(south / degrees)), lastRow = Int(floor(north / degrees))
        let firstColumn = Int(floor(west / degrees)), lastColumn = Int(floor(east / degrees))
        return (firstRow...lastRow).flatMap { row in
            (firstColumn...lastColumn).map { Cell(row: row, column: $0) }
        }
    }
}
