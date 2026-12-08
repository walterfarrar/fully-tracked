import Foundation
import XCTest
@testable import FullyTracked

final class AlabamaLocalDetourTests: XCTestCase {
    private struct PublicCamera: Decodable {
        var id: String
        var lat: Double
        var lon: Double
        var brand: String
        var directions: [Double]
    }

    func testLocalBypassKeepsPellAndReducesTheWholeTripScore() async throws {
        let map = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "alabama-roads", withExtension: "tar"))
        let cameraFile = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "troy-public-cameras", withExtension: "json"))
        let cameras = try JSONDecoder().decode([PublicCamera].self, from: Data(contentsOf: cameraFile)).map {
            MappedCamera(id: $0.id, point: DrivePoint(lat: $0.lat, lon: $0.lon), brand: $0.brand, operatorName: "", directions: $0.directions)
        }
        let cameraIndex = try RouteCameraIndex(cameras: cameras)
        let root = try OfflineRoadFiles.directory()
        let region = OfflineRoadRegion(id: "test-alabama", name: "Test Alabama", format: 1,
            engineVersion: "3.9.2", version: "roads-alabama-47567294222", bytes: 274_032_640,
            sha256: "284e360328aadb0663f15343320e767102b3f52e1906a9813b8f1b1261dd1d7d",
            url: URL(string: "https://github.com/walterfarrar/fully-tracked/releases/download/roads-alabama-47567294222/alabama-roads.tar")!,
            bounds: [-88.5, 30.1, -84.8, 35.1], builtAt: "2026-12-05T20:47:45Z", attribution: "OpenStreetMap contributors")
        let archive = root.appendingPathComponent("\(region.id).tar")
        let metadata = root.appendingPathComponent("\(region.id).json")
        let previous = UserDefaults.standard.string(forKey: OfflineRoadFiles.activeKey)
        try FileManager.default.copyItem(at: map, to: archive)
        defer {
            UserDefaults.standard.set(previous, forKey: OfflineRoadFiles.activeKey)
            try? FileManager.default.removeItem(at: archive)
            try? FileManager.default.removeItem(at: metadata)
        }
        try JSONEncoder().encode(region).write(to: metadata)
        UserDefaults.standard.set(region.id, forKey: OfflineRoadFiles.activeKey)
        let points = [DrivePoint(lat: 31.72425, lon: -86.17762), DrivePoint(lat: 31.7973794, lon: -85.9513392)]
        let pell = DrivePoint(lat: 31.795445, lon: -85.95434, isSteering: true)
        let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5)
        func route(_ stops: [DrivePoint], _ applied: DriveOptions, _ blocked: RouteFallbackPlanner.Exclusions) async throws -> [DriveRoute] {
            let request = try PrivacyRouting.payload(points: stops, options: applied, cameras: blocked.cameras,
                                                     roadPoints: blocked.roads, roadCosts: blocked.roadCosts)
            let data = try await OnDeviceRouter.shared.route(payload: request, points: stops)
            return try PrivacyRouting.decodeRoutes(data, options: applied)
        }
        let baseline = try await route([points[0], pell, points[1]], options, .init())
        let raw = try XCTUnwrap(baseline.first)
        let seed = try XCTUnwrap(RouteFallbackPlanner.collapsingSteering(raw, originalIndices: [0, 2], requested: points))
        let originalCameras = cameraIndex.encounters(seed.shape)
        XCTAssertEqual(originalCameras.count, 2)
        let result = try await RouteFallbackPlanner.search(points: points, requested: options, loadCameras: { _ in
            CameraLoad(points: cameras, source: "Published camera fixture")
        }, requestRoutes: { stops, applied, blocked in
            if stops == points, blocked.isEmpty { return [seed] }
            guard stops.count == 2, stops.allSatisfy(\.isSteering) else { return [] }
            return try await route(stops, applied, blocked)
        }, matchTrace: { legs, applied in
            let request = try PrivacyRouting.tracePayload(legs: legs, options: applied)
            let data = try await OnDeviceRouter.shared.route(payload: request, points: legs.flatMap { $0 }, matchingTrace: true)
            return try XCTUnwrap(PrivacyRouting.decodeRoutes(data, options: applied).first)
        })
        let best = try XCTUnwrap(result.routes.first)
        let hit = try XCTUnwrap(cameraIndex.encounters(best.shape).first)
        print("ALABAMA_LOCAL base=\(seed.seconds)s/\(originalCameras.count) best=\(best.seconds)s/\(best.cameraEncounters)")
        XCTAssertEqual(best.cameraEncounters, 1)
        XCTAssertEqual(hit.directions, [33, 278])
        XCTAssertEqual(best.seconds - seed.seconds, 77.5, accuracy: 3)
        for street in ["West Walnut Street", "Dean Street", "Pell Avenue"] {
            XCTAssertTrue(best.instructions.contains { $0.contains(street) }, "\(street) should be in the resulting trip.")
        }
        XCTAssertLessThan(best.cameraAdjustedSeconds, seed.seconds + 600)
        await OnDeviceRouter.shared.close()
    }
}
