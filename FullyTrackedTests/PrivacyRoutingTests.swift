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
        XCTAssertLessThan(try XCTUnwrap(polygons[0].map { $0[0] }.min()), -87)
    }

    func testOnDevicePayloadAcceptsMoreThanFourteenCameras() throws {
        let points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41.01, lon: -87.01)]
        let camera = MappedCamera(id: "node/1", point: points[0], brand: "Flock", operatorName: "")
        let body = try PrivacyRouting.payload(points: points, options: DriveOptions(), cameras: Array(repeating: camera, count: 100))
        XCTAssertEqual((body["exclude_polygons"] as? [[[Double]]])?.count, 100)
        XCTAssertThrowsError(try PrivacyRouting.decodePolyline("_"))
    }

    func testSpatialIndexFindsAllCrossedCameraBuffersWithoutCameraCountLimit() throws {
        let cameras = (0..<40).map { index in
            MappedCamera(id: "camera-\(index)", point: DrivePoint(lat: 41, lon: -87 + Double(index) * 0.001), brand: "Flock", operatorName: "")
        }
        let index = try RouteCameraIndex(cameras: cameras)
        XCTAssertEqual(index.encounters([DrivePoint(lat: 41, lon: -87.01), DrivePoint(lat: 41, lon: -86.95)]).count, 40)
        XCTAssertTrue(index.encounters([DrivePoint(lat: 41.02, lon: -87.01), DrivePoint(lat: 41.02, lon: -86.95)]).isEmpty)
    }
}
