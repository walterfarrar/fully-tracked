import Foundation

enum DriveRoadMetadata {
    static func payload(shape: [DrivePoint], match: String = "edge_walk") -> [String: Any] {
        ["shape": shape.map { ["lat": $0.lat, "lon": $0.lon] },
         "shape_match": match, "shape_format": "polyline6", "costing": "auto", "units": "miles",
         "filters": ["action": "include", "attributes": ["shape", "edge.id", "edge.begin_shape_index", "edge.end_shape_index",
            "edge.road_class", "edge.unpaved", "edge.use", "edge.speed", "edge.speed_limit", "edge.roundabout", "edge.internal_intersection"]]]
    }

    struct Load {
        var spans: [DriveRoadSpan]
        var status: String
    }

    static func load(for route: DriveRoute,
        request: ([String: Any], [DrivePoint]) async throws -> Data = { try await OnDeviceRouter.shared.route(payload: $0, points: $1, attributes: true) }) async -> Load {
        var result: [DriveRoadSpan] = []
        var failure: String?
        var offset = 0.0
        for leg in route.legs {
            if Task.isCancelled { return Load(spans: [], status: "Road lookup canceled.") }
            // Collapsed detour legs can repeat their shared endpoint.
            let shape = leg.reduce(into: [DrivePoint]()) { points, point in
                if points.last?.lat != point.lat || points.last?.lon != point.lon { points.append(point) }
            }
            let distances = DriveGeometry.distances(shape)
            var start = 0
            // Stay within the pinned engine's trace size/distance limits even
            // on long interstate trips. Adjacent chunks share one vertex.
            while start + 1 < shape.count {
                if Task.isCancelled { return Load(spans: [], status: "Road lookup canceled.") }
                var end = start + 1
                while end + 1 < shape.count, end - start < 5_000, distances[end + 1] - distances[start] <= 100_000 { end += 1 }
                let chunk = Array(shape[start...end])
                do {
                    let data = try await request(payload(shape: chunk), chunk)
                    result += try decode(data, expected: chunk, offset: offset + distances[start])
                } catch {
                    // Edge walks can fail on route/chunk boundaries. Rematching
                    // is usable only if it reproduces the same physical path.
                    do {
                        try Task.checkCancellation()
                        let data = try await request(payload(shape: chunk, match: "map_snap"), chunk)
                        result += try decode(data, expected: chunk, offset: offset + distances[start])
                    } catch { failure = error.localizedDescription }
                }
                start = end
            }
            offset += DriveGeometry.distances(leg).last ?? 0
        }
        let mapped = result.filter { $0.limit != nil }.count
        let status = failure.map { "Some route road details could not be loaded: \($0)" }
            ?? (mapped > 0 ? "Posted speed limits mapped on \(mapped) of \(result.count) route road segments."
                : "No posted speed limits were returned for this route. Live road lookup will retry while driving.")
        return Load(spans: result, status: status)
    }

    static func decode(_ data: Data, expected: [DrivePoint], offset: Double = 0) throws -> [DriveRoadSpan] {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let encoded = response["shape"] as? String,
              let edges = response["edges"] as? [[String: Any]] else { throw RoutingFailure("Road details unavailable.") }
        let shape = try PrivacyRouting.decodePolyline(encoded)
        let units = response["units"] as? String ?? "kilometers"
        // Never attach a limit to a different, newly map-matched road. edge_walk
        // must reproduce the exact planned geometry before any learning is used.
        let actual = LocalRouteRefinement.Path(shape), planned = LocalRouteRefinement.Path(expected)
        guard actual.matches(planned, tolerance: 2, lengthTolerance: 5) else {
            throw RoutingFailure("Road details do not match the selected route.")
        }
        let distances = DriveGeometry.distances(shape)
        let alignment = planned.length / actual.length
        var spans: [DriveRoadSpan] = []
        var lastEnd = 0
        for edge in edges {
            guard let begin = edge["begin_shape_index"] as? Int, let end = edge["end_shape_index"] as? Int,
                  distances.indices.contains(begin), distances.indices.contains(end), end > begin,
                  begin >= lastEnd, let speed = edge["speed"] as? Double, speed.isFinite, speed > 0,
                  let roadClass = edge["road_class"] as? String else { continue }
            let limit = postedLimit(edge["speed_limit"], units: units)
            let use = edge["use"] as? String ?? ""
            spans.append(DriveRoadSpan(start: offset + distances[begin] * alignment, end: offset + distances[end] * alignment,
                kind: .classify(roadClass: roadClass,
                                unpaved: edge["unpaved"] as? Bool ?? false, use: use),
                limit: limit, routerSpeed: units == "miles" ? speed * 0.44704 : speed / 3.6,
                roadID: (edge["id"] as? NSNumber)?.stringValue,
                learnable: !(edge["roundabout"] as? Bool ?? false) && !(edge["internal_intersection"] as? Bool ?? false)
                    && use != "ramp" && use != "turn_channel",
                missingLimit: missingLimit(edge["speed_limit"])))
            lastEnd = end
        }
        return spans
    }

    private static func missingLimit(_ value: Any?) -> Bool {
        value == nil || (value as? NSNumber)?.doubleValue == 0
    }

