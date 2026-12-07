import XCTest
@testable import FullyTracked

final class CameraAvoidanceZoneTests: XCTestCase {
    private let origin = DrivePoint(lat: 41, lon: -87)
    private func point(_ east: Double, _ north: Double) -> DrivePoint {
        DrivePoint(lat: origin.lat + north / 111_320, lon: origin.lon + east / (111_320 * cos(origin.lat * .pi / 180)))
    }
    private func camera(_ headings: [Double] = []) -> MappedCamera {
        MappedCamera(id: "test", point: origin, brand: "Test", operatorName: "", directions: headings)
    }

    func testNorthFacingCameraCountsCrossingAheadButNotBehind() throws {
        let index = try RouteCameraIndex(cameras: [camera([0])])
        XCTAssertEqual(index.encounters([point(-100, 40), point(100, 40)]).count, 1)
        XCTAssertTrue(index.encounters([point(-100, -40), point(100, -40)]).isEmpty)
        XCTAssertEqual(index.encounters([point(0, -100), point(0, 100)]).count, 1)
    }

    func testRoadBesideCameraOutsideConeIsNotCountedOrBlocked() throws {
        let directional = try RouteCameraIndex(cameras: [camera([0])])
        let alongside = [point(35, 5), point(65, 5)]
        XCTAssertTrue(directional.encounters(alongside).isEmpty, "Facing a camera's broad half-circle does not mean entering its cone")
        XCTAssertTrue(directional.exclusionPoints(alongside).isEmpty)
        let unknown = try RouteCameraIndex(cameras: [camera()])
        XCTAssertEqual(unknown.encounters(alongside).count, 1, "Missing aim must retain a full buffer")
    }

    func testUnknownAimKeepsAllDirectionsButDoesNotCountSquareCorners() throws {
        let index = try RouteCameraIndex(cameras: [camera()])
        XCTAssertEqual(index.encounters([point(-100, -40), point(100, -40)]).count, 1)
        XCTAssertTrue(index.encounters([point(70, 70), point(75, 75)]).isEmpty)
        XCTAssertTrue(index.encounters([point(-100, 81), point(100, 81)]).isEmpty)
    }

    func testAllMappedHeadingsAreCountedAndNorthIsNotMissingData() throws {
        let index = try RouteCameraIndex(cameras: [camera([0, 180])])
        XCTAssertEqual(index.encounters([point(-100, 40), point(100, 40)]).count, 1)
        XCTAssertEqual(index.encounters([point(-100, -40), point(100, -40)]).count, 1)
        let north = CameraAvoidanceZone(camera: camera([360]))
        XCTAssertFalse(north.intersects(point(-100, -40), point(100, -40)))
        let invalid = CameraAvoidanceZone(camera: camera([.nan]))
        XCTAssertTrue(invalid.intersects(point(-100, -40), point(100, -40)))
    }

    func testEveryRouteSegmentIsCheckedEvenWhenClosestPassIsBehindCamera() throws {
        let index = try RouteCameraIndex(cameras: [camera([90])])
        let route = [point(-5, -100), point(-5, 100), point(40, 100), point(40, -100)]
        XCTAssertEqual(index.encounters(route).count, 1, "An early pass behind a camera must not hide a later pass in front")
    }

    func testPayloadAndVerificationUseExactlyTheSameFootprints() throws {
        let mapped = camera([0, 233])
        let payload = try PrivacyRouting.payload(points: [point(-200, 0), point(200, 0)], options: DriveOptions(), cameras: [mapped])
        let rings = try XCTUnwrap(payload["exclude_polygons"] as? [[[Double]]])
        XCTAssertEqual(rings, CameraAvoidanceZone(camera: mapped).rings)
        XCTAssertEqual(rings.count, 2)
        XCTAssertTrue(rings.allSatisfy { $0.first == $0.last })
        let aim = CameraAim(id: mapped.id, lat: origin.lat, lon: origin.lon, directions: mapped.directions)
        let displayed = CameraAimCone.make(from: aim).map { cone in cone.coordinates.map { [$0.longitude, $0.latitude] } }
        XCTAssertEqual(displayed, rings, "Displayed cones, route counting and routing exclusions must not drift apart")
    }

