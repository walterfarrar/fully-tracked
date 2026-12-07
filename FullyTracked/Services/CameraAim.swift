import CoreLocation
import Foundation
import JavaScriptCore
import MapKit

struct CameraAim: Decodable, Sendable {
    var id: String
    var lat: Double
    var lon: Double
    var directions: [Double]
}

struct CameraAimCone: Identifiable {
    var id: String
    var coordinates: [CLLocationCoordinate2D]

    static let radius = 45.72
    static let spread = 50.0

    static func make(from aim: CameraAim) -> [CameraAimCone] {
        aim.directions.map { heading in
            let origin = CLLocationCoordinate2D(latitude: aim.lat, longitude: aim.lon)
            let radians = Double.pi / 180
            let latitude = aim.lat * radians, longitude = aim.lon * radians
            let distance = radius / 6_371_000
            var coordinates = [origin]
            for step in 0...8 {
                let bearing = (heading - spread / 2 + spread * Double(step) / 8) * radians
                let lat = asin(sin(latitude) * cos(distance) + cos(latitude) * sin(distance) * cos(bearing))
                let lon = longitude + atan2(sin(bearing) * sin(distance) * cos(latitude), cos(distance) - sin(latitude) * sin(lat))
                coordinates.append(CLLocationCoordinate2D(latitude: lat / radians, longitude: lon / radians))
            }
            coordinates.append(origin)
            return CameraAimCone(id: "\(aim.id):\(heading)", coordinates: coordinates)
        }
    }
}

