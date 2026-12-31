import XCTest
@testable import FullyTracked

@MainActor
final class DriveWeatherTests: XCTestCase {
    private let point = DrivePoint(lat: 32, lon: -86)
    private let noon = ISO8601DateFormatter().date(from: "2026-06-21T18:00:00Z")!
    private let span = DriveRoadSpan(start: 0, end: 4000, kind: .highway, limit: 10, routerSpeed: 10)

    private func tile(_ wet: Bool?, at date: Date) -> RainTile {
        let (x, y) = RainTile.Key.pixel(point)!
        let index = ((y % 256) * 256 + x % 256) * 4
        var bytes = [UInt8](repeating: 0, count: 256 * 256 * 4)
        let color: [UInt8] = wet == nil ? [128, 128, 128, 255] :
            (wet == true ? [0, 150, 240, 255] : [0, 0, 0, 0])
        bytes.replaceSubrange(index..<(index + 4), with: color)
        return RainTile(key: RainTile.Key(point)!, scan: RainScan(date: date), pixels: bytes)
    }

    func testScanUsesObservationTimeAndRejectsStaleOrWrongProducts() throws {
        let json = #"{"meta":{"product":"a2m","end_valid":"2026-06-21T18:00:00Z"}}"#
        let scan = try RainScan.decode(Data(json.utf8), now: noon.addingTimeInterval(180))
        XCTAssertTrue(scan.template.hasSuffix("mrms::a2m-202606211800/{z}/{x}/{y}.png"))
        XCTAssertThrowsError(try RainScan.decode(Data(json.utf8), now: noon.addingTimeInterval(901)))
        let wrong = json.replacingOccurrences(of: "a2m", with: "other")
        XCTAssertThrowsError(try RainScan.decode(Data(wrong.utf8), now: noon))
    }

    func testObservationsExpireAndMissingCoverageIsUnknown() {
        XCTAssertNil(RainTile.Key(DrivePoint(lat: 51, lon: 0)))
        XCTAssertNil(tile(nil, at: noon).wet(at: point))
        XCTAssertEqual(tile(false, at: noon).wet(at: point), false)
        let weather = DriveWeather(tiles: [tile(true, at: noon)])
        XCTAssertEqual(weather.observation(at: point, time: noon), true)
        XCTAssertNil(weather.observation(at: point, time: noon.addingTimeInterval(901)))
        XCTAssertNil(weather.observation(at: DrivePoint(lat: 35, lon: -120), time: noon))
    }

    func testEstimatedPassageSelectsRadarThenForecastHour() {
        let forecast = DriveForecast(point: point, fetched: noon, hours: [
            .init(start: noon, wetChance: 0.1),
            .init(start: noon.addingTimeInterval(3600), wetChance: 0.8)
        ])
        let weather = DriveWeather(tiles: [tile(true, at: noon)], forecasts: [forecast])
        func chance(_ offset: TimeInterval) -> Double? {
            weather.wetChance(at: point, arrival: noon.addingTimeInterval(offset), departure: noon)
        }
        XCTAssertEqual(chance(300), 1)
        XCTAssertEqual(chance(900), 0.1)
        XCTAssertEqual(chance(3600), 0.8)
        XCTAssertNil(chance(7200))
        let later = noon.addingTimeInterval(3700)
        XCTAssertNil(weather.wetChance(at: point, arrival: later, departure: later))
    }

    private func teach(_ profile: DriveSpeedProfile, wet: Bool?, date: Date, speed: Double) {
        profile.weather.tiles = [tile(wet, at: date)]
        for index in 0..<6 {
            let fix = LocationFix(latitude: point.lat, longitude: point.lon, accuracy: 3, altitude: nil,
                                  timestamp: date.addingTimeInterval(Double(index * 10)))
            profile.record(kind: .highway, speed: speed, limit: 10, seconds: 10, fix: fix)
        }
    }

    func testDayNightAndPrecipitationAreLearnedSeparatelyAndPersist() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = DriveSpeedProfile(preferences: defaults)
        let midnight = noon.addingTimeInterval(43200)
        XCTAssertTrue(DriveWeather.daylight(at: point, time: noon))
        XCTAssertFalse(DriveWeather.daylight(at: point, time: midnight))
        XCTAssertFalse(DriveWeather.daylight(at: DrivePoint(lat: 32, lon: 100), time: noon))
        teach(profile, wet: nil, date: midnight, speed: 7)
        XCTAssertNil(profile.averages[DriveSpeedProfile.Context.dryNight.key(.highway)])
        teach(profile, wet: true, date: midnight, speed: 6)
        teach(profile, wet: true, date: noon, speed: 8)
        teach(profile, wet: false, date: noon, speed: 12)
        profile.flush()
        let restored = DriveSpeedProfile(preferences: defaults)
        XCTAssertEqual(restored.expectedSpeed(for: span, day: false, wetChance: 1), 6)
        XCTAssertEqual(restored.expectedSpeed(for: span, day: false), 6.5)
        XCTAssertEqual(restored.expectedSpeed(for: span, day: true, wetChance: 0.25), 11)
        var dirt = span
        dirt.kind = .dirt
        XCTAssertEqual(restored.expectedSpeed(for: dirt, day: true, wetChance: 1), 10)
        restored.reset()
        XCTAssertTrue(DriveSpeedProfile(preferences: defaults).averages.isEmpty)
    }

    func testRouteUsesLocalConditionsAndPreservesTurnDelay() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = DriveSpeedProfile(preferences: defaults)
        teach(profile, wet: true, date: noon, speed: 8)
        teach(profile, wet: false, date: noon, speed: 12)
        func east(_ meters: Double) -> DrivePoint { DriveGeometry.advance(point, heading: 90, meters: meters)! }
        let shape = [point, east(4000)]
        let route = DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 2.49,
                               seconds: 410, roadWarning: false, roads: [span])
        profile.weather = DriveWeather(forecasts: [
            DriveForecast(point: east(1000), fetched: noon, hours: [.init(start: noon, wetChance: 0)]),
            DriveForecast(point: east(3000), fetched: noon, hours: [.init(start: noon, wetChance: 1)])
        ])
        let seconds = profile.estimatedSeconds(for: route, totalMeters: 4000, departure: noon)
        XCTAssertEqual(seconds, 2000.0 / 12 + 2000.0 / 8 + 10, accuracy: 0.01)
        let rest = profile.estimatedSeconds(for: route, after: 2000, totalMeters: 4000, departure: noon)
        XCTAssertEqual(rest, 255, accuracy: 0.01)
        XCTAssertEqual(DriveForecast.samples(for: [route, route]), [point])
    }
}
