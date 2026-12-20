import Foundation

/// A short, in-memory continuation of the road identified by the speed HUD.
/// It is never installed as a navigation route or fed back into GPS matching.
struct DriveRoadAhead {
    let shape: [DrivePoint]
    let distances: [Double]
    let roadIDs: Set<String>

    init(shape: [DrivePoint], roadIDs: Set<String>) {
        self.shape = shape
        distances = DriveGeometry.distances(shape)
        self.roadIDs = roadIDs
    }

    func matches(_ road: DriveRoadReading) -> Bool {
        roadIDs.contains(road.id) || road.sectionRoute.map { roadIDs.contains("hpms-\($0)") } == true
    }

    func project(_ fix: LocationFix, meters: Double) -> DrivePoint? {
        guard fix.accuracy >= 0, fix.accuracy <= 20, let course = fix.course else { return nil }
        return project(from: DrivePoint(lat: fix.latitude, lon: fix.longitude), course: course, meters: meters)
    }

    private func project(from point: DrivePoint, course: Double, meters: Double) -> DrivePoint? {
        guard point.valid, meters > 0, (0..<360).contains(course),
              let match = DriveGeometry.match(point, shape: shape, distances: distances, near: nil, course: course),
              match.separation <= 18, DriveRoadReading.headingDifference(course, match.heading) <= 40,
              let length = distances.last, match.progress + meters <= length else { return nil }
        let target = match.progress + meters
        let i = DriveGeometry.segment(at: target, distances: distances)
        let span = distances[i + 1] - distances[i]
        guard span > 0 else { return nil }
        return CameraAvoidanceZone.interpolate(shape[i], shape[i + 1], at: (target - distances[i]) / span)
    }

    static func load(road: DriveRoadReading, meters: Double) async throws -> DriveRoadAhead? {
        if let route = road.sectionRoute,
           let path = HighwaySpeedLimits.bundled?.continuation(road: road, route: route),
           path.project(from: road.point, course: road.heading, meters: meters) != nil { return path }
        guard !road.id.hasPrefix("hpms-"), road.learnable || road.isSectionLimit,
              let end = DriveGeometry.advance(road.point, heading: road.heading,
                  meters: min(2_000, meters * 1.2 + 50)) else { return nil }

        // Live map matching ends at the last fix. Probe ahead locally, then
        // verify the directed edges so a turn toward the probe can't become
        // an assumed turn by the driver.
        let locations: [[String: Any]] = [
            ["lat": road.point.lat, "lon": road.point.lon, "heading": Int(road.heading) % 360,
             "heading_tolerance": 40, "search_cutoff": 20, "node_snap_tolerance": 0],
            ["lat": end.lat, "lon": end.lon, "search_cutoff": 350]
        ]
        let data = try await OnDeviceRouter.shared.route(
            payload: ["locations": locations, "costing": "auto"],
            points: [road.point, end])
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let trip = response["trip"] as? [String: Any],
              let legs = trip["legs"] as? [[String: Any]], legs.count == 1,
              let encoded = legs[0]["shape"] as? String else { return nil }
        let shape = try PrivacyRouting.decodePolyline(encoded)
        guard (2...500).contains(shape.count), (DriveGeometry.distances(shape).last ?? 0) < 3_000 else { return nil }
        var payload = DriveRoadMetadata.payload(shape: shape)
        payload["filters"] = ["action": "include", "attributes": ["shape", "edge.id", "edge.way_id",
            "edge.names", "edge.use", "edge.roundabout", "edge.begin_shape_index", "edge.end_shape_index"]]
        let details = try await OnDeviceRouter.shared.route(payload: payload, points: shape, attributes: true)
        return try continuation(details, road: road)
    }

    static func continuation(_ data: Data, road: DriveRoadReading) throws -> DriveRoadAhead? {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let encoded = response["shape"] as? String,
              let edges = response["edges"] as? [[String: Any]], let first = edges.first,
              (first["id"] as? NSNumber)?.stringValue == road.id else { return nil }
        let shape = try PrivacyRouting.decodePolyline(encoded)
        guard let start = shape.first, LocalRouteRefinement.distance(start, road.point) <= 10 else { return nil }
        let way = first["way_id"] as? NSNumber
        let names = Set((first["names"] as? [String] ?? []).filter { !$0.isEmpty })
        var ids = Set<String>()
        var end = 0
        for edge in edges {
            guard let id = edge["id"] as? NSNumber, edge["use"] as? String == "road",
                  edge["roundabout"] as? Bool != true, edge["begin_shape_index"] as? Int == end,
                  let next = edge["end_shape_index"] as? Int, next > end, next < shape.count else { break }
            let sameWay = (way?.uint64Value ?? 0) != 0 && edge["way_id"] as? NSNumber == way
            let sameName = !names.isDisjoint(with: edge["names"] as? [String] ?? [])
            guard end == 0 || sameWay || sameName else { break }
            guard ids.insert(id.stringValue).inserted else { break }
            end = next
        }
        guard end > 0 else { return nil }
        return DriveRoadAhead(shape: Array(shape[...end]), roadIDs: ids)
    }
}
