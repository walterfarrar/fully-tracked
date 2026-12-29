import Combine
import XCTest
@testable import FullyTracked

@MainActor
final class PrivacyMapModelTests: XCTestCase {
    func testThreeDriveChoicesPreserveRoadSettingsAndSelectTheirOwnCameraPolicy() async throws {
        var calls: [DriveOptions] = []
        let suite = "DriveChoices.\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = PrivacyMapModel(preferences: preferences, planRoute: { _, options in
            calls.append(options)
            return ([self.route()], [], "Test")
        })
        var base = model.options
        base.cameraPenaltyMiles = 17; base.avoidTolls = false; base.avoidDirt = true
        model.editOptions(base)
        model.editFrom("41, -87"); model.editTo("41.01, -87.01")
        let completed = expectation(description: "Three choices")
        let observation = model.$routes.filter { $0.count == 3 }.sink { _ in completed.fulfill() }
        model.find(current: nil, compareCameraModes: true)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(model.routes.compactMap(\.cameraStrategy), DriveCameraStrategy.allCases)
        XCTAssertEqual(calls, DriveCameraStrategy.allCases.map { $0.options(from: base) })
        for index in 0..<3 {
            model.selectRoute(index)
            XCTAssertEqual(model.activeOptions, calls[index], "Navigation and automatic rerouting must use the selected camera policy")
        }
        XCTAssertFalse(model.busy)
        observation.cancel()
    }

    func testFailedPolicyDoesNotHideUsableDriveChoices() async {
        let model = PrivacyMapModel(planRoute: { _, options in
            if options.usesReasonableAvoidance { throw RoutingFailure("Test policy unavailable") }
            return ([self.route()], [], "Test")
        })
        model.editFrom("41, -87"); model.editTo("41.01, -87.01")
        let completed = expectation(description: "Usable choices retained")
        let observation = model.$routes.filter { $0.count == 2 }.sink { _ in completed.fulfill() }
        model.find(current: nil, compareCameraModes: true)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(model.routes.compactMap(\.cameraStrategy), [.minimum, .unrestricted])
        XCTAssertEqual(model.routeChoiceErrors[.reasonable], "Test policy unavailable")
        observation.cancel()
    }

    func testOfflineFallbackDoesNotSuppressCameraDownloadsForAnHour() {
        let now = Date()
        let online = CameraIndexFreshness(checkedAt: now, savedAt: now, fallback: false)
        let offline = CameraIndexFreshness(checkedAt: now, savedAt: now.addingTimeInterval(-86400), fallback: true)
        XCTAssertTrue(online.canReuse(at: now.addingTimeInterval(3599)))
        XCTAssertFalse(online.canReuse(at: now.addingTimeInterval(3600)))
        XCTAssertTrue(offline.canReuse(at: now.addingTimeInterval(299)))
        XCTAssertFalse(offline.canReuse(at: now.addingTimeInterval(300)))
    }

    func testStationaryDriveRefreshesCamerasAndHiddenMarkersStillAllowMonitoring() async {
        let point = DrivePoint(lat: 41, lon: -87), now = Date()
        let first = MappedCamera(id: "one", point: point, brand: "Flock", operatorName: "")
        var calls = 0
        let loaded = expectation(description: "Automatic camera refresh")
        loaded.expectedFulfillmentCount = 2
        let model = PrivacyMapModel(loadCameras: { _, _ in
            calls += 1
            loaded.fulfill()
            return CameraLoad(points: calls == 1 ? [first] : [])
        })
        model.showCameras = false; model.monitorCameras = true
        let firstLoaded = expectation(description: "First cameras installed")
        let observation = model.$cameras.filter { !$0.isEmpty }.prefix(1).sink { _ in firstLoaded.fulfill() }
        model.nearby(point, now: now)
        await fulfillment(of: [firstLoaded], timeout: 2)
        model.nearby(point, now: now.addingTimeInterval(30))
        XCTAssertEqual(calls, 1, "Timer polling must reuse a fresh nearby index")
        model.nearby(point, now: now.addingTimeInterval(601))
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(calls, 2, "A stationary map must refresh without another GPS movement")
        observation.cancel()
    }

    func testCachedCameraSelectionOnlyPublishesWhenCrossingRadius() async {
        let now = Date()
        let origin = DrivePoint(lat: 0, lon: 0)
        let camera = MappedCamera(id: "edge", point: DrivePoint(lat: 0, lon: 0.0288), brand: "", operatorName: "")
        let model = PrivacyMapModel(loadCameras: { _, _ in CameraLoad(points: [camera]) })
        model.radiusMiles = 2
        let ready = expectation(description: "Initial camera selection")
        let initial = model.$cameras.filter { !$0.isEmpty }.prefix(1).sink { _ in ready.fulfill() }
        model.nearby(origin, now: now)
        await fulfillment(of: [ready], timeout: 2)
        var updates = 0
        let observation = model.$cameras.dropFirst().sink { _ in updates += 1 }
        model.nearby(DrivePoint(lat: 0, lon: 0.00001), now: now.addingTimeInterval(1))
        XCTAssertEqual(updates, 0)
        model.nearby(DrivePoint(lat: 0, lon: -0.001), now: now.addingTimeInterval(2))
        XCTAssertTrue(model.cameras.isEmpty)
        XCTAssertEqual(updates, 1)
        model.nearby(origin, now: now.addingTimeInterval(3))
        XCTAssertEqual(model.cameras, [camera])
        initial.cancel()
        observation.cancel()
    }

    func testFailedCameraRefreshRetainsExistingMarkersAndThrottlesRetries() async {
        let point = DrivePoint(lat: 41, lon: -87), now = Date()
        let camera = MappedCamera(id: "one", point: point, brand: "Flock", operatorName: "")
        var calls = 0
        let model = PrivacyMapModel(loadCameras: { _, _ in
            calls += 1
            if calls == 1 { return CameraLoad(points: [camera]) }
            throw RoutingFailure("Offline")
        })
        let ready = expectation(description: "Initial cameras")
        let observation = model.$cameras.filter { !$0.isEmpty }.prefix(1).sink { _ in ready.fulfill() }
        model.nearby(point, now: now)
        await fulfillment(of: [ready], timeout: 2)
        let failed = expectation(description: "Refresh failed")
        let status = model.$cameraStatus.filter { $0.contains("Offline") }.prefix(1).sink { _ in failed.fulfill() }
        model.nearby(point, now: now.addingTimeInterval(601))
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(model.cameras.map(\.id), [camera.id])
        model.nearby(point, now: now.addingTimeInterval(602))
        XCTAssertEqual(calls, 2)
        observation.cancel(); status.cancel()
    }

    private func route() -> DriveRoute {
        let shape = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41.01, lon: -87.01)]
        return DriveRoute(shape: shape, legs: [shape], instructions: ["Continue."], miles: 1, seconds: 120, roadWarning: false)
    }

    func testSelectingAlternateUpdatesFallbackWarning() {
        let model = PrivacyMapModel()
        var fallback = route()
        fallback.fallbackWarnings = ["uses toll roads"]
        model.routes = [route(), fallback]
        model.selectRoute(1)
        XCTAssertEqual(model.routeStatus, fallback.fallbackSummary)
        model.selectRoute(0)
        XCTAssertFalse(model.routeStatus.contains("Best available"))
        XCTAssertTrue(model.routeStatus.contains("Avoids mapped camera zones"))
    }

    func testUnchangedFieldWritesDoNotCancelRoutingOrRemoveCompletedRoute() async {
        let expected = route()
        let model = PrivacyMapModel(planRoute: { _, _ in
            (routes: [expected], cameras: [], source: "Test")
        })
        model.editFrom("41, -87")
        model.editTo("41.01, -87.01")
        let completed = expectation(description: "Route ready")
        let observation = model.$routes.dropFirst().filter { !$0.isEmpty }.sink { _ in completed.fulfill() }

        model.find(current: nil)
        XCTAssertTrue(model.busy)
        // TextField focus/commit callbacks can arrive after Find route is tapped.
        model.editFrom(model.from)
        model.editTo(model.to)
        model.editOptions(model.options)
        XCTAssertTrue(model.busy)
        await fulfillment(of: [completed], timeout: 2)

        let status = model.routeStatus
        model.editFrom(model.from)
        model.editTo(model.to)
        model.editOptions(model.options)
        XCTAssertEqual(model.activeRoute?.id, expected.id)
        XCTAssertEqual(model.points.count, 2)
        XCTAssertEqual(model.routeStatus, status)
        XCTAssertFalse(model.busy)
        observation.cancel()
    }

    func testActualAddressEditClearsTheDisplayedRoute() {
        let model = PrivacyMapModel()
        model.routes = [route()]
        model.points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41.01, lon: -87.01)]
        model.editTo("Different destination")
        XCTAssertNil(model.activeRoute)
        XCTAssertTrue(model.points.isEmpty)
        XCTAssertEqual(model.routeStatus, "Route changed. Tap Find route to calculate.")
    }

    func testActualAvoidanceEditClearsRouteAndPreservesViaPoints() {
        let model = PrivacyMapModel()
        model.routes = [route()]
        model.points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41.01, lon: -87.01)]
        var options = model.options
        options.avoidTolls.toggle()
        model.editOptions(options)
        XCTAssertNil(model.activeRoute)
        XCTAssertEqual(model.points.count, 2)
        XCTAssertEqual(model.options, options)
    }

    func testEditedRequestCannotReplaceRouteStateWhenItsResultArrivesLate() async {
        let expected = route()
        let started = expectation(description: "Request started")
        let finished = expectation(description: "Request finished")
        let gate = AsyncStream<Void>.makeStream()
        let model = PrivacyMapModel(planRoute: { _, _ in
            started.fulfill()
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            finished.fulfill()
            return (routes: [expected], cameras: [], source: "Test")
        })
        model.editFrom("41, -87")
        model.editTo("41.01, -87.01")
        model.find(current: nil)
        await fulfillment(of: [started], timeout: 2)

        model.editTo("Changed while calculating")
        gate.continuation.yield(())
        gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertNil(model.activeRoute)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.routeStatus, "Route changed. Tap Find route to calculate.")
    }
}
