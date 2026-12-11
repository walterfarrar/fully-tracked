import Foundation
import CoreLocation
import XCTest
@testable import FullyTracked

final class OnDeviceRoutingTests: XCTestCase {
    func testDownloadedGraphRoutesWithMoreThanFourteenExclusions() async throws {
        guard let fixture = Bundle(for: Self.self).url(forResource: "valhalla_tiles", withExtension: "tar") else {
            throw XCTSkip("Offline graph fixture is installed by the iOS routing verification workflow.")
        }
        let root = try OfflineRoadFiles.directory()
        let id = "test-andorra"
        let archive = root.appendingPathComponent("\(id).tar")
        let metadata = root.appendingPathComponent("\(id).json")
        let previous = UserDefaults.standard.string(forKey: OfflineRoadFiles.activeKey)
        await OnDeviceRouter.shared.close()
        try FileManager.default.copyItem(at: fixture, to: archive)
        let bytes = try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as! NSNumber
        let region = OfflineRoadRegion(id: id, name: "Test Andorra", format: 1, engineVersion: "3.9.2", version: "fixture",
            bytes: bytes.int64Value, sha256: try OfflineRoadFiles.hash(archive), url: URL(string: "https://example.com/test.tar")!,
            bounds: [1.3, 42.4, 1.8, 42.7], builtAt: "2026-12-05T00:00:00Z", attribution: "OpenStreetMap contributors")
        try JSONEncoder().encode(region).write(to: metadata)
        UserDefaults.standard.set(id, forKey: OfflineRoadFiles.activeKey)
        do {
            let points = [DrivePoint(lat: 42.5063, lon: 1.5218), DrivePoint(lat: 42.5086, lon: 1.5394)]
            let cameras = (0..<20).map { MappedCamera(id: "test-\($0)", point: DrivePoint(lat: 0, lon: Double($0) * 0.01), brand: "Test", operatorName: "", directions: [Double($0 * 15)]) }
            let payload = try PrivacyRouting.payload(points: points, options: DriveOptions(), cameras: cameras)
            let response = try await OnDeviceRouter.shared.route(payload: payload, points: points)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
            let trip = try XCTUnwrap(object["trip"] as? [String: Any])
            XCTAssertEqual(trip["status"] as? Int, 0)
            XCTAssertFalse((trip["legs"] as? [[String: Any]])?.isEmpty ?? true)
            let firstLeg = try XCTUnwrap((trip["legs"] as? [[String: Any]])?.first)
            let shape = try PrivacyRouting.decodePolyline(XCTUnwrap(firstLeg["shape"] as? String))
            // Exercise the pinned library's real trace_attributes API, not just
            // synthetic JSON. This known fixture includes posted speed limits.
            let details = try await OnDeviceRouter.shared.route(payload: DriveRoadMetadata.payload(shape: shape), points: shape, attributes: true)
            let roadSpans = try DriveRoadMetadata.decode(details, expected: shape)
            XCTAssertFalse(roadSpans.isEmpty, "The installed graph must expose road classes and routing speeds for navigation")
            XCTAssertTrue(roadSpans.allSatisfy { $0.routerSpeed > 0 && $0.end > $0.start })
            XCTAssertTrue(roadSpans.contains { $0.limit != nil }, "Known mapped limits must survive the real engine request and decoder")
            let samples = Array(shape.prefix(8)).enumerated().map { index, point in
                LocationFix(latitude: point.lat, longitude: point.lon, accuracy: 5, altitude: nil,
                            timestamp: Date().addingTimeInterval(Double(index)))
            }
            let liveData = try await OnDeviceRouter.shared.route(payload: DriveRoadMetadata.livePayload(fixes: samples), points: Array(shape.prefix(8)), attributes: true)
            let live = try DriveRoadMetadata.decodeLive(liveData, fix: samples[samples.count - 1])
            XCTAssertNotNil(live.limit, "Free drive must retrieve posted limits without a planned route")
            let decoded = try XCTUnwrap(PrivacyRouting.decodeRoutes(response, options: DriveOptions()).first)
            XCTAssertFalse(decoded.maneuvers.isEmpty, "Native routes must include positioned maneuvers for live guidance")
            // Exercise the complete fallback planner against the bundled C++
            // engine, including an exclusion around the origin's road.
            let originCamera = MappedCamera(id: "origin", point: shape[0], brand: "Test", operatorName: "")
            let fallback = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
                CameraLoad(points: [originCamera], source: "Test")
            }, requestRoutes: { received, applied, blocked in
                let body = try PrivacyRouting.payload(points: received, options: applied, cameras: blocked.cameras, roadPoints: blocked.roads)
                let data = try await OnDeviceRouter.shared.route(payload: body, points: received)
                return try PrivacyRouting.decodeRoutes(data, options: DriveOptions())
            })
            let best = try XCTUnwrap(fallback.routes.first)
            XCTAssertTrue(PrivacyRouting.reachesAnchors(best, points: points))
            let encounters = try RouteCameraIndex(cameras: [originCamera]).encounters(best.shape).count
            XCTAssertEqual(best.cameraEncounters, encounters)
            XCTAssertEqual(best.isFallback, encounters > 0 || best.usesTolls || best.usesUnpaved)
            var via = shape[shape.count / 2]; via.isDragged = true
            let anchoredPoints = [points[0], via, points[1]]
            let anchoredRequest = try PrivacyRouting.payload(points: anchoredPoints, options: DriveOptions(), cameras: [])
            let anchoredData = try await OnDeviceRouter.shared.route(payload: anchoredRequest, points: anchoredPoints)
            let anchoredObject = try XCTUnwrap(JSONSerialization.jsonObject(with: anchoredData) as? [String: Any])
            let anchoredTrip = try XCTUnwrap(anchoredObject["trip"] as? [String: Any])
            let legs = try XCTUnwrap(anchoredTrip["legs"] as? [[String: Any]])
            let shapes = try legs.map { try PrivacyRouting.decodePolyline(XCTUnwrap($0["shape"] as? String)) }
            let route = DriveRoute(shape: shapes.flatMap { $0 }, legs: shapes, instructions: [], miles: 0, seconds: 0, roadWarning: false)
            XCTAssertEqual(shapes.count, 2, "A dropped via must be a real leg boundary")
            XCTAssertTrue(PrivacyRouting.reachesAnchors(route, points: anchoredPoints), "The downloaded graph must route through the actual drop")
            // A finger can be held in open ground rather than exactly on the
            // road. Find an off-road sample using only this public test map.
            var checkedOffRoadSample = false
            let noAvoidance = DriveOptions(avoidCameras: false, avoidTolls: false, avoidDirt: false)
            for latitudeOffset in [0.003, -0.003, 0.006] {
                let finger = DrivePoint(lat: via.lat + latitudeOffset, lon: via.lon, isDragged: true)
                let requested = [points[0], finger, points[1]]
                let body = try PrivacyRouting.payload(points: requested, options: noAvoidance, cameras: [])
                let data = try await OnDeviceRouter.shared.route(payload: body, points: requested)
                let result = try XCTUnwrap(PrivacyRouting.decodeRoutes(data, options: noAvoidance).first)
                let snapped = try XCTUnwrap(PrivacyRouting.snappedPoints(for: result, requested: requested))
                let separation = CLLocation(latitude: finger.lat, longitude: finger.lon).distance(from:
                    CLLocation(latitude: snapped[1].lat, longitude: snapped[1].lon))
                if separation > 30.5 {
                    XCTAssertEqual(result.legs.count, 2)
                    XCTAssertLessThan(separation, PrivacyRouting.draggedRoadSearchDistance)
                    XCTAssertEqual(snapped[1].lat, result.legs[0].last?.lat)
                    XCTAssertEqual(snapped[1].lon, result.legs[1].first?.lon)
                    checkedOffRoadSample = true
                    break
                }
            }
            XCTAssertTrue(checkedOffRoadSample, "Verify a real graph snap beyond the old 30 m limit")
        } catch {
            await cleanup(archive: archive, metadata: metadata, previous: previous)
            throw error
        }
        await cleanup(archive: archive, metadata: metadata, previous: previous)
    }

    private func cleanup(archive: URL, metadata: URL, previous: String?) async {
        await OnDeviceRouter.shared.close()
        try? FileManager.default.removeItem(at: archive)
        try? FileManager.default.removeItem(at: metadata)
        UserDefaults.standard.set(previous, forKey: OfflineRoadFiles.activeKey)
    }

    func testRegionMetadataRejectsInvalidPathsAndIncompatibleDownloads() {
        var region = OfflineRoadRegion(id: "alabama", name: "Alabama", format: 1, engineVersion: "3.9.2", version: "v1",
            bytes: 1024, sha256: String(repeating: "a", count: 64), url: URL(string: "https://example.com/roads.tar")!,
            bounds: [-88.5, 30.1, -84.8, 35.1], builtAt: "2026-12-05T00:00:00Z", attribution: "OSM")
        XCTAssertTrue(region.valid)
        XCTAssertTrue(region.contains(DrivePoint(lat: 32.37, lon: -86.3)))
        XCTAssertFalse(region.contains(DrivePoint(lat: 40, lon: -86.3)))
        region.id = "../outside"
        XCTAssertFalse(region.valid)
        region.id = "alabama"; region.engineVersion = "incompatible"
        XCTAssertFalse(region.valid)
    }
}