    /// Request mph so a 55 mph sign is returned as 55, rather than rounded to
    /// 89 km/h and then converted back to 55.3 mph. Respect response units when
    /// decoding. Never replace missing/unlimited limits with routing speeds.
    static func postedLimit(_ value: Any?, units: String = "kilometers") -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let speed = number.doubleValue
        let metersPerSecond = units == "miles" ? speed * 0.44704 : speed / 3.6
        return speed.isFinite && speed > 0 && speed < 255 && metersPerSecond <= 250 / 3.6 ? metersPerSecond : nil
    }

    static func livePayload(fixes: [LocationFix]) -> [String: Any] {
        var body = payload(shape: fixes.map { DrivePoint(lat: $0.latitude, lon: $0.longitude) }, match: "map_snap")
        body["trace_options"] = ["gps_accuracy": 10, "search_radius": 35, "interpolation_distance": 1]
        body["filters"] = ["action": "include", "attributes": ["shape", "edge.id", "edge.way_id", "edge.speed_limit", "edge.road_class", "edge.use",
            "edge.unpaved", "edge.begin_shape_index", "edge.end_shape_index", "edge.roundabout", "edge.internal_intersection",
            "matched.point", "matched.type", "matched.edge_index", "matched.distance_from_trace_point"]]
        return body
    }

    static func locate(fixes: [LocationFix]) async throws -> DriveRoadReading {
        guard fixes.count >= 2 else { throw RoutingFailure("Waiting for another GPS reading to identify the road.") }
        let online = UserDefaults.standard.object(forKey: LiveSpeedLimits.preference) as? Bool ?? true
        let local: DriveRoadReading
        do {
            guard UserDefaults.standard.string(forKey: OfflineRoadFiles.activeKey) != nil else {
                throw RoutingFailure("No matching section. Download a region in Map settings → Road maps for more coverage.")
            }
            let points = fixes.map { DrivePoint(lat: $0.latitude, lon: $0.longitude) }
            let data = try await OnDeviceRouter.shared.route(payload: livePayload(fixes: fixes), points: points, attributes: true)
            local = try decodeLive(data, fixes: fixes)
        } catch {
            try Task.checkCancellation()
            let fallback = DriveRoadIndex.bundled?.reading(fixes: fixes) ?? SpeedPacks.shared.reading(fixes: fixes)
            if let result = await LiveSpeedLimits.shared.reading(fixes: fixes, road: fallback, online: online) {
                return result
            }
            throw error
        }
        return await LiveSpeedLimits.shared.reading(fixes: fixes, road: local, online: online) ?? local
    }

    static func decodeLive(_ data: Data, fixes: [LocationFix]) throws -> DriveRoadReading {
        guard let fix = fixes.last,
              let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let edges = response["edges"] as? [[String: Any]],
              let matched = (response["matched_points"] as? [[String: Any]])?.last,
              matched["type"] as? String == "matched",
              let index = matched["edge_index"] as? Int, edges.indices.contains(index),
              let lat = matched["lat"] as? Double, let lon = matched["lon"] as? Double,
              let encoded = response["shape"] as? String else { throw RoutingFailure("Current road could not be matched reliably.") }
        let point = DrivePoint(lat: lat, lon: lon)
        guard point.valid, LocalRouteRefinement.distance(point, DrivePoint(lat: fix.latitude, lon: fix.longitude)) <= 20 else {
            throw RoutingFailure("GPS is too far from the mapped road to identify its speed limit.")
        }
        let edge = edges[index]
        guard let id = edge["id"] as? NSNumber, let roadClass = edge["road_class"] as? String,
              let begin = edge["begin_shape_index"] as? Int, let end = edge["end_shape_index"] as? Int else {
            throw RoutingFailure("Current road details are incomplete.")
        }
        let shape = try PrivacyRouting.decodePolyline(encoded)
        guard begin >= 0, end < shape.count, end > begin else { throw RoutingFailure("Current road geometry is unavailable.") }
        let road = Array(shape[begin...end])
        guard let match = DriveGeometry.match(point, shape: road, distances: DriveGeometry.distances(road), near: nil, course: fix.course) else {
            throw RoutingFailure("Current road direction is unavailable.")
        }
        if let course = fix.course, (fix.speed ?? 0) >= 2,
           DriveRoadReading.headingDifference(course, match.heading) > 60 { throw RoutingFailure("Waiting for a road matching your direction of travel.") }
        let use = edge["use"] as? String ?? ""
        var reading = DriveRoadReading(point: point, timestamp: fix.timestamp, id: id.stringValue,
            kind: .classify(roadClass: roadClass, unpaved: edge["unpaved"] as? Bool ?? false, use: use),
            limit: postedLimit(edge["speed_limit"], units: response["units"] as? String ?? "kilometers"), heading: match.heading,
            learnable: !(edge["roundabout"] as? Bool ?? false) && !(edge["internal_intersection"] as? Bool ?? false)
                && use != "ramp" && use != "turn_channel",
            wayID: (edge["way_id"] as? NSNumber).flatMap { UInt32(exactly: $0.uint64Value) },
            isRamp: use == "ramp" || use == "turn_channel")
        // Respect explicit "unlimited" and never borrow a through road's limit
        // for ramps, service roads or intersections.
        let missing = missingLimit(edge["speed_limit"])
        reading.canRecordCruise = missing && reading.learnable
        reading.allowsOnlineLimit = missing && (reading.learnable || use == "ramp")
        if ["road", "track", "living_street", "service_road"].contains(use), let section = SpeedPacks.shared.reading(
            fixes: fixes, road: reading, missing: missing) {
            return section
        }
        return reading
    }
}
