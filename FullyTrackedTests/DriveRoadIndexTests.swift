import XCTest
@testable import FullyTracked

final class DriveRoadIndexTests: XCTestCase {
    // Public Alabama OpenStreetMap geometry, December 2026.
    func testMappedLoopRampBendsBackInsteadOfProjectingEast() throws {
        let index = try XCTUnwrap(DriveRoadIndex.bundled)
        let start = DrivePoint(lat: 32.362431, lon: -86.216670)
        let road = DriveRoadReading(point: start, timestamp: Date(), id: "ramp", kind: .interstate,
                                    limit: nil, heading: 92, learnable: false, wayID: 7926867, isRamp: true)
        let path = try XCTUnwrap(index.continuation(road: road, meters: 650))
        XCTAssertTrue(path.matches(road))
        XCTAssertTrue(path.shape.contains(DrivePoint(lat: 32.361275, lon: -86.213151)))
        XCTAssertTrue(path.shape.contains(DrivePoint(lat: 32.361866, lon: -86.213882)))
        var fix = LocationFix(latitude: start.lat, longitude: start.lon, accuracy: 4, altitude: nil, timestamp: road.timestamp)
        fix.speed = 8
        fix.course = 92
        let target = try XCTUnwrap(path.cameraTarget(fix, meters: 480))
        XCTAssertLessThan(target.lat, 32.3616)
        XCTAssertLessThan(target.lon, -86.2131)
        var reverse = road
        reverse.heading = 272
        XCTAssertNil(index.continuation(road: reverse, meters: 650))
    }

    func testLoopRampKeepsProgressThroughStaleCourseAndFiveSecondGPSGap() throws {
        let index = try XCTUnwrap(DriveRoadIndex.bundled)
        let start = DrivePoint(lat: 32.362448, lon: -86.217640)
        let road = DriveRoadReading(point: start, timestamp: Date(), id: "loop", kind: .interstate,
                                    limit: nil, heading: 91, wayID: 7926867)
        let path = try XCTUnwrap(index.continuation(road: road, meters: 650))
        XCTAssertGreaterThan(try XCTUnwrap(path.distances.last), 700)
        func position(_ meters: Double) throws -> DrivePoint {
            try XCTUnwrap(DriveGeometry.point(at: meters, shape: path.shape, distances: path.distances))
        }
        var fix = LocationFix(latitude: start.lat, longitude: start.lon, accuracy: 4, altitude: nil,
                              timestamp: road.timestamp)
        fix.speed = 8
        fix.course = 91 // Even if the course sticks east through the entire loop.
        var track = try XCTUnwrap(DriveRoadTrack(path: path, fix: fix))
        for second in 1...87 {
            let weak = (45...49).contains(second)
            let sample = try position(Double(second * 8))
            fix.timestamp = road.timestamp.addingTimeInterval(Double(second))
            fix.accuracy = weak ? 90 : 4
            fix.latitude = sample.lat + (weak ? 0.0007 : 0)
            fix.longitude = sample.lon
            XCTAssertTrue(track.advance(fix))
            let distance = Double((weak ? min(47, second) : second) * 8)
            XCTAssertEqual(track.progress, distance, accuracy: 0.01)
            let preview = try XCTUnwrap(track.cameraPreview(at: fix.timestamp, seconds: 60))
            let ghost = try XCTUnwrap(preview.target)
            XCTAssertLessThan(LocalRouteRefinement.distance(ghost, try position(distance + 480)), 0.01)
        }
    }

    func testMappedDirtAndResidentialLimitsRequireAgreement() throws {
        let index = try XCTUnwrap(DriveRoadIndex.bundled)
        let examples: [(Double, Double, Double, Double, DriveRoadKind, Double)] = [
            (30.4564, -88.128038, -0.0002, 181, .dirt, 20),
            (31.7831, -85.590492, 0.0002, 4, .neighborhood, 45)
        ]
        for (lat, lon, dy, heading, kind, mph) in examples {
            var first = LocationFix(latitude: lat, longitude: lon, accuracy: 4, altitude: nil, timestamp: Date())
            first.course = heading
            first.speed = 10
            var second = first
            second.latitude += dy
            second.timestamp = first.timestamp.addingTimeInterval(2)
            XCTAssertNil(index.reading(fixes: [first])?.limit)
            let road = try XCTUnwrap(index.reading(fixes: [first, second]))
            XCTAssertEqual(road.kind, kind)
            XCTAssertEqual(road.limit, mph * 0.44704)
            XCTAssertEqual(road.source, .osm)
            XCTAssertFalse(road.learnable)
            XCTAssertNotNil(index.continuation(road: road, meters: 600))
            XCTAssertNil(index.postedMPH(fixes: [first, second], way: 1))
        }
    }

    func testStayOnMainRoadPastExitAndStopAtT() {
        typealias Edge = DriveRoadIndex.Edge
        let a = DrivePoint(lat: 0, lon: 0), b = DrivePoint(lat: 0, lon: 0.001)
        let c = DrivePoint(lat: 0, lon: 0.002)
        let main = Edge(a: a, b: b, way: 1, flags: 0, mph: 0)
        let ahead = Edge(a: b, b: c, way: 2, flags: 0, mph: 0)
        let ramp = Edge(a: b, b: DrivePoint(lat: 0.0001, lon: 0.002), way: 3, flags: 8, mph: 0)
        let left = Edge(a: c, b: DrivePoint(lat: 0.001, lon: 0.002), way: 4, flags: 3, mph: 0)
        let right = Edge(a: c, b: DrivePoint(lat: -0.001, lon: 0.002), way: 5, flags: 3, mph: 0)
        let road = DriveRoadReading(point: a, timestamp: Date(), id: "1", kind: .highway, limit: nil, heading: 90)
        let path = DriveRoadIndex.walk(from: main, road: road, meters: 900) { point in
            point == b ? [ramp, ahead] : [left, right]
        }
        XCTAssertEqual(path.shape, [a, b, c])
    }
}
