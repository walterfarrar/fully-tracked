import Combine
import XCTest
@testable import FullyTracked

@MainActor
final class DriveNavigationTests: XCTestCase {
    private var preferences: UserDefaults!
    private var suite: String!
    private var profile: DriveSpeedProfile!

    override func setUp() async throws {
        suite = "DriveNavigationTests.\(UUID().uuidString)"
        preferences = UserDefaults(suiteName: suite)!
        profile = DriveSpeedProfile(preferences: preferences)
    }

    override func tearDown() async throws {
        preferences.removePersistentDomain(forName: suite)
    }

    private func point(_ meters: Double, north: Double = 0) -> DrivePoint {
        DrivePoint(lat: north / 111_320, lon: meters / 111_320)
    }

    private func route() -> DriveRoute {
        let shape = [point(0), point(500), point(1000)]
        return DriveRoute(shape: shape, legs: [shape], instructions: ["Turn right", "Arrive"], miles: 1000 / 1609.344,
            seconds: 110, roadWarning: false,
            maneuvers: [DriveManeuver(instruction: "Turn right", spoken: "Turn right", distance: 500),
                        DriveManeuver(instruction: "Arrive", spoken: "Arrive", distance: 1000)],
            roads: [DriveRoadSpan(start: 0, end: 1000, kind: .highway, limit: 10, routerSpeed: 10)])
    }

    private func fix(_ meters: Double, at date: Date, north: Double = 0, accuracy: Double = 5,
                     speed: Double = 12, course: Double = 90) -> LocationFix {
        let p = point(meters, north: north)
        var fix = LocationFix(latitude: p.lat, longitude: p.lon, accuracy: accuracy, altitude: nil, timestamp: date)
        fix.speed = speed; fix.speedAccuracy = 1; fix.course = course
        return fix
    }

    func testTimeWeightedDifferencesStaySeparateAndSurviveRelaunch() throws {
        profile.record(kind: .highway, speed: 12, limit: 10, seconds: 10)
        profile.record(kind: .highway, speed: 8, limit: 10, seconds: 2)
        profile.record(kind: .dirt, speed: 5, limit: 10, seconds: 10)
        profile.flush()
        let restored = DriveSpeedProfile(preferences: preferences)
        XCTAssertEqual(try XCTUnwrap(restored.averages["highway"]).delta, 16.0 / 12, accuracy: 0.0001)
        XCTAssertEqual(restored.averages["dirt"]?.delta, -5)
        XCTAssertNil(restored.averages["interstate"])
        restored.reset()
        XCTAssertTrue(DriveSpeedProfile(preferences: preferences).averages.isEmpty)
    }

    func testETAUsesPostedLimitsUntilLearnedAndPreservesDelay() {
        var route = route()
        route.roads[0].limit = 20
        XCTAssertEqual(profile.estimatedSeconds(for: route), 60, accuracy: 0.001, "50 seconds driving plus ten seconds modeled delay")
        profile.record(kind: .highway, speed: 25, limit: 20, seconds: 5)
        XCTAssertEqual(profile.estimatedSeconds(for: route), 50, accuracy: 0.001)
        XCTAssertEqual(profile.estimatedSeconds(for: route, after: 500), 25, accuracy: 0.001)
        route.roads[0].limit = nil
        XCTAssertEqual(profile.estimatedSeconds(for: route), 110, accuracy: 0.001, "Never apply a learned offset to an unknown limit")
    }

    func testCruiseAffectsOnlyUnmarkedRoadsOfTheSameKind() {
        var trip = route()
        trip.roads[0].limit = nil
        trip.roads[0].kind = .neighborhood
        profile.recordCruise(kind: .neighborhood, speed: 0, seconds: 10)
        XCTAssertTrue(profile.cruising.isEmpty)
        for _ in 0..<30 { profile.recordCruise(kind: .neighborhood, speed: 12, seconds: 10) }
        XCTAssertEqual(profile.estimatedSeconds(for: trip), 1000 / 12.0 + 10, accuracy: 0.01)
        XCTAssertNil(trip.roads[0].limit)
        trip.roads[0].missingLimit = false
        XCTAssertEqual(profile.expectedSpeed(for: trip.roads[0]), 10)
        trip.roads[0].missingLimit = true
        trip.roads[0].kind = .local
        XCTAssertEqual(profile.expectedSpeed(for: trip.roads[0]), 10)
        trip.roads[0].kind = .neighborhood
        trip.roads[0].limit = 8
        XCTAssertEqual(profile.expectedSpeed(for: trip.roads[0]), 8)
        XCTAssertTrue(profile.averages.isEmpty)
    }

    func testBadSamplesAndStopsDoNotCorruptCruisingAverages() {
        for (speed, limit, duration) in [(Double.nan, 10.0, 2.0), (12, 0, 2), (0, 10, 2), (12, 10, 0), (12, 10, 20), (100, 10, 2)] {
            profile.record(kind: .local, speed: speed, limit: limit, seconds: duration)
        }
        XCTAssertTrue(profile.averages.isEmpty)
    }

    func testRoadCategoriesKeepUnpavedMotorwaysSeparate() {
        XCTAssertEqual(DriveRoadKind.classify(roadClass: "motorway", unpaved: false, use: "road"), .interstate)
        XCTAssertEqual(DriveRoadKind.classify(roadClass: "primary", unpaved: false, use: "road"), .highway)
        XCTAssertEqual(DriveRoadKind.classify(roadClass: "residential", unpaved: false, use: "road"), .neighborhood)
        XCTAssertEqual(DriveRoadKind.classify(roadClass: "motorway", unpaved: true, use: "road"), .dirt)
        XCTAssertEqual(DriveRoadKind.classify(roadClass: "residential", unpaved: false, use: "driveway"), .service)
    }

    func testNavigationAdvancesTurnsLearnsAndRejectsWeakAndDuplicateFixes() throws {
        let route = route(), now = Date()
        let navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        XCTAssertTrue(navigation.start(route: route, points: [point(0), point(1000)], options: DriveOptions(), fix: fix(100, at: now), now: now))
        XCTAssertEqual(navigation.instruction, "Turn right")
        let later = now.addingTimeInterval(5)
        navigation.update(fix(160, at: later), now: later)
        XCTAssertEqual(navigation.progress, 160, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(profile.averages["highway"]).delta, 2, accuracy: 0.001)
        navigation.update(fix(200, at: later), now: later)
        XCTAssertEqual(navigation.progress, 160, accuracy: 0.1)
        navigation.update(fix(200, at: later.addingTimeInterval(1), accuracy: 100), now: later.addingTimeInterval(1))
        XCTAssertEqual(navigation.progress, 160, accuracy: 0.1)
        navigation.update(fix(520, at: now.addingTimeInterval(30)), now: now.addingTimeInterval(30))
        XCTAssertEqual(navigation.instruction, "Arrive")
        XCTAssertFalse(navigation.arrived)
        navigation.update(fix(980, at: now.addingTimeInterval(60)), now: now.addingTimeInterval(60))
        XCTAssertTrue(navigation.arrived)
        XCTAssertEqual(navigation.remainingSeconds, 0)
        navigation.stop()
        XCTAssertFalse(navigation.active)
    }

