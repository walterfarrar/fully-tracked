import XCTest
@testable import FullyTracked

final class DriveRoadMetadataTests: XCTestCase {
    func testActualLiveEngineResponseDecodesCurrentRoadLimit() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "posted-speed-limit-live", withExtension: "json"))
        let fix = LocationFix(latitude: 42.506296, longitude: 1.521583, accuracy: 5, altitude: nil, timestamp: Date())
        let reading = try DriveRoadMetadata.decodeLive(Data(contentsOf: url), fixes: [fix])
        XCTAssertEqual(try XCTUnwrap(reading.limit), 31 * 0.44704, accuracy: 0.000001)
        XCTAssertEqual(reading.id, "49023049272")
        XCTAssertEqual(reading.kind, .highway)
        XCTAssertFalse(reading.learnable, "Roundabouts cannot teach cruising averages")
    }

    func testMphSignsAndMissingLimitsRemainDistinctFromRoutingSpeeds() {
        XCTAssertEqual(DriveRoadMetadata.postedLimit(NSNumber(value: 55), units: "miles")!, 55 * 0.44704, accuracy: 0.000001)
        XCTAssertEqual(DriveRoadMetadata.postedLimit(NSNumber(value: 100))!, 100 / 3.6, accuracy: 0.000001)
        XCTAssertNil(DriveRoadMetadata.postedLimit(nil))
        XCTAssertNil(DriveRoadMetadata.postedLimit(NSNumber(value: 0)))
        XCTAssertNil(DriveRoadMetadata.postedLimit(NSNumber(value: 255)))
        XCTAssertNil(DriveRoadMetadata.postedLimit("unlimited"))
    }

    func testEquivalentResampledGeometryKeepsLimitsButParallelRoadIsRejected() throws {
        let expected = [DrivePoint(lat: 0, lon: 0), DrivePoint(lat: 0, lon: 0.01)]
        let detailed = [expected[0], DrivePoint(lat: 0, lon: 0.005), expected[1]]
        // Precision-six encoding for (0,0), (0,0.005), (0,0.01).
        let response: [String: Any] = ["units": "miles", "shape": "???owH?owH", "edges": [
            ["begin_shape_index": 0, "end_shape_index": 2, "road_class": "motorway", "speed": 60, "speed_limit": 55]]]
        let data = try JSONSerialization.data(withJSONObject: response)
        XCTAssertEqual(try PrivacyRouting.decodePolyline("???owH?owH"), detailed)
        let spans = try DriveRoadMetadata.decode(data, expected: expected)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].limit, 55 * 0.44704)
        XCTAssertThrowsError(try DriveRoadMetadata.decode(data, expected: expected.map { DrivePoint(lat: 0.0001, lon: $0.lon) }))
    }

    func testMetadataFailuresReportCauseAndRetryMatchingInsteadOfSilentlyDroppingLimits() async {
        let shape = [DrivePoint(lat: 0, lon: 0), DrivePoint(lat: 0, lon: 0.01)]
        let route = DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 1, seconds: 100, roadWarning: false)
        var calls = 0
        let result = await DriveRoadMetadata.load(for: route, request: { _, _ in
            calls += 1
            throw RoutingFailure("Test road details failure")
        })
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(result.spans.isEmpty)
        XCTAssertTrue(result.status.contains("Test road details failure"))
    }

    func testRouteMetadataRetriesFailedEdgeWalkAndKeepsVerifiedMappedLimit() async throws {
        let shape = [DrivePoint(lat: 0, lon: 0), DrivePoint(lat: 0, lon: 0.01)]
        let route = DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 1, seconds: 100, roadWarning: false)
        var modes: [String] = []
        let response: [String: Any] = ["units": "miles", "shape": "???owH?owH", "edges": [
            ["id": 123, "begin_shape_index": 0, "end_shape_index": 2, "road_class": "motorway", "speed": 60, "speed_limit": 55]]]
        let result = await DriveRoadMetadata.load(for: route, request: { payload, _ in
            let mode = payload["shape_match"] as! String
            modes.append(mode)
            if mode == "edge_walk" { throw RoutingFailure("Test boundary mismatch") }
            return try JSONSerialization.data(withJSONObject: response)
        })
        XCTAssertEqual(modes, ["edge_walk", "map_snap"])
        XCTAssertEqual(result.spans.count, 1)
        XCTAssertEqual(result.spans.first?.roadID, "123")
        XCTAssertEqual(result.spans.first?.limit, 55 * 0.44704)
        XCTAssertFalse(result.status.contains("could not be loaded"))
    }
}
