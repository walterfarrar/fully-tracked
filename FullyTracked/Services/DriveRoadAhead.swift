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
        guard meters > 0, fix.accuracy <= 20, let course = fix.course,
              let match = alignment(fix), match.separation <= 18,
              DriveRoadReading.headingDifference(course, match.heading) <= 40,
              let length = distances.last, match.progress + meters <= length else { return nil }
        return DriveGeometry.point(at: match.progress + meters, shape: shape, distances: distances)
    }

    /// The camera may use the last verified point on a short road. A partial
    /// path is not evidence that a future check-in will be at that point.
    func cameraTarget(_ fix: LocationFix, meters: Double) -> DrivePoint? {
        guard meters > 0, let match = alignment(fix) else { return nil }
        return DriveGeometry.point(at: match.progress + meters, shape: shape, distances: distances)
    }

    func remaining(_ fix: LocationFix) -> Double? {
        guard let match = alignment(fix), let length = distances.last else { return nil }
        return length - match.progress
    }

    private func alignment(_ fix: LocationFix) -> DriveGeometry.Match? {
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        guard point.valid, (0...35).contains(fix.accuracy),
              let match = DriveGeometry.match(point, shape: shape, distances: distances, near: nil, course: fix.course),
              match.separation <= min(30, max(18, fix.accuracy)) else { return nil }
        if match.progress >= (distances.last ?? 0), match.separation >= 12 { return nil }
        if let course = fix.course {
            guard (0..<360).contains(course), DriveRoadReading.headingDifference(course, match.heading) <= 55 else { return nil }
        }
        return match
    }

    static func load(road: DriveRoadReading, meters: Double) async throws -> DriveRoadAhead? {
        let section = road.sectionRoute.flatMap { HighwaySpeedLimits.bundled?.continuation(road: road, route: $0) }
        if road.id.hasPrefix("hpms-") || (section?.distances.last ?? 0) > meters + 100 { return section }
        guard road.learnable || road.isSectionLimit else { return section }

        // A point a minute down the current tangent can land far off a winding
        // road. Retry closer to the car if the long probe cannot find our edge.
        let reach = min(2_800, meters * 1.25 + 80)
        if let path = try? await probe(road: road, reach: reach) { return path }
        try Task.checkCancellation()
        if let section { return section }
        return try await probe(road: road, reach: min(350, reach * 0.5))
    }

    private static func probe(road: DriveRoadReading, reach: Double) async throws -> DriveRoadAhead? {
        guard let end = DriveGeometry.advance(road.point, heading: road.heading, meters: reach) else { return nil }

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
        guard (2...500).contains(shape.count), (DriveGeometry.distances(shape).last ?? 0) < 4_000 else { return nil }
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
        var way: NSNumber?
        var names = Set<String>()
        var ids = Set<String>()
        var end = 0
        for edge in edges {
            guard let id = edge["id"] as? NSNumber, edge["use"] as? String == "road",
                  edge["roundabout"] as? Bool != true, edge["begin_shape_index"] as? Int == end,
                  let next = edge["end_shape_index"] as? Int, next > end, next < shape.count else { break }
            let nextWay = edge["way_id"] as? NSNumber
            let nextNames = Set((edge["names"] as? [String] ?? []).filter { !$0.isEmpty })
            if end > 0 {
                let incoming = DriveFollowCamera.bearing(from: shape[end - 1], to: shape[end])
                let outgoing = DriveFollowCamera.bearing(from: shape[end], to: shape[end + 1])
                let turn = DriveRoadReading.headingDifference(incoming, outgoing)
                let sameWay = (way?.uint64Value ?? 0) != 0 && nextWay == way
                let sameName = !names.isDisjoint(with: nextNames)
                // A probe can turn at a T or double back at a dead end, even
                // onto another segment carrying the same route number.
                guard turn < 65, sameWay || sameName || (turn <= 15 && (names.isEmpty || nextNames.isEmpty)) else { break }
            }
            guard ids.insert(id.stringValue).inserted else { break }
            way = nextWay
            names = nextNames
            end = next
        }
        guard end > 0 else { return nil }
        return DriveRoadAhead(shape: Array(shape[...end]), roadIDs: ids)
    }
}