    func testStaleGPSCannotStartNavigation() {
        let navigation = DriveNavigation(profile: profile), now = Date()
        XCTAssertFalse(navigation.start(route: route(), points: [point(0), point(1000)], options: DriveOptions(),
                                        fix: fix(0, at: now.addingTimeInterval(-30)), now: now))
        XCTAssertFalse(navigation.active)
    }

    func testNearbyDestinationOnLoopDoesNotSkipToArrival() throws {
        let shape = [point(0), point(500), point(500, north: 500), point(0, north: 500), point(0, north: 10)]
        let match = try XCTUnwrap(DriveGeometry.match(point(0, north: 10), shape: shape,
            distances: DriveGeometry.distances(shape), near: 0, forward: 150))
        XCTAssertLessThan(match.progress, 20)
    }

    func testOffRouteRecalculationRetainsAllUnvisitedStopsAndAvoidanceOptions() async throws {
        let now = Date(), original = route()
        var options = DriveOptions(); options.cameraPenaltyMiles = 12
        var requested: [DrivePoint] = []
        var received: DriveOptions?
        let recalculated = expectation(description: "Recalculated through remaining stops")
        var multiLeg = original
        multiLeg.legs = [[point(0), point(500)], [point(500), point(1000)]]
        let navigation = DriveNavigation(profile: profile, planner: { points, options in
            requested = points; received = options
            recalculated.fulfill()
            let shape = points
            let replacement = DriveRoute(shape: shape, legs: [[points[0], points[1]], [points[1], points[2]]],
                                         instructions: [], miles: 1, seconds: 100, roadWarning: false)
            return ([replacement], [], "Test")
        })
        navigation.voiceEnabled = false
        navigation.start(route: multiLeg, points: [point(0), point(500), point(1000)], options: options, fix: fix(0, at: now), now: now)
        for second in [1.0, 4.0, 7.0] {
            let date = now.addingTimeInterval(second)
            navigation.update(fix(100, at: date, north: 150), now: date)
        }
        await fulfillment(of: [recalculated], timeout: 2)
        XCTAssertEqual(Array(requested.dropFirst()), [point(500), point(1000)])
        XCTAssertEqual(received, options)
        XCTAssertTrue(profile.averages.isEmpty, "Off-route fixes cannot teach the planned road's limit")
        navigation.stop()
    }

    func testSignalLossStopsLearningAndWrongWayFixesCannotAdvanceProgress() {
        let now = Date(), route = route()
        let navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        navigation.start(route: route, points: [point(0), point(1000)], options: DriveOptions(), fix: fix(100, at: now), now: now)
        navigation.update(fix(110, at: now.addingTimeInterval(1), course: 270), now: now.addingTimeInterval(1))
        XCTAssertEqual(navigation.progress, 100, accuracy: 0.1)
        XCTAssertNil(navigation.limit)
        XCTAssertTrue(profile.averages.isEmpty)
        navigation.checkSignal(now: now.addingTimeInterval(20))
        XCTAssertNil(navigation.speed)
        XCTAssertTrue(navigation.status.contains("GPS"))
        navigation.stop()
    }

    func testEachDrivePolicySurvivesAutomaticRerouting() async {
        let now = Date()
        for strategy in DriveCameraStrategy.allCases {
            var original = route()
            original.cameraStrategy = strategy
            var base = DriveOptions(); base.cameraPenaltyMiles = 13; base.avoidTolls = false
            let options = strategy.options(from: base)
            let replaced = expectation(description: "Rerouted \(strategy.title)")
            var received: DriveOptions?
            let navigation = DriveNavigation(profile: profile, planner: { points, request in
                received = request
                let replacement = DriveRoute(shape: points, legs: [points], instructions: [], miles: 1, seconds: 100, roadWarning: false)
                return ([replacement], [], "Test")
            })
            navigation.voiceEnabled = false
            navigation.start(route: original, points: [point(0), point(1000)], options: options, fix: fix(0, at: now), now: now)
            let observation = navigation.$route.compactMap { $0 }.filter { $0.id != original.id }.prefix(1).sink { _ in replaced.fulfill() }
            for second in [1.0, 4.0, 7.0] {
                let date = now.addingTimeInterval(second)
                navigation.update(fix(100, at: date, north: 150), now: date)
            }
            await fulfillment(of: [replaced], timeout: 2)
            XCTAssertEqual(received, options)
            XCTAssertEqual(navigation.route?.cameraStrategy, strategy)
            navigation.stop(); observation.cancel()
        }
    }

    func testCheckInProjectionUsesCadenceWindowAndFixTime() throws {
        let navigation = DriveNavigation(profile: profile)
        let anchor = Date()
        let reading = fix(0, at: anchor.addingTimeInterval(58), speed: 10)
        func projection(at elapsed: Double, using sample: LocationFix) -> DrivePoint? {
            let now = anchor.addingTimeInterval(elapsed)
            let timer = CheckInTimerState(anchor: anchor, intervalMinutes: 2, now: now)
            return navigation.checkInProjection(fix: sample, timer: timer, now: now)
        }
        XCTAssertNil(projection(at: 59.99, using: reading))
        let predicted = try XCTUnwrap(projection(at: 60, using: reading))
        XCTAssertEqual(predicted.lon, point(620).lon, accuracy: 1e-9)
        XCTAssertEqual(predicted.lat, 0, accuracy: 1e-9)
        XCTAssertEqual(projection(at: 62, using: reading), predicted)
        XCTAssertNil(projection(at: 69, using: reading), "Stale GPS")
        let final = fix(100, at: anchor.addingTimeInterval(119), speed: 10)
        XCTAssertNotNil(projection(at: 119.9, using: final))
        XCTAssertNil(projection(at: 120, using: final))
        XCTAssertNil(projection(at: 121, using: final))
    }

    func testCheckInProjectionRequiresReliableMotionUnlessStopped() {
        let navigation = DriveNavigation(profile: profile), now = Date()
        let timer = CheckInTimerState(anchor: now.addingTimeInterval(-40), intervalMinutes: 1, now: now)
        var sample = fix(-100, at: now)
        sample.course = nil
        XCTAssertNil(navigation.checkInProjection(fix: sample, timer: timer, now: now))
        sample.speed = 0
        XCTAssertEqual(navigation.checkInProjection(fix: sample, timer: timer, now: now), point(-100))
        sample.course = 90
        let invalidSpeeds: [Double?] = [nil, -1, Double.nan, Double.infinity]
        for speed in invalidSpeeds {
            sample.speed = speed
            XCTAssertNil(navigation.checkInProjection(fix: sample, timer: timer, now: now))
        }
        sample.speed = 10
        sample.accuracy = 100
        XCTAssertNil(navigation.checkInProjection(fix: sample, timer: timer, now: now))
    }

