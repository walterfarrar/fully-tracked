import CoreLocation
import Combine
import XCTest
@testable import FullyTracked

@MainActor
final class RouteAnchorTests: XCTestCase {
    private let start = DrivePoint(lat: 41, lon: -87)
    private let via = DrivePoint(lat: 41.005, lon: -87.003, isDragged: true)
    private let end = DrivePoint(lat: 41.01, lon: -87.01)

    private func route(_ legs: [[DrivePoint]]) -> DriveRoute {
        DriveRoute(shape: legs.flatMap { $0 }, legs: legs, instructions: [], miles: 1, seconds: 120, roadWarning: false)
    }

    func testDraggedPointsSearchForNearestRoadAndAllowUTurns() throws {
        let request = try PrivacyRouting.payload(points: [start, via, end], options: DriveOptions(), cameras: [])
        let locations = try XCTUnwrap(request["locations"] as? [[String: Any]])
        XCTAssertEqual(locations.compactMap { $0["type"] as? String }, ["break", "break", "break"])
        XCTAssertEqual(locations[1]["search_cutoff"] as? Double, 35_000)
        XCTAssertEqual(locations[1]["radius"] as? Int, 0)
        XCTAssertEqual(locations[1]["node_snap_tolerance"] as? Int, 0)
        XCTAssertNil(locations[0]["search_cutoff"], "Address searches keep their normal road correlation")
        let movedEndpoint = try PrivacyRouting.payload(points: [via, end], options: DriveOptions(), cameras: [])
        XCTAssertEqual((movedEndpoint["locations"] as? [[String: Any]])?[0]["search_cutoff"] as? Double, 35_000)
        var explicitStop = via; explicitStop.isDragged = false
        let explicitRequest = try PrivacyRouting.payload(points: [start, explicitStop, end], options: DriveOptions(), cameras: [])
        XCTAssertEqual((explicitRequest["locations"] as? [[String: Any]])?[1]["search_cutoff"] as? Double, 30)
    }

