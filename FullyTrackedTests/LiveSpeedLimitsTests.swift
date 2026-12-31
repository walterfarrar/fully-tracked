import XCTest
@testable import FullyTracked

final class LiveSpeedLimitsTests: XCTestCase {
    private func fixes() -> [LocationFix] {
        [40.74520, 40.74545].enumerated().map { index, latitude in
            var fix = LocationFix(latitude: latitude, longitude: -73.991, accuracy: 4,
                                  altitude: nil, timestamp: Date(timeIntervalSince1970: Double(index * 3)))
            fix.speed = 10
            fix.course = 0
            return fix
        }
    }

    private func street(id: String = "123", speed: String? = "25 mph", lon: Double = -73.991) -> String {
        let tag = speed.map { "\"\($0)\"" } ?? "null"
        return """
        {"attributes":{"osm_id2":"\(id)","highway":"residential","maxspeed":\(tag),"oneway":"yes"},
         "geometry":{"paths":[[[\(lon),40.745],[\(lon),40.746]]]}}
        """
    }

    private func osm(_ features: [String]) -> Data {
        Data("{\"features\":[\(features.joined(separator: ","))]}".utf8)
    }

    private var federal: Data {
        Data("""
        [{"stateid":"36","route_id":"local","f_system":"7","speed_limit":"30",
          "line":{"type":"LineString","coordinates":[[-73.991,40.745],[-73.991,40.746]]}}]
        """.utf8)
    }

    func testAreaRequestsUseFixedBoundsAndCoverDistantStates() throws {
        let a = try XCTUnwrap(SpeedArea(DrivePoint(lat: 40.74521, lon: -73.99111)))
        let b = try XCTUnwrap(SpeedArea(DrivePoint(lat: 40.74611, lon: -73.99181)))
        for feed in SpeedArea.Feed.allCases {
            XCTAssertEqual(a.url(feed), b.url(feed))
            XCTAssertEqual(a.url(feed).scheme, "https")
            XCTAssertFalse(a.url(feed).absoluteString.contains("40.74521"))
        }
        XCTAssertNotNil(SpeedArea(DrivePoint(lat: 61.2, lon: -149.9)))
        XCTAssertNotNil(SpeedArea(DrivePoint(lat: 21.3, lon: -157.8)))
        XCTAssertNil(SpeedArea(DrivePoint(lat: 51.5, lon: -0.1)))
    }

    func testMatchingRejectsParallelRoadsWeakFixesAndContraflow() throws {
        let roads = try SpeedRoads(osm([street()]), feed: .osm)
        var samples = fixes()
        XCTAssertEqual(roads.match(samples)?.mph, 25)
        XCTAssertNil(roads.match([samples[0]]))
        let parallel = try SpeedRoads(osm([street(), street(id: "124", speed: nil, lon: -73.99104)]), feed: .osm)
        XCTAssertNil(parallel.match(samples))
        samples[1].accuracy = 30
        XCTAssertNil(roads.match(samples))
        samples = fixes()
        samples[0].latitude = 40.7457
        samples[1].course = 180
        XCTAssertNil(roads.match(samples))
        let partial = Data(#"{"features":[],"exceededTransferLimit":true}"#.utf8)
        XCTAssertThrowsError(try SpeedRoads(partial, feed: .osm))
        for tag in ["25 mph @ (school)", "50", "none", "100 mph", "signals"] {
            let unsupported = try SpeedRoads(osm([street(speed: tag)]), feed: .osm)
            XCTAssertNil(unsupported.match(fixes())?.mph)
        }
    }

    func testDownloadPersistsForOfflineUseAndRespectsHigherPriorityRoads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let samples = fixes(), streets = osm([street()]), sections = federal
        let cache = LiveSpeedLimits(directory: directory) { url in
            url.host == "datahub.transportation.gov" ? sections : streets
        }
        let first = await cache.reading(fixes: samples, road: nil, online: true)
        XCTAssertNil(first)
        for _ in 0..<100 {
            if (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let offline = LiveSpeedLimits(directory: directory) { _ in
            XCTFail("Offline lookup must not start a request")
            throw URLError(.notConnectedToInternet)
        }
        let result = await offline.reading(fixes: samples, road: nil, online: false)
        XCTAssertEqual(result?.limit, 25 * 0.44704)
        XCTAssertEqual(result?.source, .osm)
        XCTAssertEqual(result?.learnable, false)
        var local = DriveRoadReading(point: DrivePoint(lat: 40.74545, lon: -73.991),
                                     timestamp: samples[1].timestamp, id: "edge", kind: .neighborhood,
                                     limit: nil, heading: 0, wayID: 123, allowsOnlineLimit: true)
        local.useSupplement(35 * 0.44704, source: .roadEstimate)
        let improved = await offline.reading(fixes: samples, road: local, online: false)
        XCTAssertEqual(improved?.source, .osm)
        XCTAssertEqual(improved?.id, "edge")
        local.wayID = 999
        let mismatch = await offline.reading(fixes: samples, road: local, online: false)
        XCTAssertEqual(mismatch?.source, .roadEstimate)
        local.wayID = 123
        local.useSupplement(20 * 0.44704, source: .saved)
        let saved = await offline.reading(fixes: samples, road: local, online: false)
        XCTAssertEqual(saved?.source, .saved)
        await offline.clear()
        let cleared = await offline.reading(fixes: samples, road: nil, online: false)
        XCTAssertNil(cleared)
    }

    func testFederalLimitNeedsMatchingStreetAndExpires() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let area = try XCTUnwrap(SpeedArea(DrivePoint(lat: 40.74545, lon: -73.991)))
        let path = directory.appendingPathComponent("hpms2025-\(area.x)-\(area.y).json")
        try federal.write(to: path)
        let offline = LiveSpeedLimits(directory: directory)
        let unsigned = await offline.reading(fixes: fixes(), road: nil, online: false)
        XCTAssertNil(unsigned)
        try osm([street(speed: nil)]).write(to: directory.appendingPathComponent("osm-\(area.x)-\(area.y).json"))
        let result = await offline.reading(fixes: fixes(), road: nil, online: false)
        XCTAssertEqual(result?.source, .fhwa)
        XCTAssertEqual(result?.limit, 30 * 0.44704)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -31 * 86400)], ofItemAtPath: path.path)
        let expired = await LiveSpeedLimits(directory: directory).reading(fixes: fixes(), road: nil, online: false)
        XCTAssertNil(expired)
    }
}
