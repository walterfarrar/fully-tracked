import Combine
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

    func testFreeDriveFollowsBundledTroyRoadThroughBendWithoutDownloadedGraph() throws {
        let index = try XCTUnwrap(HighwaySpeedLimits.bundled)
        let road = try XCTUnwrap(index.reading(fixes: fixes))
        let path = try XCTUnwrap(index.continuation(road: road, route: XCTUnwrap(road.sectionRoute)))
        XCTAssertTrue(path.matches(road))
        let fix = try XCTUnwrap(fixes.last)
        let projected = try XCTUnwrap(path.project(fix, meters: 14 * 30))
        let expected = DrivePoint(lat: 31.804495, lon: -85.973440)
        XCTAssertLessThan(LocalRouteRefinement.distance(projected, expected), 2)
        let straight = try XCTUnwrap(DriveGeometry.advance(road.point, heading: road.heading, meters: 420))
        XCTAssertGreaterThan(LocalRouteRefinement.distance(projected, straight), 100)
    }

    func testFreeDriveStaysOnThirdWhenHighwayTurnsAtForest() throws {
        // Synthetic eastbound fixes on the published Luverne road geometry.
        let index = try XCTUnwrap(HighwaySpeedLimits.bundled)
        let samples = [-86.26475, -86.26445].enumerated().map { i, lon in
            var sample = LocationFix(latitude: 31.716327, longitude: lon, accuracy: 5, altitude: nil,
                                     timestamp: Date(timeIntervalSince1970: Double(i * 2)))
            sample.course = 89
            sample.speed = 28 * 0.44704
            return sample
        }
        let road = try XCTUnwrap(index.reading(fixes: samples))
        let route = try XCTUnwrap(road.sectionRoute)
        let ahead = try XCTUnwrap(index.continuation(road: road, route: route))
        let target = try XCTUnwrap(ahead.cameraTarget(samples[1], meters: 28 * 0.44704 * 60))
        XCTAssertEqual(DriveFollowCamera.bearing(from: road.point, to: target), 90, accuracy: 3)
        XCTAssertGreaterThan(LocalRouteRefinement.distance(road.point, target), 740)
        XCTAssertEqual(road.limit, 25 * 0.44704)

        // The same highway ID also covers the right turn. Only take it
        // once the fixes actually show southbound travel.
        let south = [31.71622, 31.71595].enumerated().map { i, lat in
            var sample = samples[i]
            sample.latitude = lat
            sample.longitude = -86.263806
            sample.course = 180
            sample.timestamp = sample.timestamp.addingTimeInterval(8)
            return sample
        }
        XCTAssertNil(ahead.cameraTarget(south[1], meters: 750))
        let turned = try XCTUnwrap(index.reading(fixes: samples + south))
        XCTAssertEqual(turned.sectionRoute, route)
        let newPath = try XCTUnwrap(index.continuation(road: turned, route: route))
        let newTarget = try XCTUnwrap(newPath.cameraTarget(south[1], meters: 750))
        XCTAssertEqual(DriveFollowCamera.bearing(from: turned.point, to: newTarget), 180, accuracy: 5)
    }

    @MainActor
    func testRoadMonitorLoadsLookAheadAndClearsOnReset() async throws {
        let index = try XCTUnwrap(HighwaySpeedLimits.bundled)
        let samples = fixes
        let last = try XCTUnwrap(samples.last)
        let reading = try XCTUnwrap(index.reading(fixes: samples))
        let monitor = DriveRoadMonitor(lookup: { _ in reading })
        let matched = expectation(description: "Road identified")
        let match = monitor.$currentReading.compactMap { $0 }.prefix(1).sink { _ in matched.fulfill() }
        monitor.update(samples[0], now: samples[0].timestamp)
        monitor.update(last, now: last.timestamp)
        await fulfillment(of: [matched], timeout: 2)
        XCTAssertNil(monitor.roadAhead)
        let ready = expectation(description: "Road geometry loaded")
        let preview = monitor.$roadAhead.compactMap { $0 }.prefix(1).sink { _ in ready.fulfill() }
        monitor.setLookAheadSeconds(30)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertNotNil(monitor.roadAhead?.project(last, meters: 420))
        monitor.setLookAheadSeconds(nil)
        XCTAssertNil(monitor.roadAhead)
        XCTAssertEqual(monitor.limit, reading.limit)
        match.cancel()
        preview.cancel()
    }

    func testBundledRoadCanRunBackwardsButStopsAtFork() throws {
        var data = Data("HPM1".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(4))
        for (x, y, u, v) in [(2000, 1000, 1000, 1000), (2000, 1000, 3000, 1000),
                             (3000, 1000, 4000, 1200), (3000, 1000, 4000, 800)] {
            append(UInt32(18000))
            append(Int16(x)); append(Int16(y)); append(Int16(u)); append(Int16(v))
            append(UInt16(1)); append(UInt8(3)); append(UInt8(30))
        }
        let index = try XCTUnwrap(HighwaySpeedLimits(data: data))
        let road = DriveRoadReading(point: DrivePoint(lat: 0.001, lon: 0.0015), timestamp: Date(),
            id: "hpms-1", kind: .local, limit: nil, heading: 90, isSectionLimit: true, sectionRoute: 1)
        let path = try XCTUnwrap(index.continuation(road: road, route: 1))
        XCTAssertEqual(path.shape.map(\.lon), [0.001, 0.002, 0.003])
    }

    func testExplicitLimitsAndUnsuitableRoadsAreNeverReplaced() throws {
        let posted = try lookup(limit: 25)
        XCTAssertEqual(posted.limit, 25 * 0.44704)
        XCTAssertFalse(posted.isSectionLimit)
        XCTAssertNotNil(posted.sectionRoute, "The camera can follow the highway even when the graph provides the sign")
        XCTAssertTrue(posted.learnable)
        XCTAssertNil(try lookup(limit: "unlimited").limit)
        XCTAssertNil(try lookup(use: "ramp").limit)
        XCTAssertNil(try lookup(roadClass: "service_other").limit)
    }

    func testSpeedZoneChangePreservesTheRoadButRequiresTwoSamplesForTheNewSign() throws {
        var data = Data("HPM1".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(2))
        for (x, mph) in [(1000, 55), (3000, 35)] {
            append(UInt32(18000))
            append(Int16(x)); append(Int16(1000))
            append(Int16(x + 2000)); append(Int16(1000))
            append(UInt16(1)); append(UInt8(3)); append(UInt8(mph))
        }
        let index = try XCTUnwrap(HighwaySpeedLimits(data: data))
        let samples = [0.0028, 0.0031, 0.0034].enumerated().map { i, lon in
            var fix = LocationFix(latitude: 0.001, longitude: lon, accuracy: 5, altitude: nil,
                                  timestamp: Date(timeIntervalSince1970: Double(i)))
            fix.course = 90
            fix.speed = 30
            return fix
        }
        let crossing = try XCTUnwrap(index.reading(fixes: Array(samples.prefix(2))))
        XCTAssertEqual(crossing.sectionRoute, 1)
        XCTAssertNil(crossing.limit)
        XCTAssertFalse(crossing.isSectionLimit)
        XCTAssertEqual(index.reading(fixes: samples)?.limit, 35 * 0.44704)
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
        let index = try XCTUnwrap(HighwaySpeedLimits(data: data))
        XCTAssertNotNil(index.reading(fixes: fixes))
        let fix = try XCTUnwrap(fixes.last)
        var road = DriveRoadReading(point: DrivePoint(lat: fix.latitude, lon: fix.longitude), timestamp: fix.timestamp,
                                    id: "primary", kind: .highway, limit: nil, heading: 181)
        XCTAssertEqual(index.reading(fixes: fixes, road: road, overture: true)?.limit, 30 * 0.44704)
        road.kind = .local
        XCTAssertNil(index.reading(fixes: fixes, road: road, overture: true),
                     "A local frontage street must not inherit a primary highway's sign")
        var serviceData = data
        serviceData[22] = 4
        let service = try XCTUnwrap(HighwaySpeedLimits(data: serviceData))
        XCTAssertNil(service.reading(fixes: fixes, road: road, overture: true))
        XCTAssertNil(service.reading(fixes: fixes, overture: true))
        road.kind = .service
        XCTAssertNil(index.reading(fixes: fixes, road: road, overture: true))
        XCTAssertEqual(service.reading(fixes: fixes, road: road, overture: true)?.limit, 30 * 0.44704)
        data[4] = 2
        segment(x: 7840, mph: 40)
        XCTAssertNil(try XCTUnwrap(HighwaySpeedLimits(data: data)).reading(fixes: fixes))
    }
}
