import Combine
import XCTest
@testable import FullyTracked

@MainActor
final class DriveRoadMonitorTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func fix(_ second: Double, speed: Double = 12) -> LocationFix {
        var fix = LocationFix(latitude: 0, longitude: second * speed / 111_320, accuracy: 5, altitude: nil,
                              timestamp: start.addingTimeInterval(second))
        fix.speed = speed; fix.speedAccuracy = 1; fix.course = 90
        return fix
    }

    private func reading(_ fix: LocationFix, id: String = "road", kind: DriveRoadKind = .highway, limit: Double? = 10) -> DriveRoadReading {
        DriveRoadReading(point: DrivePoint(lat: fix.latitude, lon: fix.longitude), timestamp: fix.timestamp,
                         id: id, kind: kind, limit: limit, heading: 90)
    }

    func testFreeDriveShowsLimitAndLearnsTimeWeightedDeltaForRoadType() async throws {
        let suite = "FreeDrive.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = DriveSpeedProfile(preferences: defaults)
        let monitor = DriveRoadMonitor(profile: profile, lookup: { self.reading($0[$0.count - 1]) })
        monitor.update(fix(0), now: start)
        for second in [5.0, 10.0] {
            let matched = expectation(description: "Matched road at \(second)")
            let observation = monitor.$limit.dropFirst().compactMap { $0 }.prefix(1).sink { _ in matched.fulfill() }
            monitor.update(fix(second), now: start.addingTimeInterval(second))
            await fulfillment(of: [matched], timeout: 2)
            observation.cancel()
        }
        XCTAssertEqual(monitor.speed, 12)
        XCTAssertEqual(monitor.limit, 10)
        let learned = try XCTUnwrap(profile.averages[DriveRoadKind.highway.rawValue])
        XCTAssertEqual(learned.delta, 2, accuracy: 0.0001)
        XCTAssertEqual(learned.seconds, 5)
        XCTAssertNil(profile.averages[DriveRoadKind.neighborhood.rawValue])
        XCTAssertEqual(profile.expectedSpeed(for: DriveRoadSpan(start: 0, end: 100, kind: .highway, limit: 10, routerSpeed: 8)), 12)
        monitor.suspend()
    }

    func testRouteLimitIsShownImmediatelyWithoutDuplicateSpeedLearning() throws {
        let suite = "RouteSpeed.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = DriveSpeedProfile(preferences: defaults)
        let monitor = DriveRoadMonitor(profile: profile, lookup: { _ in XCTFail("Known route metadata needs no extra lookup"); throw RoutingFailure("Unexpected lookup") })
        let road = DriveRoadSpan(start: 0, end: 1000, kind: .interstate, limit: 55 * 0.44704, routerSpeed: 25)
        monitor.update(fix(0), plannedRoad: road, now: start)
        monitor.update(fix(5), plannedRoad: road, now: start.addingTimeInterval(5))
        XCTAssertEqual(monitor.speed, 12)
        XCTAssertEqual(monitor.limit, road.limit)
        XCTAssertTrue(profile.averages.isEmpty, "Guidance owns route samples; the monitor must not count them twice")
        monitor.checkSignal(now: start.addingTimeInterval(20))
        XCTAssertNil(monitor.limit)
        XCTAssertNil(monitor.speed)
    }

    func testSuspensionDiscardsLateRoadLookup() async {
        let gate = AsyncStream<Bool>.makeStream()
        let began = expectation(description: "Lookup began"), finished = expectation(description: "Lookup returned")
        let monitor = DriveRoadMonitor(lookup: { fixes in
            began.fulfill()
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            finished.fulfill()
            return self.reading(fixes[fixes.count - 1])
        })
        monitor.update(fix(0), now: start)
        monitor.update(fix(2), now: start.addingTimeInterval(2))
        await fulfillment(of: [began], timeout: 2)
        monitor.suspend()
        gate.continuation.yield(true)
        gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertNil(monitor.limit)
        XCTAssertNil(monitor.speed)
    }

    func testSpeedColorBoundariesUseMphAndUnknownLimitsNeverWarn() {
        let limit = 55 * 0.44704
        for (mph, expected) in [(54.0, DriveSpeedWarning.normal), (55, .normal), (55.1, .yellow), (60, .yellow),
                                (60.1, .orange), (65, .orange), (65.1, .red)] {
            XCTAssertEqual(DriveSpeedWarning.level(speed: mph * 0.44704, limit: limit), expected)
        }
        XCTAssertEqual(DriveSpeedWarning.level(speed: 35, limit: nil), .normal)
        XCTAssertEqual(DriveSpeedWarning.level(speed: nil, limit: limit), .normal)
    }
}
