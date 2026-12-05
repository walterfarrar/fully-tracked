import XCTest
@testable import FullyTracked

final class PrivacyRoutingTests: XCTestCase {
    func testCameraBufferCatchesCrossingBetweenShapeVertices() throws {
        let box = try CameraBounds(points: [DrivePoint(lat: 41, lon: -87)], padding: 80)
        XCTAssertTrue(box.intersects(DrivePoint(lat: 41, lon: -87.01), DrivePoint(lat: 41, lon: -86.99)))
        XCTAssertFalse(box.intersects(DrivePoint(lat: 41.01, lon: -87.01), DrivePoint(lat: 41.01, lon: -86.99)))
    }

    func testRoadOptionsAndCameraPolygonAreSentToRouter() throws {
        let points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41.01, lon: -87.01)]
        let camera = MappedCamera(id: "node/1", point: points[0], brand: "Flock", operatorName: "")
        let body = try PrivacyRouting.payload(points: points, options: DriveOptions(), cameras: [camera])
        let costing = try XCTUnwrap(body["costing_options"] as? [String: [String: Bool]])
        XCTAssertEqual(costing["auto"]?["exclude_tolls"], true)
        XCTAssertEqual(costing["auto"]?["exclude_unpaved"], true)
        let polygons = try XCTUnwrap(body["exclude_polygons"] as? [[[Double]]])
        XCTAssertEqual(polygons[0].first, polygons[0].last)
        XCTAssertLessThan(polygons[0][0][0], -87)
    }

    func testCameraLimitFailsInsteadOfSilentlyDroppingCameras() throws {
        let points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41.01, lon: -87.01)]
        let camera = MappedCamera(id: "node/1", point: points[0], brand: "Flock", operatorName: "")
        XCTAssertThrowsError(try PrivacyRouting.payload(points: points, options: DriveOptions(), cameras: Array(repeating: camera, count: 15)))
        XCTAssertThrowsError(try PrivacyRouting.decodePolyline("_"))
    }
}
