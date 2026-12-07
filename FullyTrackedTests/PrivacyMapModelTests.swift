import Combine
import XCTest
@testable import FullyTracked

@MainActor
final class PrivacyMapModelTests: XCTestCase {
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
        XCTAssertTrue(model.routeStatus.contains("Avoids known camera buffers"))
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
