import Foundation

enum DriveRoadMetadata {
    static func payload(shape: [DrivePoint]) -> [String: Any] {
        ["shape": shape.map { ["lat": $0.lat, "lon": $0.lon] },
         "shape_match": "edge_walk", "costing": "auto", "units": "kilometers",
         "filters": ["action": "include", "attributes": ["shape", "edge.begin_shape_index", "edge.end_shape_index",
            "edge.road_class", "edge.unpaved", "edge.use", "edge.speed", "edge.speed_limit"]]]
    }

    static func load(for route: DriveRoute) async -> [DriveRoadSpan] {
        var result: [DriveRoadSpan] = []
        var offset = 0.0
        for leg in route.legs {
            if Task.isCancelled { return [] }
            // Collapsed detour legs can repeat their shared endpoint.
            let shape = leg.reduce(into: [DrivePoint]()) { points, point in
                if points.last?.lat != point.lat || points.last?.lon != point.lon { points.append(point) }
            }
            let distances = DriveGeometry.distances(shape)
            var start = 0
            // Stay within the pinned engine's trace size/distance limits even
            // on long interstate trips. Adjacent chunks share one vertex.
            while start + 1 < shape.count {
                if Task.isCancelled { return [] }
                var end = start + 1
                while end + 1 < shape.count, end - start < 5_000, distances[end + 1] - distances[start] <= 100_000 { end += 1 }
                let chunk = Array(shape[start...end])
                do {
                    let data = try await OnDeviceRouter.shared.route(payload: payload(shape: chunk), points: chunk, attributes: true)
                    result += try decode(data, expected: chunk, offset: offset + distances[start])
                } catch { /* Keep provider ETA and skip learning for this chunk. */ }
                start = end
            }
            offset += DriveGeometry.distances(leg).last ?? 0
        }
        return result
    }

    static func decode(_ data: Data, expected: [DrivePoint], offset: Double = 0) throws -> [DriveRoadSpan] {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let encoded = response["shape"] as? String,
              let edges = response["edges"] as? [[String: Any]] else { throw RoutingFailure("Road details unavailable.") }
        let shape = try PrivacyRouting.decodePolyline(encoded)
        // Never attach a limit to a different, newly map-matched road. edge_walk
        // must reproduce the exact planned geometry before any learning is used.
        guard shape.count == expected.count,
              zip(shape, expected).allSatisfy({ pair in LocalRouteRefinement.distance(pair.0, pair.1) < 2 }) else {
            throw RoutingFailure("Road details do not match the selected route.")
        }
        let distances = DriveGeometry.distances(shape)
        var spans: [DriveRoadSpan] = []
        var lastEnd = 0
        for edge in edges {
            guard let begin = edge["begin_shape_index"] as? Int, let end = edge["end_shape_index"] as? Int,
                  distances.indices.contains(begin), distances.indices.contains(end), end > begin,
                  begin >= lastEnd, let speed = edge["speed"] as? Double, speed.isFinite, speed > 0,
                  let roadClass = edge["road_class"] as? String else { continue }
            let limit = (edge["speed_limit"] as? Double).flatMap { $0 > 0 && $0 <= 250 ? $0 / 3.6 : nil }
            spans.append(DriveRoadSpan(start: offset + distances[begin], end: offset + distances[end],
                kind: .classify(roadClass: roadClass,
                                unpaved: edge["unpaved"] as? Bool ?? false, use: edge["use"] as? String ?? ""),
                limit: limit, routerSpeed: speed / 3.6))
            lastEnd = end
        }
        return spans
    }
}
