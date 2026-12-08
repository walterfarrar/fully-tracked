import Foundation
import XCTest
@testable import FullyTracked

final class MontgomeryRoadGraphTests: XCTestCase {
    func testNearbyProbeRoutesAroundMontgomeryOnThePublishedAlabamaMap() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "alabama-roads", withExtension: "tar"))
        let folder = try OfflineRoadFiles.directory()
        let region = OfflineRoadRegion(id: "test-alabama", name: "Test Alabama", format: 1,
            engineVersion: "3.9.2", version: "roads-alabama-47567294222", bytes: 274_032_640,
            sha256: "284e360328aadb0663f15343320e767102b3f52e1906a9813b8f1b1261dd1d7d",
            url: URL(string: "https://github.com/walterfarrar/fully-tracked/releases/download/roads-alabama-47567294222/alabama-roads.tar")!,
            bounds: [-88.5, 30.1, -84.8, 35.1], builtAt: "2026-12-05T20:47:45Z", attribution: "OpenStreetMap contributors")
        let archive = folder.appendingPathComponent("\(region.id).tar")
        let metadata = folder.appendingPathComponent("\(region.id).json")
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: OfflineRoadFiles.activeKey)
        try FileManager.default.copyItem(at: fixture, to: archive)
        defer {
            defaults.set(previous, forKey: OfflineRoadFiles.activeKey)
            try? FileManager.default.removeItem(at: archive)
            try? FileManager.default.removeItem(at: metadata)
        }
        try JSONEncoder().encode(region).write(to: metadata)
        defaults.set(region.id, forKey: OfflineRoadFiles.activeKey)
        let points = [DrivePoint(lat: 31.8058223, lon: -85.9864593), DrivePoint(lat: 31.8037793, lon: -85.9799102)]
        let camera = MappedCamera(id: "mapped-montgomery", point: DrivePoint(lat: 31.805207, lon: -85.984889),
                                  brand: "Flock Safety", operatorName: "", directions: [101])
        let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 10)
        let baselineBody = try PrivacyRouting.payload(points: points, options: options, cameras: [])
        let baselineData = try await OnDeviceRouter.shared.route(payload: baselineBody, points: points)
        let baseline = try XCTUnwrap(PrivacyRouting.decodeRoutes(baselineData, options: options).first)
        let cameraIndex = try RouteCameraIndex(cameras: [camera])
        XCTAssertEqual(cameraIndex.encounters(baseline.shape).map(\.id), [camera.id])
        let result = try await RouteFallbackPlanner.search(points: points, requested: options,
            loadCameras: { _ in CameraLoad(points: [camera], source: "Test") },
            requestRoutes: { locations, applied, exclusions in
                // Isolate the backup path the production code uses when the
                // longer trip's whole-edge requests fail to offer the bypass.
                guard exclusions.isEmpty else { throw RoutingFailure("Exercise nearby road probes") }
                let body = try PrivacyRouting.payload(points: locations, options: applied, cameras: [])
                let data = try await OnDeviceRouter.shared.route(payload: body, points: locations)
                return try PrivacyRouting.decodeRoutes(data, options: applied)
            })
        let best = try XCTUnwrap(result.routes.first)
        print("MONTGOMERY_GRAPH baseline=\(baseline.seconds)s bypass=\(best.seconds)s cameras=\(best.cameraEncounters)")
        XCTAssertEqual(best.cameraEncounters, 0)
        XCTAssertLessThan(best.seconds - baseline.seconds, 120)
        XCTAssertTrue(best.instructions.contains { $0.contains("West Walnut Street") })
        XCTAssertTrue(best.instructions.contains { $0.contains("Dean Street") })
        XCTAssertEqual(best.legs.count, 1)
        await OnDeviceRouter.shared.close()
    }
}
