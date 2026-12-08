import Foundation
import XCTest
@testable import FullyTracked

final class TroyWeightedRoadGraphTests: XCTestCase {
    private struct PublicCamera: Decodable {
        var id: String
        var lat: Double
        var lon: Double
        var brand: String
        var directions: [Double]
    }

    func testFiveAndTenMinuteScoresWithThePublishedAlabamaMap() async throws {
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

        func route(_ locations: [DrivePoint], options: DriveOptions, exclusions: RouteFallbackPlanner.Exclusions) async throws -> [DriveRoute] {
            let request = try PrivacyRouting.payload(points: locations, options: options, cameras: exclusions.cameras,
                                                      roadPoints: exclusions.roads, roadCosts: exclusions.roadCosts)
            let response = try await OnDeviceRouter.shared.route(payload: request, points: locations)
            return try PrivacyRouting.decodeRoutes(response, options: options)
        }
        let baseline = try await route(points, options: DriveOptions(), exclusions: .init())
        let fastest = try XCTUnwrap(baseline.min { $0.seconds < $1.seconds })
        let baseCount = cameraIndex.encounters(fastest.shape).count
        XCTAssertEqual(baseCount, 5)

        var chosen: [DriveRoute] = []
        for price in [5, 10] {
            var pricedRouteFound = false
            let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: price)
            let result = try await RouteFallbackPlanner.search(points: points, requested: options,
                loadCameras: { _ in CameraLoad(points: cameras, source: "Public map fixture") },
                requestRoutes: { locations, applied, exclusions in
                    let candidates = try await route(locations, options: applied, exclusions: exclusions)
                    if !exclusions.roadCosts.isEmpty, candidates.contains(where: { cameraIndex.encounters($0.shape).count <= 2 }) {
                        pricedRouteFound = true
                    }
                    return candidates
                })
            let best = try XCTUnwrap(result.routes.first)
            XCTAssertTrue(pricedRouteFound, "The road search must produce a route with fewer cameras before final scoring")
            XCTAssertLessThanOrEqual(best.cameraEncounters, 2)
            XCTAssertLessThan(best.cameraAdjustedSeconds, fastest.seconds + Double(baseCount * price * 60))
            print("TROY_SCORE price=\(price) base=\(fastest.seconds)s/\(baseCount) best=\(best.seconds)s/\(best.cameraEncounters) adjusted=\(best.cameraAdjustedSeconds)s")
            chosen.append(best)
        }
        XCTAssertLessThanOrEqual(chosen[1].cameraEncounters, chosen[0].cameraEncounters)
        await OnDeviceRouter.shared.close()
    }
}
