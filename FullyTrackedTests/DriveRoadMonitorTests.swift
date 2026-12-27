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

    func testHighwayRefreshKeepsTheSignUntilReplacedOrUnavailable() async {
        let speed = 62 * 0.44704
        let monitor = DriveRoadMonitor(lookup: { samples in
            let sample = samples[samples.count - 1]
            let mph: Double? = samples.count <= 3 ? 55 : (samples.count == 4 ? 45 : nil)
            var result = self.reading(sample, limit: mph.map { $0 * 0.44704 })
            result.isSectionLimit = mph != nil
            result.learnable = false
            return result
        })
        monitor.update(fix(0, speed: speed), now: start)
        for second in 1...4 {
            let sample = fix(Double(second), speed: speed)
            let matched = expectation(description: "Processed sample \(second)")
            let observation = monitor.$currentReading.first { $0?.timestamp == sample.timestamp }
                .sink { _ in matched.fulfill() }
            monitor.update(sample, now: sample.timestamp)
            // The lookup task has not yet had a chance to run on the main actor.
            if second > 1 {
                XCTAssertEqual(monitor.limit, (second == 4 ? 45.0 : 55.0) * 0.44704)
                XCTAssertTrue(monitor.currentReading?.isSectionLimit == true)
            }
            await fulfillment(of: [matched], timeout: 2)
            observation.cancel()
        }
        XCTAssertNil(monitor.limit)
        XCTAssertFalse(monitor.status.contains("FHWA"))
    }

    func testLookupThatSpansTwoGPSUpdatesCatchesUpWithoutBlanking() async {
        let gate = AsyncStream<Bool>.makeStream()
        let began = expectation(description: "First lookup began")
        let caughtUp = expectation(description: "Newest sample matched")
        let monitor = DriveRoadMonitor(lookup: { samples in
            if samples.count == 2 {
                began.fulfill()
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            var value = self.reading(samples[samples.count - 1])
            value.learnable = false
            return value
        })
        let latest = start.addingTimeInterval(2)
        let observation = monitor.$currentReading.first { $0?.timestamp == latest }
            .sink { _ in caughtUp.fulfill() }
        var displayed: [Double?] = []
        let limits = monitor.$limit.sink { displayed.append($0) }
        let speed = 62 * 0.44704
        monitor.update(fix(0, speed: speed), now: start)
        monitor.update(fix(1, speed: speed), now: start.addingTimeInterval(1))
        await fulfillment(of: [began], timeout: 2)
        monitor.update(fix(2, speed: speed), now: latest)
        displayed.removeAll()
        gate.continuation.yield(true)
        gate.continuation.finish()
        await fulfillment(of: [caughtUp], timeout: 2)
        XCTAssertEqual(displayed, [10, 10])
        observation.cancel()
        limits.cancel()
    }

    func testShortRoadSurvivesFailedRefreshAndOneNoisyEdgeThenSwitches() async throws {
        var loads = 0
        let refreshed = expectation(description: "Retried short path")
        let monitor = DriveRoadMonitor(loadAhead: { road, _ in
            loads += 1
            if loads == 2 {
                refreshed.fulfill()
                throw RoutingFailure("Temporary geometry gap")
            }
            let end = DrivePoint(lat: 0, lon: (road.id == "road" ? 500.0 : 1000.0) / 111_320)
            return DriveRoadAhead(shape: [road.point, end], roadIDs: [road.id])
        }, lookup: { samples in
            let sample = samples[samples.count - 1]
            let second = sample.timestamp.timeIntervalSince(self.start)
            return self.reading(sample, id: second == 2 || second >= 6 ? "other" : "road", limit: nil)
        })
        monitor.setLookAheadSeconds(60)
        monitor.update(fix(0), now: start)
        for second in 1...7 {
            let sample = fix(Double(second))
            let processed = expectation(description: "Matched sample \(second)")
            let match = monitor.$currentReading.first { $0?.timestamp == sample.timestamp }
                .sink { _ in processed.fulfill() }
            let ready = expectation(description: "Path ready \(second)")
            let expected = second == 7 ? "other" : "road"
            let path = monitor.$roadAhead.first { $0?.roadIDs.contains(expected) == true }
                .sink { _ in ready.fulfill() }
            monitor.update(sample, now: sample.timestamp)
            await fulfillment(of: [processed, ready], timeout: 2)
            if second == 5 { await fulfillment(of: [refreshed], timeout: 2) }
            XCTAssertEqual(monitor.roadAhead?.roadIDs, Set([expected]))
            XCTAssertNotNil(monitor.roadAhead?.cameraTarget(sample, meters: 720))
            XCTAssertNil(monitor.limit)
            match.cancel()
            path.cancel()
        }
        XCTAssertEqual(loads, 3)
        var noisy = fix(8)
        noisy.accuracy = 60
        monitor.update(noisy, now: noisy.timestamp)
        XCTAssertNotNil(monitor.roadAhead)
        XCTAssertNil(monitor.currentReading)
        monitor.checkSignal(now: start.addingTimeInterval(18))
        XCTAssertNil(monitor.roadAhead)
        monitor.suspend()
    }

    func testConfirmedTurnOnSameHighwayRefreshesImmediately() async {
        let monitor = DriveRoadMonitor(loadAhead: { road, _ in
            guard let end = DriveGeometry.advance(road.point, heading: road.heading, meters: 1500) else { return nil }
            return DriveRoadAhead(shape: [road.point, end], roadIDs: [road.id])
        }, lookup: { samples in
            let sample = samples[samples.count - 1]
            var road = self.reading(sample)
            road.heading = sample.course ?? 90
            road.learnable = false
            return road
        })
        monitor.setLookAheadSeconds(60)
        let east = expectation(description: "Following the original street")
        let south = expectation(description: "Following the turn before the four-second refresh")
        let observation = monitor.$roadAhead.compactMap { $0?.shape.last }.sink { end in
            if end.lat < -0.01 { south.fulfill() }
            else { east.fulfill() }
        }
        monitor.update(fix(0), now: start)
        monitor.update(fix(1), now: start.addingTimeInterval(1))
        await fulfillment(of: [east], timeout: 2)
        var turn = fix(3)
        turn.longitude = fix(1).longitude
        turn.latitude = -24 / 111_320.0
        turn.course = 180
        monitor.update(turn, now: turn.timestamp)
        await fulfillment(of: [south], timeout: 2)
        XCTAssertEqual(monitor.limit, 10)
        observation.cancel()
        monitor.suspend()
    }

    func testFailedLookupUsesOnlyTheRemainingSignGrace() async {
        let monitor = DriveRoadMonitor(lookup: { samples in
            if samples.count > 2 { throw RoutingFailure("No match") }
            return self.reading(samples[1])
        })
        monitor.update(fix(0, speed: 30), now: start)
        for second in 1...4 {
            let sample = fix(Double(second), speed: 30)
            let done = expectation(description: "Processed sample \(second)")
            let status = monitor.$status.dropFirst().first {
                second == 1 ? $0.contains("Posted") : $0.contains("No match")
            }.sink { _ in done.fulfill() }
            monitor.update(sample, now: sample.timestamp)
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(monitor.limit, second <= 3 ? 10 : nil)
            status.cancel()
        }
        monitor.suspend()
    }

    func testDisplayGraceDoesNotRelaxRoadMatchingOrSurviveTurnsAndGaps() {
        let speed = 62 * 0.44704
        let sign = reading(fix(0, speed: speed))
        var next = fix(1, speed: speed)
        XCTAssertFalse(sign.applies(to: next))
        XCTAssertTrue(sign.canDisplayDuringRefresh(to: next))
        next.course = 180
        XCTAssertFalse(sign.canDisplayDuringRefresh(to: next))
        next.course = 90
        next.longitude *= 3
        XCTAssertFalse(sign.canDisplayDuringRefresh(to: next))
        XCTAssertFalse(sign.canDisplayDuringRefresh(to: fix(2.1, speed: speed)))
    }

    func testSpeedColorInterpolatesThroughAllThreeRangesAndClamps() {
        let limit = 55 * 0.44704
        func color(_ mph: Double) -> SIMD3<Double> {
            DriveSpeedWarning.color(overageMPH: DriveSpeedWarning.overageMPH(speed: mph * 0.44704, limit: limit))
        }
        let stops: [SIMD3<Double>] = [SIMD3(0.15, 0.83, 0.32), SIMD3(1, 0.9, 0), SIMD3(1, 0.5, 0), SIMD3(1, 0.12, 0.12)]
        XCTAssertEqual(color(45), stops[0])
        XCTAssertEqual(color(55), stops[0])
        for i in 0..<3 {
            let midpoint = color(55 + (Double(i) + 0.5) * 10 / 3)
            let expected = (stops[i] + stops[i + 1]) / 2
            for channel in 0..<3 {
                XCTAssertEqual(midpoint[channel], expected[channel], accuracy: 0.000001)
            }
        }
        XCTAssertEqual(color(65), stops[3])
        XCTAssertEqual(color(80), stops[3])
        XCTAssertEqual(DriveSpeedWarning.color(overageMPH: nil), SIMD3(repeating: 1))
        XCTAssertNil(DriveSpeedWarning.overageMPH(speed: 35, limit: nil))
        XCTAssertNil(DriveSpeedWarning.overageMPH(speed: nil, limit: limit))
    }
}