    func testRouteMustReachBothSidesOfEachViaInTheRequestedOrder() {
        XCTAssertTrue(PrivacyRouting.reachesAnchors(route([[start, via], [via, end]]), points: [start, via, end]))
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[start, end]]), points: [start, via, end]))
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[start, via], [start, end]]), points: [start, via, end]))
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[via, end], [start, via]]), points: [start, via, end]))
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[], [via, end]]), points: [start, via, end]))
        let nearby = DrivePoint(lat: via.lat + 0.0001, lon: via.lon)
        XCTAssertTrue(PrivacyRouting.reachesAnchors(route([[start, nearby], [nearby, end]]), points: [start, via, end]))
        let far = DrivePoint(lat: via.lat + 0.001, lon: via.lon)
        XCTAssertTrue(PrivacyRouting.reachesAnchors(route([[start, far], [far, end]]), points: [start, via, end]))
        var explicitStop = via; explicitStop.isDragged = false
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[start, far], [far, end]]), points: [start, explicitStop, end]))
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[start, via], [nearby, end]]), points: [start, via, end]), "Legs must meet at the same snapped point")
        let outsideSearch = DrivePoint(lat: via.lat + 0.5, lon: via.lon)
        XCTAssertFalse(PrivacyRouting.reachesAnchors(route([[start, outsideSearch], [outsideSearch, end]]), points: [start, via, end]))
    }

    func testDraggedEndpointMovesToItsRoutedRoadPosition() throws {
        let snapped = try XCTUnwrap(PrivacyRouting.snappedPoints(for: route([[start, end]]), requested: [via, end]))
        XCTAssertEqual(snapped[0].lat, start.lat)
        XCTAssertEqual(snapped[0].lon, start.lon)
        XCTAssertTrue(snapped[0].isDragged)
        XCTAssertEqual(snapped[1], end)
    }

    func testReleaseCommitsSnappedViaInsteadOfOffRoadFingerPosition() async {
        let snapped = DrivePoint(lat: via.lat + 0.001, lon: via.lon)
        let ready = expectation(description: "Snapped route committed")
        let model = PrivacyMapModel(planRoute: { points, _ in
            XCTAssertEqual(points[1], self.via)
            return (routes: [self.route([[self.start, snapped], [snapped, self.end]])], cameras: [], source: "Test")
        })
        model.points = [start, end]
        // The final status is emitted after the snapped point is committed.
        let observation = model.$routeStatus.filter { $0.contains("Drag + handles") }.prefix(1).sink { _ in ready.fulfill() }
        model.moveHandle(leg: 0, pointIndex: nil, to: via.coordinate)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(model.points[1].lat, snapped.lat)
        XCTAssertEqual(model.points[1].lon, snapped.lon)
        XCTAssertTrue(model.points[1].isDragged)
        XCTAssertEqual(model.activeRoute?.legs[0].last, snapped)
        observation.cancel()
    }

    func testMissedDropIsRejectedAndPointRemainsAvailableToMove() async {
        let wrong = route([[start, end]])
        let completed = expectation(description: "Missed anchor rejected")
        let model = PrivacyMapModel(planRoute: { points, _ in
            XCTAssertEqual(points.count, 3)
            XCTAssertEqual(points[1], self.via)
            return (routes: [wrong], cameras: [], source: "Test")
        })
        model.points = [start, end]; model.routes = [wrong]
        let observation = model.$routeStatus.filter { $0 == PrivacyRouting.anchorFailure }.prefix(1).sink { _ in completed.fulfill() }
        model.moveHandle(leg: 0, pointIndex: nil, to: via.coordinate)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertNil(model.activeRoute)
        XCTAssertEqual(model.points, [start, via, end])
        XCTAssertEqual(model.routeStatus, PrivacyRouting.anchorFailure)
        XCTAssertTrue(model.preserveRouteViewport)
        observation.cancel()
    }

    func testViaCanBeMovedAndRemovedWithoutChangingEndpoints() async {
        let completed = expectation(description: "Route via drop")
        let model = PrivacyMapModel(planRoute: { points, _ in
            let legs = zip(points, points.dropFirst()).map { [$0.0, $0.1] }
            return (routes: [self.route(legs)], cameras: [], source: "Test")
        })
        model.points = [start, end]
        let observation = model.$routes.filter { !$0.isEmpty }.sink { _ in completed.fulfill() }
        model.moveHandle(leg: 0, pointIndex: nil, to: via.coordinate)
        await fulfillment(of: [completed], timeout: 2)
        observation.cancel()
        XCTAssertNotNil(model.activeRoute)
        let removed = expectation(description: "Via removed")
        let removal = model.$routes.dropFirst().filter { !$0.isEmpty }.sink { _ in removed.fulfill() }
        model.removeViaPoint(at: 1)
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertEqual(model.points, [start, end])
        removal.cancel()
    }

    func testLivePreviewUpdatesBeforeReleaseWithoutCommittingPoints() async {
        let ready = expectation(description: "Preview displayed while finger is down")
        var requests = 0
        let model = PrivacyMapModel(planRoute: { points, _ in
            requests += 1
            return (routes: [self.route(zip(points, points.dropFirst()).map { [$0.0, $0.1] })], cameras: [], source: "Test")
        })
        model.points = [start, end]
        let observation = model.$dragPreviewRoute.compactMap { $0 }.sink { _ in ready.fulfill() }
        model.beginRouteDrag()
        for _ in 0..<20 { model.previewHandle(leg: 0, pointIndex: nil, to: via.coordinate) }
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertTrue(model.isDraggingRoute)
        XCTAssertEqual(model.points, [start, end], "Preview must not add twenty via points")
        XCTAssertEqual(requests, 1, "Pointer updates should coalesce into one calculation")
        XCTAssertNotNil(model.dragPreviewRoute)
        model.endRouteDrag()
        XCTAssertNil(model.dragPreviewRoute)
        observation.cancel()
    }

    func testTemporaryPreviewFailureKeepsLastUsableRouteWhileDragging() async {
        let ready = expectation(description: "Off-road preview ready")
        let failed = expectation(description: "Next pointer position unavailable")
        let snapped = DrivePoint(lat: via.lat + 0.001, lon: via.lon)
        var requests = 0
        let model = PrivacyMapModel(planRoute: { _, _ in
            requests += 1
            if requests > 1 { throw RoutingFailure("No nearby road") }
            return (routes: [self.route([[self.start, snapped], [snapped, self.end]])], cameras: [], source: "Test")
        })
        model.points = [start, end]
        let preview = model.$dragPreviewRoute.compactMap { $0 }.prefix(1).sink { _ in ready.fulfill() }
        let status = model.$routeStatus.filter { $0 == "No nearby road" }.prefix(1).sink { _ in failed.fulfill() }
        model.beginRouteDrag()
        model.previewHandle(leg: 0, pointIndex: nil, to: via.coordinate)
        await fulfillment(of: [ready], timeout: 5)
        let lastRoute = model.dragPreviewRoute?.id
        model.previewHandle(leg: 0, pointIndex: nil, to: end.coordinate)
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(model.dragPreviewRoute?.id, lastRoute)
        XCTAssertEqual(model.points, [start, end], "Snapping previews must not commit pointer positions")
        model.endRouteDrag()
        preview.cancel(); status.cancel()
    }

    func testFindingAgainAfterChangingAvoidanceKeepsDraggedVia() async {
        let ready = expectation(description: "Recalculated through retained via")
        let model = PrivacyMapModel(planRoute: { points, _ in
            XCTAssertEqual(points, [self.start, self.via, self.end])
            return (routes: [self.route([[self.start, self.via], [self.via, self.end]])], cameras: [], source: "Test")
        })
        model.from = "41, -87"; model.to = "41.01, -87.01"
        model.points = [start, via, end]
        var options = model.options; options.avoidTolls.toggle(); model.editOptions(options)
        let observation = model.$routes.filter { !$0.isEmpty }.sink { _ in ready.fulfill() }
        model.find(current: nil)
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(model.points.count, 3)
        observation.cancel()
    }

    func testPreviewCoalescesLatestPointWhileCalculationIsRunning() async {
        let first = expectation(description: "First preview starts")
        let second = expectation(description: "Latest preview starts next")
        let gate = AsyncStream<Void>.makeStream()
        let latest = DrivePoint(lat: via.lat + 0.0001, lon: via.lon, isDragged: true)
        var requests = 0
        let model = PrivacyMapModel(planRoute: { points, _ in
            requests += 1
            if requests == 1 {
                first.fulfill()
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
            } else {
                XCTAssertEqual(points[1], latest)
                second.fulfill()
            }
            return (routes: [self.route(zip(points, points.dropFirst()).map { [$0.0, $0.1] })], cameras: [], source: "Test")
        })
        model.points = [start, end]; model.beginRouteDrag()
        model.previewHandle(leg: 0, pointIndex: nil, to: via.coordinate)
        await fulfillment(of: [first], timeout: 5)
        for _ in 0..<20 { model.previewHandle(leg: 0, pointIndex: nil, to: latest.coordinate) }
        XCTAssertEqual(requests, 1, "Do not start competing calculations")
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [second], timeout: 5)
        model.endRouteDrag()
        XCTAssertEqual(requests, 2)
    }

    func testReleasedDragDiscardsLatePreviewResults() async {
        let started = expectation(description: "Preview in progress")
        let finished = expectation(description: "Canceled preview returned")
        let gate = AsyncStream<Void>.makeStream()
        let model = PrivacyMapModel(planRoute: { points, _ in
            started.fulfill()
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            finished.fulfill()
            return (routes: [self.route(zip(points, points.dropFirst()).map { [$0.0, $0.1] })], cameras: [], source: "Test")
        })
        model.points = [start, end]; model.beginRouteDrag()
        model.previewHandle(leg: 0, pointIndex: nil, to: via.coordinate)
        await fulfillment(of: [started], timeout: 5)
        model.endRouteDrag()
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertNil(model.dragPreviewRoute)
        XCTAssertFalse(model.isDraggingRoute)
        XCTAssertEqual(model.points, [start, end])
    }
}