    func testFreeDriveUsesMatchingRoadAtCurrentSpeedAndDiscardsWrongDirection() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        let timer = CheckInTimerState(anchor: now.addingTimeInterval(-40), intervalMinutes: 1, now: now)
        let shape = [point(0), point(100), point(100, north: 300)]
        let ahead = DriveRoadAhead(shape: shape, roadIDs: ["1"])
        var current = fix(10, at: now, speed: 10)
        func estimate() throws -> DrivePoint {
            try XCTUnwrap(navigation.checkInProjection(fix: current, timer: timer, now: now, roadAhead: ahead))
        }
        XCTAssertLessThan(LocalRouteRefinement.distance(try estimate(), point(100, north: 110)), 0.1)
        current.speed = 15
        XCTAssertLessThan(LocalRouteRefinement.distance(try estimate(), point(100, north: 210)), 0.1)
        current.course = 270
        XCTAssertLessThan(LocalRouteRefinement.distance(try estimate(), point(-290)), 0.1)
        current = fix(10, at: now, north: -60, speed: 10)
        XCTAssertLessThan(LocalRouteRefinement.distance(try estimate(), point(210, north: -60)), 0.1)
        XCTAssertFalse(navigation.active)
    }

    func testDownloadedRoadKeepsOnlyTheMatchedRoadBeforeASideStreet() throws {
        let shape = [point(0), point(100), point(200, north: 40), point(300, north: 90), point(300, north: 250)]
        let edges: [[String: Any]] = (0..<4).map { index in
            ["id": index + 1, "way_id": index < 2 ? 11 : 12 + index, "use": "road",
             "names": [index == 3 ? "Side Street" : "Main Street"],
             "begin_shape_index": index, "end_shape_index": index + 1]
        }
        let data = try JSONSerialization.data(withJSONObject: ["shape": encode(shape), "edges": edges])
        var road = DriveRoadReading(point: point(0), timestamp: Date(), id: "1", kind: .local, limit: nil, heading: 90)
        let ahead = try XCTUnwrap(DriveRoadAhead.continuation(data, road: road))
        XCTAssertEqual(ahead.roadIDs, ["1", "2", "3"])
        XCTAssertEqual(ahead.shape.count, 4)
        XCTAssertNil(ahead.project(fix(0, at: Date()), meters: 350))
        road.id = "99"
        XCTAssertFalse(ahead.matches(road))
        XCTAssertNil(try DriveRoadAhead.continuation(data, road: road))
    }

    func testFreeDriveComparesDrivableExitsAndStreetNames() throws {
        let road = DriveRoadReading(point: point(0), timestamp: Date(), id: "1", kind: .local, limit: nil, heading: 90)
        func path(turn: Double, names: [String], alternative: Double?, access: String = "both",
                  sameWay: Bool = false) throws -> DriveRoadAhead {
            var branches = [[String: Any]]()
            if let alternative {
                branches.append(["begin_heading": 90 + alternative, "driveability": access, "use": "road"])
            }
            let shape = [point(0), point(100), try XCTUnwrap(DriveGeometry.advance(point(100), heading: 90 + turn, meters: 200))]
            let first: [String: Any] = ["id": 1, "way_id": 10, "names": ["Main Street", "US 29"], "use": "road",
                "begin_shape_index": 0, "end_shape_index": 1, "end_heading": 90, "end_node": ["intersecting_edges": branches]]
            let second: [String: Any] = ["id": 2, "way_id": sameWay ? 10 : 11, "names": names, "use": "road",
                "begin_shape_index": 1, "end_shape_index": 2, "begin_heading": 90 + turn]
            let data = try JSONSerialization.data(withJSONObject: ["shape": encode(shape), "edges": [first, second]])
            return try XCTUnwrap(DriveRoadAhead.continuation(data, road: road))
        }
        // A straight road can change names or numbers. A shared number
        // shouldn't pull the camera onto the crossing road or resolve a fork.
        XCTAssertEqual(try path(turn: 2, names: ["East Main Street"], alternative: 90).roadIDs, ["1", "2"])
        XCTAssertEqual(try path(turn: 30, names: ["US 29"], alternative: 0).roadIDs, ["1"])
        XCTAssertEqual(try path(turn: 15, names: ["US 29"], alternative: -15).roadIDs, ["1"])
        XCTAssertEqual(try path(turn: 15, names: ["Main Street"], alternative: -15).roadIDs, ["1", "2"])
        XCTAssertEqual(try path(turn: 15, names: [], alternative: -15, access: "backward").roadIDs, ["1", "2"])
        XCTAssertEqual(try path(turn: 80, names: ["Main Street"], alternative: nil, sameWay: true).roadIDs, ["1", "2"])
        XCTAssertEqual(try path(turn: 80, names: ["Main Street"], alternative: -85, sameWay: true).roadIDs, ["1"])
    }

    func testCheckInProjectionFollowsTurnsAndFallsBackToCourseOffRoute() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        let shape = [point(0), point(200), point(200, north: 300)]
        let route = DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 0.31, seconds: 60, roadWarning: false)
        let current = fix(100, at: now, speed: 20)
        XCTAssertTrue(navigation.start(route: route, points: shape, options: DriveOptions(), fix: current, now: now))
        let timer = CheckInTimerState(anchor: now.addingTimeInterval(-45), intervalMinutes: 1, now: now)
        let prediction = try XCTUnwrap(navigation.checkInProjection(fix: current, timer: timer, now: now))
        XCTAssertEqual(prediction.lon, point(200).lon, accuracy: 1e-9)
        XCTAssertEqual(prediction.lat, point(200, north: 200).lat, accuracy: 1e-9)
        XCTAssertEqual(navigation.progress, 100, accuracy: 0.01)
        let longer = CheckInTimerState(anchor: now.addingTimeInterval(-30), intervalMinutes: 1, now: now)
        let end = try XCTUnwrap(navigation.checkInProjection(fix: current, timer: longer, now: now))
        XCTAssertEqual(end.lat, shape[2].lat, accuracy: 1e-9)
        let later = now.addingTimeInterval(1)
        let offRoute = fix(100, at: later, north: -100, speed: 10)
        navigation.update(offRoute, now: later)
        let fallback = try XCTUnwrap(navigation.checkInProjection(fix: offRoute, timer: timer, now: later))
        XCTAssertEqual(fallback.lon, point(250).lon, accuracy: 1e-9)
        navigation.stop()
    }

    func testDriveFollowCameraLooksAheadAndKeepsTheDriverOnScreen() throws {
        let origin = point(0)
        let close = DriveFollowCamera.distance(forSpan: 90)
        let far = DriveFollowCamera.distance(forSpan: 40 * 60)
        XCTAssertEqual(close, DriveFollowCamera.minDistance)
        XCTAssertGreaterThan(far, close)
        XCTAssertGreaterThan(DriveFollowCamera.pitch, 55)
        XCTAssertGreaterThan(DriveFollowCamera.blendSeconds, 0.28)
        let eastAhead = point(900)
        let eastPose = DriveFollowCamera.pose(user: origin, ahead: eastAhead, fallbackHeading: 0, speed: 15)
        XCTAssertEqual(eastPose.heading, 90, accuracy: 0.5)
        XCTAssertEqual(eastPose.distance, DriveFollowCamera.distance(forSpan: 900), accuracy: 1)
        XCTAssertGreaterThan(eastPose.point.lon, origin.lon)
        XCTAssertLessThan(eastPose.point.lon, eastAhead.lon)
        let slow = DriveFollowCamera.pose(user: origin, ahead: point(300), fallbackHeading: 90, speed: 5)
        let fast = DriveFollowCamera.pose(user: origin, ahead: point(1800), fallbackHeading: 90, speed: 30)
        XCTAssertLessThan(slow.distance, fast.distance)
        let corner = point(200, north: 400)
        let cornerPose = DriveFollowCamera.pose(user: point(200), ahead: corner, fallbackHeading: 90, speed: 15)
        XCTAssertEqual(cornerPose.heading, 0, accuracy: 1)
        let wrapped = DriveFollowCamera.lookAt(from: origin, heading: 450, distance: close)
        XCTAssertGreaterThan(wrapped.lon, origin.lon)
        XCTAssertEqual(DriveFollowCamera.lookAt(from: origin, heading: .nan, distance: close), origin)
        let start = DriveFollowPose(point: origin, heading: 350, distance: close, pitch: 55)
        let end = DriveFollowPose(point: eastPose.point, heading: 10, distance: far, pitch: DriveFollowCamera.pitch)
        let mid = DriveFollowCamera.blend(start, toward: end, elapsed: 0.14)
        XCTAssertGreaterThan(mid.point.lon, start.point.lon)
        XCTAssertLessThan(mid.point.lon, end.point.lon)
        XCTAssertGreaterThan(mid.heading, 350)
        XCTAssertLessThan(DriveFollowCamera.headingDelta(from: mid.heading, to: 10), 20)
        XCTAssertEqual(DriveFollowCamera.blend(start, toward: end, elapsed: 4), end)
        XCTAssertEqual(DriveFollowCamera.blendHeading(from: 350, to: 10, fraction: 0.5), 0, accuracy: 0.001)
    }

    func testDriveZoomClosesInAtLowSpeedsButNotJustForANearbyTurn() {
        func distance(_ speed: Double, ahead: DrivePoint? = nil) -> Double {
            DriveFollowCamera.pose(user: point(0), ahead: ahead, fallbackHeading: 90, speed: speed).distance
        }
        XCTAssertEqual(distance(0), 150)
        XCTAssertEqual(distance(1), distance(0))
        XCTAssertGreaterThan(distance(3), distance(0))
        XCTAssertLessThan(distance(3), distance(5))
        XCTAssertLessThan(distance(5), 480)
        XCTAssertEqual(distance(15, ahead: point(40)), 480)
        XCTAssertEqual(distance(15), 900 * 1.28, accuracy: 0.01)
    }

    func testGhostEasesAlongBendsAndBackAsSpeedChangesAtBothFrameRates() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        let road = DriveRoadAhead(shape: [point(0), point(300), point(300, north: 600)], roadIDs: [])
        let pose = DriveFollowCamera.pose(user: point(0), ahead: point(120), fallbackHeading: 90, speed: 2)
        for rate in [30, 60] {
            var motion = DriveFollowMotion(start: pose, now: 0)
            // Isolate the speed correction from between-fix travel.
            func changeSpeed(_ speed: Double, at time: Double) {
                var sample = fix(0, at: now.addingTimeInterval(time), speed: speed)
                sample.course = nil
                let preview = navigation.cameraPreview(fix: sample, roadAhead: road)
                motion.update(target: pose, preview: preview, fix: sample, age: 0, now: time)
            }
            changeSpeed(2, at: 0)
            _ = motion.step(at: 0)
            XCTAssertEqual(try XCTUnwrap(motion.ghost30).lon * 111_320, 60, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(motion.ghost60).lon * 111_320, 120, accuracy: 0.01)
            for second in 0...1 {
                changeSpeed(second == 0 ? 10 : 2, at: Double(second))
                var previous = try XCTUnwrap(motion.ghost60)
                for frame in 1...rate {
                    _ = motion.step(at: Double(second) + Double(frame) / Double(rate))
                    let current = try XCTUnwrap(motion.ghost60)
                    let x = current.lon * 111_320, y = current.lat * 111_320
                    let near = try XCTUnwrap(motion.ghost30)
                    XCTAssertEqual(near.lat, 0, accuracy: 1e-9)
                    XCTAssertEqual(near.lon * 111_320, (x + y) / 2, accuracy: 0.3)
                    XCTAssertTrue(abs(x - 300) < 0.01 || abs(y) < 0.01)
                    XCTAssertLessThan(LocalRouteRefinement.distance(previous, current), 900 / Double(rate))
                    if second == 0 { XCTAssertGreaterThan(x + y, (previous.lon + previous.lat) * 111_320) }
                    else { XCTAssertLessThan(x + y, (previous.lon + previous.lat) * 111_320) }
                    previous = current
                }
                if second == 0 {
                    let expected = 300 - 480 * exp(-1 / DriveFollowCamera.blendSeconds)
                    XCTAssertEqual(previous.lat * 111_320, expected, accuracy: 0.01)
                } else {
                    XCTAssertLessThan(previous.lon, point(300).lon)
                }
            }
            changeSpeed(0, at: 2)
            XCTAssertTrue(motion.step(at: 2.05))
            XCTAssertNotNil(motion.ghost30)
            XCTAssertNotNil(motion.ghost60)
            for frame in 1...(rate * 5) { _ = motion.step(at: 2.05 + Double(frame) / Double(rate)) }
            XCTAssertNil(motion.ghost30)
            XCTAssertNil(motion.ghost60)
            XCTAssertFalse(motion.step(at: 8))
        }
    }

    func testRoadLockCarriesBothPucksAroundCurveThroughWeakGPSAndFreezes() throws {
        let now = Date()
        let road = DriveRoadAhead(shape: [point(0), point(15), point(15, north: 1000)], roadIDs: ["bend"])
        let initial = fix(0, at: now, speed: 10)
        var track = try XCTUnwrap(DriveRoadTrack(path: road, fix: initial))
        let pose = DriveFollowCamera.pose(user: point(0), ahead: point(15, north: 585), fallbackHeading: 90, speed: 10)
        var motion = DriveFollowMotion(start: pose, now: 0)
        motion.update(target: pose, preview: track.cameraPreview(at: now, seconds: 60), fix: initial, age: 0, now: 0)
        _ = motion.step(at: 2)
        XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.driver), point(15, north: 5)), 0.01)
        XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost30), point(15, north: 305)), 0.01)
        XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost60), point(15, north: 605)), 0.01)

        for second in [2.0, 4.0, 7.0] {
            let weak = fix(100, at: now.addingTimeInterval(second), accuracy: 90, speed: 0)
            XCTAssertTrue(track.advance(weak))
            let preview = try XCTUnwrap(track.cameraPreview(at: weak.timestamp, seconds: 60))
            motion.update(target: pose, preview: preview, fix: weak, age: 0, now: second)
            _ = motion.step(at: second + 1)
            XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.driver), point(15, north: 15)), 0.01)
            XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost30), point(15, north: 315)), 0.01)
            XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost60), point(15, north: 615)), 0.01)
        }
        let recovered = fix(15, at: now.addingTimeInterval(8), north: 65, speed: 10, course: 0)
        XCTAssertTrue(track.advance(recovered))
        XCTAssertEqual(track.progress, 80, accuracy: 0.01)
        XCTAssertEqual(track.departures, 0)
    }

    func testRoadLockOnlyAcceptsExtensionsFollowingTheExistingBend() throws {
        let now = Date()
        let initial = fix(0, at: now, speed: 10)
        func lock(_ shape: [DrivePoint]) throws -> DriveRoadTrack {
            try XCTUnwrap(DriveRoadTrack(path: DriveRoadAhead(shape: shape, roadIDs: ["same"]), fix: initial))
        }
        let bend = [point(0), point(100), point(100, north: 100)]
        var track = try lock(bend)
        XCTAssertTrue(try lock(bend + [point(100, north: 200)]).extends(track))
        XCTAssertFalse(try lock([point(0), point(300)]).extends(track))
        XCTAssertFalse(try lock([point(0, north: 8), point(100, north: 8), point(100, north: 200)]).extends(track))

        XCTAssertTrue(track.advance(fix(100, at: now.addingTimeInterval(10), accuracy: 80)))
        XCTAssertEqual(track.progress, 30, accuracy: 0.01)
        XCTAssertFalse(track.advance(fix(100, at: now.addingTimeInterval(11), accuracy: 80)))
    }

    func testRoadLockRejectsLoopShortcutAndReleasesAfterSustainedDeparture() throws {
        let now = Date()
        let path = DriveRoadAhead(shape: [point(0), point(200), point(200, north: 6), point(0, north: 6)],
                                  roadIDs: ["loop"])
        var track = try XCTUnwrap(DriveRoadTrack(path: path, fix: fix(10, at: now, speed: 10)))
        let jitter = fix(20, at: now.addingTimeInterval(1), north: 6, speed: 10)
        XCTAssertTrue(track.advance(jitter))
        XCTAssertEqual(track.progress, 20, accuracy: 0.01)
        let spike = fix(300, at: now.addingTimeInterval(2), north: 90, speed: 10)
        XCTAssertTrue(track.advance(spike))
        XCTAssertTrue(track.advance(spike))
        XCTAssertEqual(track.departures, 1)
        XCTAssertTrue(track.advance(fix(40, at: now.addingTimeInterval(3), speed: 10)))
        XCTAssertEqual(track.departures, 0)
        for second in 4...6 {
            let outside = fix(40, at: now.addingTimeInterval(Double(second)), north: Double(second * 15),
                              speed: 15, course: 0)
            XCTAssertEqual(track.advance(outside), second < 6)
        }
    }

    func testSphereSpectrumFollowsRoadTimeToAFork() throws {
        let now = Date()
        // The fork is only 100 m away across the field, but 700 m by road.
        let shape = [point(0), point(300), point(300, north: 100), point(0, north: 100)]
        let distances = DriveGeometry.distances(shape)
        let pose = DriveFollowCamera.pose(user: point(0), ahead: shape.last, fallbackHeading: 90, speed: 10)
        let sample = fix(0, at: now, speed: 10)
        for seconds in [70.0, 60, 50, 40, 30, 20, 10, 0] {
            let preview = DriveCameraPreview(meters: 600, shape: shape, distances: distances,
                                            progress: 700 - 10 * seconds, limit: .infinity, trackedSpeed: 10)
            var motion = DriveFollowMotion(start: pose, now: 0)
            motion.update(target: pose, preview: preview, fix: sample, age: 0, now: 0)
            _ = motion.step(at: 0)
            XCTAssertEqual(motion.secondsToEnd, seconds, accuracy: 0.001)
            let far = DriveHorizon.sixty.secondsAhead(untilEnd: motion.secondsToEnd)
            let near = DriveHorizon.thirty.secondsAhead(untilEnd: motion.secondsToEnd)
            XCTAssertEqual(far, min(60, seconds), accuracy: 0.001)
            XCTAssertEqual(near, min(30, seconds), accuracy: 0.001)
            if seconds <= 60 {
                XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost60), shape[3]), 0.01)
            }
            if seconds <= 30 {
                XCTAssertEqual(motion.ghost30, motion.ghost60)
                XCTAssertEqual(DriveHorizon.color(at: near), DriveHorizon.color(at: far))
            }
        }
    }

    func testSphereColorsBlendBetweenTenSecondStops() {
        let red = DriveHorizon.color(at: 0)
        let green = DriveHorizon.color(at: 30)
        let violet = DriveHorizon.color(at: 60)
        XCTAssertGreaterThan(red.x, max(red.y, red.z))
        XCTAssertGreaterThan(green.y, max(green.x, green.z))
        XCTAssertGreaterThan(violet.z, violet.x)
        XCTAssertGreaterThan(violet.x, violet.y)
        for start in stride(from: 0.0, to: 60, by: 10) {
            let a = DriveHorizon.color(at: start)
            let b = DriveHorizon.color(at: start + 10)
            XCTAssertNotEqual(a, b)
            let middle = DriveHorizon.color(at: start + 5)
            for channel in 0..<3 {
                XCTAssertEqual(middle[channel], (a[channel] + b[channel]) / 2, accuracy: 0.0001)
            }
        }
    }

    func testGhostCoastsWithDriverButNeverPastTheVerifiedEnd() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        let pose = DriveFollowCamera.pose(user: point(0), ahead: point(600), fallbackHeading: 90, speed: 10)
        let sample = fix(0, at: now, speed: 10)
        let road = DriveRoadAhead(shape: [point(0), point(605)], roadIDs: [])
        XCTAssertNil(navigation.cameraPreview(fix: sample, roadAhead: nil))
        var motion = DriveFollowMotion(start: pose, now: 0)
        let preview = navigation.cameraPreview(fix: sample, roadAhead: road)
        motion.update(target: pose, preview: preview, fix: sample, age: 0.3, now: 0)
        XCTAssertTrue(motion.step(at: 0.5))
        XCTAssertEqual(motion.secondsToEnd, 59.7, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(motion.ghost60).lon * 111_320, 605, accuracy: 0.01)
        _ = motion.step(at: 2)
        XCTAssertEqual(motion.secondsToEnd, 59.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(motion.ghost60).lon * 111_320, 605, accuracy: 0.01)
    }

    func testChangedRoadSnapsBothPucksWithoutCrossingTheField() throws {
        let navigation = DriveNavigation(profile: profile), now = Date()
        let east = DriveRoadAhead(shape: [point(0), point(900)], roadIDs: ["main"])
        let north = DriveRoadAhead(shape: [point(0), point(0, north: 800)], roadIDs: ["turn"])
        let pose = DriveFollowCamera.pose(user: point(0), ahead: point(600), fallbackHeading: 90, speed: 10)
        var motion = DriveFollowMotion(start: pose, now: 0)
        let first = fix(0, at: now, speed: 10)
        motion.update(target: pose, preview: navigation.cameraPreview(fix: first, roadAhead: east),
                      fix: first, age: 0, now: 0)
        _ = motion.step(at: 0.5)
        let turn = fix(6, at: now.addingTimeInterval(1), north: 12, speed: 8, course: 0)
        XCTAssertNil(navigation.cameraPreview(fix: turn, roadAhead: east))
        motion.update(target: pose, preview: navigation.cameraPreview(fix: turn, roadAhead: north),
                      fix: turn, age: 0, now: 1)
        for frame in 1...60 {
            _ = motion.step(at: 1 + Double(frame) / 60)
            XCTAssertEqual(try XCTUnwrap(motion.driver).lon, 0, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(motion.ghost30).lon, 0, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(motion.ghost60).lon, 0, accuracy: 1e-9)
        }
        let field = fix(80, at: now.addingTimeInterval(2), north: 100, speed: 8, course: 0)
        let lost = navigation.cameraPreview(fix: field, roadAhead: north)
        XCTAssertNil(lost)
        motion.update(target: pose, preview: lost, fix: field, age: 0, now: 2)
        _ = motion.step(at: 2.1)
        XCTAssertNil(motion.ghost30)
        XCTAssertNil(motion.ghost60)
    }

    func testDownloadedRampAndTrackAreUsableWithoutSpeedLearning() throws {
        let shape = [point(0), point(100), point(140, north: 80)]
        for use in ["ramp", "turn_channel", "track", "living_street", "service_road"] {
            let edges: [[String: Any]] = (0...1).map { i in
                ["id": i + 1, "way_id": 11, "use": use, "end_node": ["intersecting_edges": [Int]()],
                 "begin_shape_index": i, "end_shape_index": i + 1]
            }
            let data = try JSONSerialization.data(withJSONObject: ["shape": encode(shape), "edges": edges])
            let road = DriveRoadReading(point: point(0), timestamp: Date(), id: "1", kind: .local,
                                        limit: nil, heading: 90, learnable: false)
            let path = try XCTUnwrap(DriveRoadAhead.continuation(data, road: road))
            XCTAssertEqual(path.roadIDs, ["1", "2"])
        }
    }

    func testDriveAnchorKeepsTheDotAboveTheMeasuredDestinationPanel() throws {
        let driver = point(20)
        let layouts: [(CGFloat, CGFloat)] = [(844, 660), (844, 533), (667, 346), (932, 738)]
        for (height, top) in layouts {
            let anchor = try XCTUnwrap(DriveCameraAnchor(location: driver, barTop: top, mapHeight: height))
            let insets = anchor.padding
            let y = (height + insets.top - insets.bottom) / 2
            XCTAssertEqual(top - y, 36, accuracy: 0.01)
            XCTAssertEqual(anchor.point, driver)
            XCTAssertEqual(insets.left, insets.right)
        }
        XCTAssertNil(DriveCameraAnchor(location: driver, barTop: nil, mapHeight: 844))
        XCTAssertNil(DriveCameraAnchor(location: nil, barTop: 600, mapHeight: 844))
    }

    func testFollowMotionEasesIntoACornerAcrossNorthAtBothFrameRates() {
        let start = DriveFollowPose(point: point(0), heading: 350, distance: 800, pitch: 60)
        var target = start
        target.heading = 80
        for rate in [30, 60] {
            var motion = DriveFollowMotion(start: start, now: 0)
            motion.update(target: target, fix: fix(0, at: Date(), speed: 0), age: 0, now: 0)
            var running = true
            for frame in 1...(rate * 5) {
                let previous = motion.pose.heading
                running = motion.step(at: Double(frame) / Double(rate))
                let turn = DriveFollowCamera.headingDelta(from: previous, to: motion.pose.heading)
                XCTAssertGreaterThanOrEqual(turn, 0)
                XCTAssertLessThan(turn * Double(rate), 75)
                if frame == 1 { XCTAssertLessThan(turn, 0.25) }
                if frame == rate { XCTAssertEqual(motion.pose.heading, 40, accuracy: 1) }
                if !running { break }
            }
            XCTAssertFalse(running)
            XCTAssertEqual(motion.pose, target)
        }
    }

    func testFollowMotionMaintainsSpeedBetweenFixesAndStopsWhenSamplesLapse() throws {
        let now = Date()
        let start = DriveFollowCamera.pose(user: point(0), ahead: point(1200), fallbackHeading: 90, speed: 20)
        for rate in [30, 60] {
            var motion = DriveFollowMotion(start: start, now: 0)
            for second in 0..<3 {
                let meters = Double(second) * 20
                let sample = fix(meters, at: now.addingTimeInterval(Double(second)), speed: 20)
                let target = DriveFollowCamera.pose(user: point(meters), ahead: point(meters + 1200),
                                                    fallbackHeading: 90, speed: 20)
                motion.update(target: target, fix: sample, age: 0, now: Double(second))
                for frame in 1...rate {
                    let time = Double(second) + Double(frame) / Double(rate)
                    XCTAssertTrue(motion.step(at: time))
                    let driver = try XCTUnwrap(motion.driver)
                    XCTAssertEqual(driver.lon * 111_320, time * 20, accuracy: 0.01)
                    XCTAssertEqual((motion.pose.point.lon - start.point.lon) * 111_320, time * 20, accuracy: 0.01)
                }
            }
            XCTAssertFalse(motion.step(at: 4))
            XCTAssertNil(motion.driver)
            XCTAssertEqual((motion.pose.point.lon - start.point.lon) * 111_320, 65, accuracy: 0.01)
            let stopped = motion.pose
            XCTAssertFalse(motion.step(at: 20))
            XCTAssertEqual(motion.pose, stopped)
        }
    }

    func testFollowMotionAccountsForLatencyOnceAndNeverCoastsOnWeakGPS() throws {
        let now = Date()
        let start = DriveFollowCamera.pose(user: point(0), ahead: point(600), fallbackHeading: 90, speed: 10)
        var motion = DriveFollowMotion(start: start, now: 5)
        motion.update(target: start, fix: fix(0, at: now, speed: 10), age: 0.4, now: 5)
        XCTAssertTrue(motion.step(at: 5.1))
        let driver = try XCTUnwrap(motion.driver)
        XCTAssertEqual(driver.lon * 111_320, 5, accuracy: 0.01)
        motion.update(target: start, fix: fix(0, at: now, accuracy: 30, speed: 10), age: 0, now: 5.2)
        XCTAssertNil(motion.driver)
        motion.update(target: start, fix: fix(0, at: now, speed: 10), age: 2, now: 8)
        XCTAssertNil(motion.driver)
    }

    func testScheduledCheckUsesRealFixNearPredictedCellDespiteLateBatch() throws {
        let now = Date()
        let deadline = now.addingTimeInterval(1)
        let timer = CheckInTimerState(anchor: deadline.addingTimeInterval(-60), intervalMinutes: 1, now: now)
        let navigation = DriveNavigation(profile: profile)
        let predicted = try XCTUnwrap(navigation.checkInProjection(fix: fix(30, at: now, speed: 30),
                                                                   timer: timer, now: now))
        let preview = HeatCell(latitude: predicted.lat, longitude: predicted.lon)
        let close = fix(63, at: deadline.addingTimeInterval(0.1), speed: 30)
        let late = fix(93, at: deadline.addingTimeInterval(1.1), speed: 30)
        XCTAssertFalse(preview.contains(latitude: late.latitude, longitude: late.longitude))
        var window = DriveCheckInWindow(deadline: deadline)
        window.consider([close, late], now: late.timestamp)
        let selected = try XCTUnwrap(window.measurement(at: late.timestamp, receivedAfterDeadline: true))
        XCTAssertEqual(selected.timestamp, close.timestamp)
        XCTAssertEqual(selected.longitude, close.longitude)
        XCTAssertNotEqual(selected.longitude, predicted.lon)
        XCTAssertTrue(preview.contains(latitude: selected.latitude, longitude: selected.longitude))
    }

    func testCameraStopsAtNextInstructionWithoutTruncatingCheckInProjection() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        let shape = [point(0), point(800), point(800, north: 1000)]
        let route = DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 1.12, seconds: 180,
            roadWarning: false, maneuvers: [DriveManeuver(instruction: "Turn left", spoken: "Turn left", distance: 800)])
        let start = fix(0, at: now, speed: 10)
        XCTAssertTrue(navigation.start(route: route, points: shape, options: DriveOptions(), fix: start, now: now))
        let minute = try XCTUnwrap(navigation.cameraTarget(fix: start, roadAhead: nil))
        XCTAssertLessThan(LocalRouteRefinement.distance(minute, point(600)), 0.01)

        let later = now.addingTimeInterval(30)
        let beforeTurn = fix(300, at: later, speed: 10)
        navigation.update(beforeTurn, now: later)
        XCTAssertEqual(navigation.turnMeters, 500, accuracy: 0.01)
        XCTAssertEqual(navigation.remainingMeters, 1500, accuracy: 0.01)
        XCTAssertEqual(navigation.remainingSeconds, 150, accuracy: 0.01, "ETA includes the road after the turn")
        let target = try XCTUnwrap(navigation.cameraTarget(fix: beforeTurn, roadAhead: nil))
        XCTAssertLessThan(LocalRouteRefinement.distance(target, shape[1]), 0.01)
        let preview = try XCTUnwrap(navigation.cameraPreview(fix: beforeTurn, roadAhead: nil))
        XCTAssertEqual(preview.point(preview.meters + 10), target)
        // The turn is 50 seconds away. Only the 60-second sphere stops there.
        let pose = DriveFollowCamera.pose(user: point(300), ahead: target, fallbackHeading: 90, speed: 10)
        var motion = DriveFollowMotion(start: pose, now: 0)
        motion.update(target: pose, preview: preview, fix: beforeTurn, age: 0, now: 0)
        _ = motion.step(at: 0)
        XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost30), point(600)), 0.01)
        XCTAssertEqual(motion.ghost60, target)
        XCTAssertEqual(motion.secondsToEnd, 50, accuracy: 0.01)
        let timer = CheckInTimerState(anchor: later, intervalMinutes: 1, now: later)
        let checkIn = try XCTUnwrap(navigation.checkInProjection(fix: beforeTurn, timer: timer, now: later))
        XCTAssertLessThan(LocalRouteRefinement.distance(checkIn, point(800, north: 100)), 0.01)

        let approaching = fix(600, at: later.addingTimeInterval(30), speed: 10)
        navigation.update(approaching, now: approaching.timestamp)
        let close = try XCTUnwrap(navigation.cameraPreview(fix: approaching, roadAhead: nil))
        motion.update(target: pose, preview: close, fix: approaching, age: 0, now: 30)
        for frame in 1...180 { _ = motion.step(at: 30 + Double(frame) / 30) }
        XCTAssertEqual(motion.ghost30, motion.ghost60)
        XCTAssertEqual(motion.secondsToEnd, 18.75, accuracy: 0.01)
        XCTAssertLessThan(LocalRouteRefinement.distance(try XCTUnwrap(motion.ghost30), shape[1]), 0.01)
        let afterTurn = fix(800, at: later.addingTimeInterval(55), north: 50, speed: 10, course: 0)
        navigation.update(afterTurn, now: afterTurn.timestamp)
        let next = try XCTUnwrap(navigation.cameraTarget(fix: afterTurn, roadAhead: nil))
        XCTAssertLessThan(LocalRouteRefinement.distance(next, point(800, north: 650)), 0.01)
        navigation.stop()
    }

    func testFreeDriveCameraStopsAtTJunctionOrDeadEndAndRejectsWrongRoad() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        let road = DriveRoadReading(point: point(0), timestamp: now, id: "1", kind: .highway, limit: nil, heading: 90)
        for exit in [point(200, north: 80), point(100)] {
            let shape = [point(0), point(100), point(200), exit]
            let edges: [[String: Any]] = (0..<3).map { i in
                ["id": i + 1, "way_id": i + 10, "use": "road", "names": ["Route 1"],
                 "begin_shape_index": i, "end_shape_index": i + 1]
            }
            let data = try JSONSerialization.data(withJSONObject: ["shape": encode(shape), "edges": edges])
            let path = try XCTUnwrap(DriveRoadAhead.continuation(data, road: road))
            XCTAssertEqual(path.roadIDs, ["1", "2"])
            var sample = fix(50, at: now, speed: 20)
            let target = try XCTUnwrap(navigation.cameraTarget(fix: sample, roadAhead: path))
            XCTAssertLessThan(LocalRouteRefinement.distance(target, shape[2]), 0.1)
            XCTAssertNil(path.project(sample, meters: 1200))
            sample.course = nil
            XCTAssertEqual(navigation.cameraTarget(fix: sample, roadAhead: path), target)
            sample.course = 0
            XCTAssertNil(path.cameraTarget(sample, meters: 1200))
            XCTAssertNil(path.cameraTarget(fix(50, at: now, north: 60), meters: 1200))
        }
    }

    func testCameraLookAheadUsesTheSameSixtySecondPathAsCheckInPrediction() throws {
        let now = Date(), navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        let shape = [point(0), point(200), point(200, north: 400)]
        let route = DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 0.37, seconds: 60, roadWarning: false)
        let current = fix(100, at: now, speed: 10)
        XCTAssertTrue(navigation.start(route: route, points: shape, options: DriveOptions(), fix: current, now: now))
        let ahead = try XCTUnwrap(navigation.projectedPoint(fix: current, now: now, seconds: 60))
        XCTAssertEqual(navigation.cameraTarget(fix: current, roadAhead: nil), ahead)
        XCTAssertEqual(ahead.lon, point(200).lon, accuracy: 1e-9)
        XCTAssertEqual(ahead.lat, point(200, north: 400).lat, accuracy: 1e-9)
        let pose = DriveFollowCamera.pose(user: point(100), ahead: ahead, fallbackHeading: 90, speed: 10)
        XCTAssertLessThan(pose.heading, 30)
        navigation.stop()
    }

    func testRouteWindowIncludesExactBoundaryAndSkipsDuplicatePoints() throws {
        let shape = [point(0), point(100), point(100), point(200), point(300)]
        let distances: [Double] = [0, 100, 100, 200, 300]
        XCTAssertEqual(DriveGeometry.segment(at: 100, distances: distances), 0)
        XCTAssertEqual(DriveGeometry.segment(at: 101, distances: distances), 2)
        let match = try XCTUnwrap(DriveGeometry.match(point(100), shape: shape, distances: distances, near: 140))
        XCTAssertEqual(match.segment, 0)
        XCTAssertEqual(match.progress, 100, accuracy: 0.01)
    }

    func testCameraLookAheadClipsThePathAndDisablesItOffRoute() {
        let now = Date()
        let navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        navigation.start(route: route(), points: [point(0), point(1000)], options: DriveOptions(), fix: fix(100, at: now), now: now)
        let path = navigation.cameraLookAhead(meters: 200)
        XCTAssertEqual(path.first?.lon ?? 0, point(100).lon, accuracy: 0.000001)
        XCTAssertEqual(path.last?.lon ?? 0, point(300).lon, accuracy: 0.000001)
        navigation.update(fix(100, at: now.addingTimeInterval(1), north: 150), now: now.addingTimeInterval(1))
        XCTAssertTrue(navigation.cameraLookAhead(meters: 200).isEmpty)
        navigation.stop()
    }

    func testRoadMetadataAcceptsKnownLimitsButRejectsDifferentGeometry() throws {
        let shape = [point(0), point(500), point(1000)]
        let response: [String: Any] = ["shape": encode(shape), "edges": [
            ["begin_shape_index": 0, "end_shape_index": 1, "road_class": "motorway", "speed": 90, "speed_limit": 100],
            ["begin_shape_index": 1, "end_shape_index": 2, "road_class": "residential", "speed": 30, "speed_limit": "unlimited"]]]
        let data = try JSONSerialization.data(withJSONObject: response)
        let spans = try DriveRoadMetadata.decode(data, expected: shape)
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(try XCTUnwrap(spans[0].limit), 100 / 3.6, accuracy: 0.001)
        XCTAssertNil(spans[1].limit)
        XCTAssertEqual(spans[0].kind, .interstate)
        XCTAssertThrowsError(try DriveRoadMetadata.decode(data, expected: [point(0), point(500, north: 10), point(1000)]))
    }

    func testVerifiedLiveLimitRepairsOnlyTheSameRouteEdgeAndUpdatesETA() throws {
        let now = Date()
        var original = route()
        original.roads[0].limit = nil; original.roads[0].roadID = "same-edge"
        profile.record(kind: .highway, speed: 12, limit: 10, seconds: 5)
        let navigation = DriveNavigation(profile: profile)
        navigation.voiceEnabled = false
        navigation.start(route: original, points: [point(0), point(1000)], options: DriveOptions(), fix: fix(100, at: now), now: now)
        var reading = DriveRoadReading(point: point(100), timestamp: now, id: "other-edge", kind: .highway, limit: 10, heading: 90)
        navigation.acceptLiveRoadLimit(reading)
        XCTAssertNil(navigation.limit, "A nearby road's sign must not be assigned to the planned road")
        reading.id = "same-edge"
        navigation.acceptLiveRoadLimit(reading)
        XCTAssertEqual(navigation.limit, 10)
        XCTAssertEqual(navigation.route?.roads[0].limit, 10)
        XCTAssertEqual(navigation.remainingSeconds, 84, accuracy: 0.01, "900 m at the learned 12 m/s plus preserved router delay")
        navigation.stop()
    }

    func testManeuverDistancesContinueAcrossLegBoundaries() throws {
        let first = [point(0), point(500)], second = [point(500), point(1000)]
        let response: [String: Any] = ["trip": ["status": 0, "summary": ["length": 1, "time": 100], "legs": [
            ["shape": encode(first), "maneuvers": [["instruction": "Start", "begin_shape_index": 0], ["instruction": "Via", "begin_shape_index": 1]]],
            ["shape": encode(second), "maneuvers": [["instruction": "Continue", "begin_shape_index": 0], ["instruction": "Arrive", "begin_shape_index": 1]]]]]]
        let route = try XCTUnwrap(PrivacyRouting.decodeRoutes(JSONSerialization.data(withJSONObject: response), options: DriveOptions()).first)
        XCTAssertEqual(route.maneuvers.count, 4)
        XCTAssertEqual(route.maneuvers[2].distance, 500, accuracy: 0.1)
        XCTAssertEqual(route.maneuvers[3].distance, 1000, accuracy: 0.1)
    }

    private func encode(_ shape: [DrivePoint]) -> String {
        var result = "", previousLat = 0, previousLon = 0
        func component(_ delta: Int) -> String {
            var value = delta < 0 ? ~(delta << 1) : delta << 1
            var text = ""
            while value >= 32 { text.append(Character(UnicodeScalar((32 | (value & 31)) + 63)!)); value >>= 5 }
            text.append(Character(UnicodeScalar(value + 63)!)); return text
        }
        for point in shape {
            let lat = Int((point.lat * 1e6).rounded()), lon = Int((point.lon * 1e6).rounded())
            result += component(lat - previousLat) + component(lon - previousLon)
            previousLat = lat; previousLon = lon
        }
        return result
    }
}