    func testRoadExclusionIsOnTheRouteInsideFacingZone() throws {
        let index = try RouteCameraIndex(cameras: [camera([0])])
        let cuts = index.exclusionPoints([point(-200, 40), point(200, 40)])
        let cut = try XCTUnwrap(cuts.first)
        XCTAssertEqual(cuts.count, 1)
        XCTAssertEqual(cut.lat, point(0, 40).lat, accuracy: 0.00000001)
        XCTAssertTrue(CameraAvoidanceZone(camera: camera([0])).intersects(cut, cut))
        XCTAssertTrue(index.exclusionPoints([point(-200, -40), point(200, -40)]).isEmpty)
        let payload = try PrivacyRouting.payload(points: [point(-200, 40), point(200, 40)], options: DriveOptions(), cameras: [], roadPoints: cuts)
        let locations = try XCTUnwrap(payload["exclude_locations"] as? [[String: Any]])
        XCTAssertEqual(locations[0]["lat"] as? Double, cut.lat)
        XCTAssertEqual(locations[0]["search_cutoff"] as? Int, 10)
        let disabled = try PrivacyRouting.payload(points: [origin, point(200, 0)], options: DriveOptions(avoidCameras: false), cameras: [camera()], roadPoints: cuts)
        XCTAssertTrue((disabled["exclude_locations"] as? [[String: Any]])?.isEmpty == true)
    }

    func testQuantizedTilePositionsMergeAllNearbyHeadingsWithoutGuessingOthers() throws {
        let nearby = point(2, 1), far = point(20, 0)
        let aims = [CameraAim(id: "a", lat: nearby.lat, lon: nearby.lon, directions: [0, 233]),
                    CameraAim(id: "b", lat: origin.lat, lon: origin.lon, directions: [0, 90]),
                    CameraAim(id: "far", lat: far.lat, lon: far.lon, directions: [180])]
        let enriched = CameraAimTiles.applying(aims: aims, to: [camera()])
        XCTAssertEqual(enriched[0].directions, [0, 90, 233])
        XCTAssertEqual(CameraAimTiles.applying(aims: aims, to: [camera([270])])[0].directions, [270])
        XCTAssertTrue(CameraAimTiles.applying(aims: [], to: [camera()])[0].directions.isEmpty)
    }

    func testPlannerResolvesAimBeforeRejectingRoute() async throws {
        let start = point(-200, -40), end = point(200, -40)
        let route = DriveRoute(shape: [start, end], legs: [[start, end]], instructions: [], miles: 1, seconds: 60, roadWarning: false)
        var lookups = 0
        let result = try await RouteFallbackPlanner.search(points: [start, end], requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [self.camera()], source: "Test")
        }, loadDirections: { cameras in
            lookups += 1
            return cameras.map { camera in var camera = camera; camera.directions = [0]; return camera }
        }, requestRoutes: { _, _, blocked in
            XCTAssertTrue(blocked.isEmpty)
            return [route]
        })
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(result.routes.first?.cameraEncounters, 0)
        XCTAssertEqual(result.routes.first?.isFallback, false)
        XCTAssertEqual(result.cameras.first?.directions, [0])
    }

    func testMissingDirectionTilesNeverMakeCameraDisappear() async throws {
        let start = point(-200, -40), end = point(200, -40)
        let route = DriveRoute(shape: [start, end], legs: [[start, end]], instructions: [], miles: 1, seconds: 60, roadWarning: false)
        let result = try await RouteFallbackPlanner.search(points: [start, end], requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [self.camera()], source: "Test")
        }, loadDirections: { _ in throw RoutingFailure("Offline without detail tiles") }, requestRoutes: { _, _, _ in [route] })
        XCTAssertEqual(result.routes.first?.cameraEncounters, 1)
        XCTAssertEqual(result.routes.first?.isFallback, true)
        XCTAssertTrue(result.cameras[0].directions.isEmpty)
    }
}
