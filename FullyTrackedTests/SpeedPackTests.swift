import Foundation
import XCTest
@testable import FullyTracked

final class SpeedPackTests: XCTestCase {
    func testOlderDownloadCannotUndoNewBundledCoverage() {
        func pack(_ day: String, hash: String) -> SpeedPack {
            SpeedPack(id: "alabama-overture", region: "alabama", kind: .overture, format: 1, bytes: 24,
                      sha256: hash, builtAt: "2026-12-\(day)T12:00:00.000000+00:00", attribution: "", url: nil)
        }
        let old = pack("27", hash: "a"), updated = pack("30", hash: "b")
        XCTAssertFalse(old.improves(updated))
        XCTAssertTrue(updated.improves(old))
        XCTAssertFalse(updated.improves(updated))
    }

    func testBundledAlabamaSourcesMatchMetadata() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "included-speeds", withExtension: "json"))
        let packs = try JSONDecoder().decode([SpeedPack].self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(packs.map(\.kind)), [.urban, .overture, .fhwa])
        for pack in packs {
            XCTAssertTrue(pack.valid)
            let file = try XCTUnwrap(Bundle.main.url(forResource: pack.id, withExtension: "bin"))
            XCTAssertNotNil(pack.load(file))
            XCTAssertEqual(try OfflineRoadFiles.hash(file), pack.sha256)
        }
    }

    func testUrbanEstimateNeedsRoadMatchAndDoesNotWarnOrTeach() throws {
        // Woodland Circle in Troy. Public test geometry, northbound.
        let samples = [31.7918, 31.79205].enumerated().map { i, latitude in
            var fix = LocationFix(latitude: latitude, longitude: -85.957065, accuracy: 4, altitude: nil,
                                  timestamp: Date(timeIntervalSince1970: Double(i * 2)))
            fix.speed = 14
            fix.course = 3
            return fix
        }
        var road = DriveRoadReading(point: DrivePoint(lat: 31.79205, lon: -85.957065),
                                    timestamp: samples[1].timestamp, id: "sample", kind: .neighborhood,
                                    limit: nil, heading: 3)
        let packs = SpeedPacks()
        let value = try XCTUnwrap(packs.reading(fixes: samples, road: road))
        XCTAssertEqual(value.source, .urban)
        XCTAssertEqual(value.limit, 30 * 0.44704)
        XCTAssertFalse(value.learnable)
        XCTAssertNil(DriveSpeedWarning.overageMPH(speed: 20, limit: value.limit, source: value.source))
        XCTAssertNil(packs.reading(fixes: samples)?.limit)
        XCTAssertNil(packs.reading(fixes: samples, road: road, missing: false)?.limit)
        road.limit = 25 * 0.44704
        XCTAssertEqual(packs.reading(fixes: samples, road: road)?.limit, road.limit)
        road.limit = nil
        road.kind = .service
        XCTAssertNil(packs.reading(fixes: samples, road: road)?.limit)
    }

    func testCorrectionExpiryIsLimitedToReplacedGraph() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        SpeedPacks.save(25, for: "alpha:1", defaults: defaults)
        SpeedPacks.save(35, for: "beta:2", defaults: defaults)
        SpeedPacks.save(120, for: "beta:2", defaults: defaults)
        SpeedPacks.discardCorrections(for: "alpha", defaults: defaults)
        XCTAssertEqual(defaults.dictionary(forKey: "drive.savedSectionLimits.v1") as? [String: Int], ["beta:2": 35])
    }

    func testBrokenReplacementPreservesExistingMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pack = SpeedPack(id: "alabama-local", region: "alabama", kind: .local, format: 1, bytes: 24,
                             sha256: String(repeating: "a", count: 64), builtAt: "", attribution: "", url: nil)
        let metadata = directory.appendingPathComponent("alabama-local.speed")
        let old = Data("working".utf8)
        try old.write(to: metadata)
        let bad = directory.appendingPathComponent("bad.bin")
        try Data(repeating: 0, count: 24).write(to: bad)
        XCTAssertThrowsError(try pack.install(bad, in: directory))
        XCTAssertEqual(try Data(contentsOf: metadata), old)
    }
}
