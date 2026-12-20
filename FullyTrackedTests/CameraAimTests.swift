import CoreLocation
import MapKit
import XCTest
@testable import FullyTracked

final class CameraAimTests: XCTestCase {
    // An MVT cameras layer: multi-heading [0,90], numeric north, cardinal NW,
    // and an unknown direction. Generated independently of the tile decoder.
    private let fixture = "GqMBCgdjYW1lcmFzEg8SBAAAAQEYASIFCYAggCASDRICAgIYASIFCYAggCASDRICAwMYASIFCYAggCASDRICAQQYASIFCYAggCAaBW9zbUlkGgpkaXJlY3Rpb25zGglkaXJlY3Rpb24aEWRpcmVjdGlvbkNhcmRpbmFsIgUKAzEyMyIICgZbMCw5MF0iAigAIgQKAk5XIgkKB3Vua25vd24ogCB4Ag=="

    func testBundledReaderDecodesMultipleHeadingsAndPreservesNorth() async throws {
        let data = try XCTUnwrap(Data(base64Encoded: fixture))
        let aims = try await CameraAimTiles.shared.decodeTile(data, z: 12, x: 1066, y: 1658, country: "us")
        XCTAssertEqual(aims.count, 3, "Unknown direction must not produce an invented cone")
        XCTAssertEqual(aims[0].id, "us:node/123")
        XCTAssertEqual(aims.map(\.directions), [[0, 90], [0], [315]])
        XCTAssertEqual(aims[0].lon, -86.2646484375, accuracy: 0.0000001)
        XCTAssertTrue((32...33).contains(aims[0].lat))
    }

    func testMalformedDirectionTileFailsAndEmptyTileIsValid() async throws {
        do {
            _ = try await CameraAimTiles.shared.decodeTile(Data([26, 100, 0]), z: 12, x: 1066, y: 1658, country: "us")
            XCTFail("Truncated tiles must fail instead of inventing directions")
        } catch { }
        let aims = try await CameraAimTiles.shared.decodeTile(Data(), z: 12, x: 1066, y: 1658, country: "us")
        XCTAssertTrue(aims.isEmpty, "A failed parse must not poison the shared reader")
    }

    func testConesFaceRecordedAimWithGeographicRadius() throws {
        let aim = CameraAim(id: "node/1", lat: 32.36, lon: -86.3, directions: [0, 90])
        let cones = CameraAimCone.make(from: aim)
        XCTAssertEqual(cones.count, 2)
        XCTAssertNotEqual(cones[0].id, cones[1].id)
        XCTAssertGreaterThan(cones[0].coordinates.count, 3)
        let middle = cones[0].coordinates.count / 2
        XCTAssertGreaterThan(cones[0].coordinates[middle].latitude, aim.lat)
        XCTAssertEqual(cones[0].coordinates[middle].longitude, aim.lon, accuracy: 0.00000001)
        XCTAssertGreaterThan(cones[1].coordinates[middle].longitude, aim.lon)
        let origin = CLLocation(latitude: aim.lat, longitude: aim.lon)
        for point in cones[0].coordinates.dropFirst().dropLast() {
            XCTAssertEqual(origin.distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude)), 80, accuracy: 0.4)
        }
        XCTAssertTrue(CameraAimCone.make(from: CameraAim(id: "unknown", lat: 32, lon: -86, directions: [])).isEmpty)
    }

    @MainActor func testHidingAimCancelsPendingLoadWithoutChangingRouteOptions() {
        let model = PrivacyMapModel()
        let region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 32.36, longitude: -86.3), span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))
        model.updateCameraAim(in: region)
        model.showCameraAim = false
        model.updateCameraAim(in: region)
        XCTAssertTrue(model.cameraAimCones.isEmpty)
        XCTAssertTrue(model.options.avoidCameras)
        XCTAssertTrue(model.showCameras)
    }

    func testHeadingMatchesAcrossLatitudeBandsStillUseExactDistance() {
        let camera = MappedCamera(id: "one", point: DrivePoint(lat: -0.000001, lon: 10), brand: "", operatorName: "")
        let aims = [
            CameraAim(id: "a", lat: 0.000001, lon: 10, directions: [360, 90]),
            CameraAim(id: "b", lat: -0.00002, lon: 10, directions: [90, 180]),
            CameraAim(id: "c", lat: 0.00008, lon: 10, directions: [270]),
            CameraAim(id: "d", lat: 0.001, lon: 10, directions: [45])
        ]
        let result = CameraAimTiles.applying(aims: aims, to: [camera])
        XCTAssertEqual(result.first?.directions, [0, 90, 180])
    }

    func testContinuousGPSWithinSameDetailTilesReusesCoverageKey() {
        let span = MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
        let original = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 32.36, longitude: -86.3), span: span)
        let fix = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 32.36001, longitude: -86.30001), span: span)
        let moved = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 32.46, longitude: -86.4), span: span)
        XCTAssertEqual(CameraAimTiles.coverageKey(in: original), CameraAimTiles.coverageKey(in: fix))
        XCTAssertNotEqual(CameraAimTiles.coverageKey(in: original), CameraAimTiles.coverageKey(in: moved))
    }
}