/// One shared parser serves the browser and the iPhone. JavaScriptCore is a
/// system framework; the script is bundled code and never comes from a server.
actor CameraAimTiles {
    static let shared = CameraAimTiles()

    /// Small GPS movements within the same detail tiles must not restart an
    /// in-flight download. Return whole tiles; the map clips offscreen cones.
    nonisolated static func coverageKey(in region: MKCoordinateRegion) -> String {
        let south = region.center.latitude - region.span.latitudeDelta / 2
        let north = region.center.latitude + region.span.latitudeDelta / 2
        let west = region.center.longitude - region.span.longitudeDelta / 2
        let east = region.center.longitude + region.span.longitudeDelta / 2
        let a = MKMapPoint(CLLocationCoordinate2D(latitude: south, longitude: west))
        let b = MKMapPoint(CLLocationCoordinate2D(latitude: north, longitude: east))
        let scale = 4096 / MKMapRect.world.size.width
        return "\(floor(a.x * scale)),\(floor(a.y * scale)),\(floor(b.x * scale)),\(floor(b.y * scale)),\(north >= 41)"
    }
    private var context: JSContext?
    private struct Tile: Decodable {
        var country: String
        var z: Int
        var x: Int
        var y: Int
        var key: String
    }
    private struct SavedTile: Codable { var savedAt: Date; var data: Data }
    private struct MemoryTile { var checkedAt: Date; var aims: [CameraAim] }
    private var memory: [String: MemoryTile] = [:]

    private func parser() throws -> JSContext {
        if let context { return context }
        guard let context = JSContext(),
              let script = Bundle.main.url(forResource: "camera-directions", withExtension: "js") else {
            throw RoutingFailure("Camera direction details are unavailable in this build.")
        }
        context.evaluateScript(try String(contentsOf: script, encoding: .utf8))
        guard context.exception == nil else { throw RoutingFailure("The camera direction reader could not start.") }
        self.context = context
        return context
    }

    private func call(_ method: String, arguments: [Any]) throws -> Data {
        let context = try parser()
        context.exception = nil
        let api = context.objectForKeyedSubscript("CameraDirections")
        let result = api?.forProperty(method)?.call(withArguments: arguments)
        guard context.exception == nil, let text = result?.toString(), let data = text.data(using: .utf8) else {
            throw RoutingFailure("Camera direction details could not be read.")
        }
        return data
    }

    func load(bounds: CameraBounds, refresh: Bool = false) async throws -> [CameraAim] {
        let object: [String: Double] = ["south": bounds.south, "west": bounds.west, "north": bounds.north, "east": bounds.east]
        let tiles = try JSONDecoder().decode([Tile].self, from: call("tilesJSON", arguments: [object]))
        var result: [String: CameraAim] = [:]
        for tile in tiles {
            try Task.checkCancellation()
            let aims = try await load(tile, refresh: refresh)
            for aim in aims { result[aim.id] = aim }
        }
        return result.values.sorted { $0.id < $1.id }
    }

    /// Fetch only tiles containing cameras encountered by candidate routes,
    /// rather than direction tiles for the whole trip's bounding rectangle.
    func enrich(_ cameras: [MappedCamera]) async throws -> [MappedCamera] {
        var tiles: [String: Tile] = [:]
        for camera in cameras where camera.directions.isEmpty {
            let box = try CameraBounds(points: [camera.point], padding: 5)
            let object = ["south": box.south, "west": box.west, "north": box.north, "east": box.east]
            for tile in try JSONDecoder().decode([Tile].self, from: call("tilesJSON", arguments: [object])) {
                tiles[tile.key] = tile
            }
        }
        var aims: [CameraAim] = []
        for tile in tiles.values.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            do { aims += try await load(tile, refresh: false) }
            catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() } // Unknown aim keeps a full circular buffer.
        }
        return Self.applying(aims: aims, to: cameras)
    }

    nonisolated static func applying(aims: [CameraAim], to cameras: [MappedCamera]) -> [MappedCamera] {
        cameras.map { camera in
            guard camera.directions.isEmpty else { return camera }
            // The compact index and quantized vector tiles have different IDs.
            // Within 5 m, retain every heading rather than choosing just one
            // of two co-located cameras aimed in different directions.
            let origin = CLLocation(latitude: camera.point.lat, longitude: camera.point.lon)
            let directions = aims.filter {
                origin.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon)) <= 5
            }.flatMap(\.directions).filter { $0.isFinite && $0 >= 0 && $0 <= 360 }
            var camera = camera
            camera.directions = Array(Set(directions.map { $0 == 360 ? 0 : $0 })).sorted()
            return camera
        }
    }

    private func load(_ tile: Tile, refresh: Bool) async throws -> [CameraAim] {
        if !refresh, let hit = memory[tile.key], Date().timeIntervalSince(hit.checkedAt) < 3600 { return hit.aims }
        let folder = try OfflineRoadFiles.directory().appendingPathComponent("Cameras/Aim", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appendingPathComponent("\(tile.country)-\(tile.z)-\(tile.x)-\(tile.y).json")
        let old = try? JSONDecoder().decode(SavedTile.self, from: Data(contentsOf: disk))
        var saved: SavedTile
        if !refresh, let old, Date().timeIntervalSince(old.savedAt) < 3600 { saved = old }
        else {
            do {
                let url = URL(string: "https://tiles.dontgetflocked.com/cameras-\(tile.country)-hourly/\(tile.z)/\(tile.x)/\(tile.y).mvt")!
                var request = URLRequest(url: url); request.timeoutInterval = 8
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard [200, 204, 404].contains(status), data.count <= 6_000_000 else { throw RoutingFailure("Camera direction details are temporarily unavailable.") }
                saved = SavedTile(savedAt: Date(), data: status == 200 ? data : Data())
                _ = try decode(saved.data, tile: tile)
                try JSONEncoder().encode(saved).write(to: disk, options: .atomic)
            } catch {
                try Task.checkCancellation()
                guard let old else { throw error }
                saved = old
            }
        }
        let aims = try decode(saved.data, tile: tile)
        if memory.count >= 64, let key = memory.keys.first { memory.removeValue(forKey: key) }
        memory[tile.key] = MemoryTile(checkedAt: Date(), aims: aims)
        return aims
    }

    private func decode(_ data: Data, tile: Tile) throws -> [CameraAim] {
        try decodeTile(data, z: tile.z, x: tile.x, y: tile.y, country: tile.country)
    }

    func decodeTile(_ data: Data, z: Int, x: Int, y: Int, country: String) throws -> [CameraAim] {
        try JSONDecoder().decode([CameraAim].self, from: call("parseTileJSON", arguments: [[UInt8](data), z, x, y, country]))
    }
}
