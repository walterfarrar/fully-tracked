import XCTest
@testable import FullyTracked

final class HighwaySpeedLimitsTests: XCTestCase {
    // Public road geometry in Troy, AL from the published December 2026
    // Alabama graph (© OpenStreetMap contributors, ODbL). No user locations.
    private var fixes: [LocationFix] {
        let path = [(31.808446, -85.972198), (31.808315, -85.972200),
                    (31.808183, -85.972202), (31.808052, -85.972204)]
        return path.enumerated().map { i, point in
            var fix = LocationFix(latitude: point.0, longitude: point.1, accuracy: 5, altitude: nil,
                                  timestamp: Date(timeIntervalSince1970: Double(i)))
            fix.speed = 14
            fix.course = 181
            return fix
        }
    }

    private func lookup(limit: Any? = nil, use: String = "road", roadClass: String = "primary") throws -> DriveRoadReading {
        var edge: [String: Any] = ["id": 3391312909592, "begin_shape_index": 0, "end_shape_index": 1,
                                   "road_class": roadClass, "use": use]
        edge["speed_limit"] = limit
        let response: [String: Any] = ["units": "miles", "shape": "{zlt{@jmi~bDrWJ", "edges": [edge],
            "matched_points": [["lat": 31.808052, "lon": -85.972204, "type": "matched", "edge_index": 0]]]
        return try DriveRoadMetadata.decodeLive(JSONSerialization.data(withJSONObject: response), fixes: fixes)
    }

    func testSectionFillsAnActualGraphGapWithOrWithoutDownloadedMap() throws {
        let index = try XCTUnwrap(HighwaySpeedLimits.bundled)
        let standalone = try XCTUnwrap(index.reading(fixes: fixes))
        XCTAssertEqual(standalone.limit, 30 * 0.44704)
        let result = try lookup()
        XCTAssertEqual(result.limit, standalone.limit)
        XCTAssertTrue(result.isSectionLimit)
        XCTAssertFalse(result.learnable)
        XCTAssertEqual(try lookup(limit: 0).limit, standalone.limit)
    }

    func testExplicitLimitsAndUnsuitableRoadsAreNeverReplaced() throws {
        let posted = try lookup(limit: 25)
        XCTAssertEqual(posted.limit, 25 * 0.44704)
        XCTAssertFalse(posted.isSectionLimit)
        XCTAssertNil(try lookup(limit: "unlimited").limit)
        XCTAssertNil(try lookup(use: "ramp").limit)
        XCTAssertNil(try lookup(roadClass: "service_other").limit)
    }

    func testUncertainTravelDoesNotProduceASectionLimit() throws {
        let index = try XCTUnwrap(HighwaySpeedLimits.bundled)
        XCTAssertNil(index.reading(fixes: Array(fixes.suffix(2)))) // Less than 18 m.
        var points = fixes
        points[3].course = 90
        XCTAssertNil(index.reading(fixes: points))
        points = fixes
        points[3].accuracy = 25
        XCTAssertNil(index.reading(fixes: points))
        points = fixes
        points[3].timestamp = Date(timeIntervalSince1970: 30)
        XCTAssertNil(index.reading(fixes: points))
        XCTAssertNil(HighwaySpeedLimits(data: Data("HPM1".utf8)))
    }

    func testConflictingParallelSectionsAreRejected() throws {
        // One north-south line through the test fixes, then a parallel line
        // about 4 m away with a different reported limit.
        var data = Data("HPM1".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func segment(x: Int16, mph: UInt8) {
            append(UInt32(3180 * 65536 + 9402))
            append(x); append(Int16(7900))
            append(x); append(Int16(8600))
            append(UInt16(1)); append(UInt8(3)); append(mph)
        }
        append(UInt32(1))
        segment(x: 7800, mph: 30)
        XCTAssertNotNil(try XCTUnwrap(HighwaySpeedLimits(data: data)).reading(fixes: fixes))
        data[4] = 2
        segment(x: 7840, mph: 40)
        XCTAssertNil(try XCTUnwrap(HighwaySpeedLimits(data: data)).reading(fixes: fixes))
    }
}
