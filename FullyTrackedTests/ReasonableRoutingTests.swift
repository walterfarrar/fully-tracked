import XCTest
@testable import FullyTracked

final class ReasonableRoutingTests: XCTestCase {
    private let points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41, lon: -86.98)]
    private var cameras: [MappedCamera] {
        [-86.995, -86.985].enumerated().map { index, lon in
            MappedCamera(id: "test-\(index)", point: DrivePoint(lat: 41, lon: lon), brand: "Test", operatorName: "")
        }
    }
    private var clearShape: [DrivePoint] {
        [points[0], DrivePoint(lat: 41.003, lon: -87), DrivePoint(lat: 41.003, lon: -86.98), points[1]]
    }
    private var partialShape: [DrivePoint] {
        [points[0], DrivePoint(lat: 41.003, lon: -87), DrivePoint(lat: 41.003, lon: -86.99), DrivePoint(lat: 41, lon: -86.99), points[1]]
    }
    private func route(_ shape: [DrivePoint], minutes: Double, toll: Bool = false) -> DriveRoute {
        DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 10, seconds: minutes * 60, roadWarning: false, usesTolls: toll)
    }
    private func search(options: DriveOptions, routes: [DriveRoute]) async throws -> DriveRoute {
        let result = try await RouteFallbackPlanner.search(points: points, requested: options, loadCameras: { _ in
            CameraLoad(points: self.cameras, source: "Test")
        }, requestRoutes: { _, _, exclusions in
            if !exclusions.isEmpty { throw RoutingFailure("No further detour") }
            return routes
        })
        return try XCTUnwrap(result.routes.first)
    }

    func testLongZeroCameraRouteDoesNotHideCheaperMixedRoute() async throws {
        let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5)
        // The zero-camera route is deliberately returned first.
        let best = try await search(options: options, routes: [route(clearShape, minutes: 35), route(points, minutes: 20)])
        XCTAssertEqual(best.seconds, 20 * 60, "ETA must remain actual driving time")
        XCTAssertEqual(best.cameraEncounters, 2)
        XCTAssertEqual(best.cameraAdjustedSeconds, 30 * 60)
        XCTAssertTrue(best.usesReasonableAvoidance)
        XCTAssertFalse(best.isFallback, "An intentional priced-camera choice is not a failed avoidance search")
        XCTAssertTrue(best.cameraTradeoffSummary.contains("20 min driving + 10 min camera penalty"))
    }

    func testRaisingCameraPriceChangesWinnerToZeroCameraRoute() async throws {
        let best = try await search(options: DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 10),
                                    routes: [route(points, minutes: 20), route(clearShape, minutes: 35)])
        XCTAssertEqual(best.seconds, 35 * 60)
        XCTAssertEqual(best.cameraEncounters, 0)
        XCTAssertEqual(best.cameraAdjustedSeconds, 35 * 60)
    }

    func testShortEnoughZeroCameraDetourIsWorthItsDrivingTime() async throws {
        let best = try await search(options: DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5),
                                    routes: [route(points, minutes: 20), route(clearShape, minutes: 26)])
        XCTAssertEqual(best.seconds, 26 * 60)
        XCTAssertEqual(best.cameraEncounters, 0)
    }

    func testFasterLaterPredictionForSamePathReplacesEarlierCandidate() async throws {
        var requests = 0
        let result = try await RouteFallbackPlanner.search(points: points,
            requested: DriveOptions(reasonableCameraAvoidance: true), loadCameras: { _ in
                CameraLoad(points: self.cameras, source: "Test")
            }, requestRoutes: { _, _, exclusions in
                if !exclusions.isEmpty { throw RoutingFailure("No other detour") }
                requests += 1
                return [self.route(self.points, minutes: 20), self.route(self.clearShape, minutes: requests == 1 ? 35 : 26)]
            })
        XCTAssertEqual(result.routes.first?.seconds, 26 * 60)
        XCTAssertEqual(result.routes.first?.cameraEncounters, 0)
    }

    func testTurningReasonableOffKeepsCameraFirstBehavior() async throws {
        let best = try await search(options: DriveOptions(), routes: [route(points, minutes: 20), route(clearShape, minutes: 35)])
        XCTAssertEqual(best.cameraEncounters, 0)
        XCTAssertEqual(best.seconds, 35 * 60)
        XCTAssertFalse(best.usesReasonableAvoidance)
    }

    func testZeroCameraPriceChoosesFastestAndDoesNotRequestCameraDetours() async throws {
        let result = try await RouteFallbackPlanner.search(points: points,
            requested: DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 0), loadCameras: { _ in
                CameraLoad(points: self.cameras, source: "Test")
            }, requestRoutes: { _, _, exclusions in
                XCTAssertTrue(exclusions.isEmpty)
                return [self.route(self.clearShape, minutes: 35), self.route(self.points, minutes: 20)]
            })
        XCTAssertEqual(result.routes.first?.seconds, 20 * 60)
        XCTAssertEqual(result.routes.first?.cameraEncounters, 2)
        XCTAssertEqual(result.routes.first?.cameraAdjustedSeconds, 20 * 60)
    }

    func testDisablingCameraAvoidanceIgnoresSavedTradeoffMode() async throws {
        let result = try await RouteFallbackPlanner.search(points: points,
            requested: DriveOptions(avoidCameras: false, reasonableCameraAvoidance: true, cameraPenaltyMinutes: 60), loadCameras: { _ in
                XCTFail("Camera avoidance is disabled")
                return CameraLoad(points: [], source: "Test")
            }, requestRoutes: { _, _, _ in [self.route(self.clearShape, minutes: 35), self.route(self.points, minutes: 20)] })
        XCTAssertEqual(result.routes.first?.seconds, 20 * 60)
        XCTAssertEqual(result.routes.first?.usesReasonableAvoidance, false)
    }

    func testIndividualCameraDetourCanBeatBothFastestAndZeroCameraRoutes() async throws {
        let result = try await RouteFallbackPlanner.search(points: points,
            requested: DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5), loadCameras: { _ in
                CameraLoad(points: self.cameras, source: "Test")
            }, requestRoutes: { received, _, exclusions in
                XCTAssertEqual(received.first, self.points.first)
                XCTAssertEqual(received.last, self.points.last)
                if !exclusions.cameras.isEmpty || exclusions.roads.count > 1 { throw RoutingFailure("Full avoidance blocked") }
                if let cut = exclusions.roads.first {
                    guard cut.lon < -86.99 else { throw RoutingFailure("Second camera unavoidable") }
                    return [self.route(self.partialShape, minutes: 22)]
                }
                return [self.route(self.clearShape, minutes: 45), self.route(self.points, minutes: 20)]
            })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertEqual(best.seconds, 22 * 60)
        XCTAssertEqual(best.cameraEncounters, 1)
        XCTAssertEqual(best.cameraAdjustedSeconds, 27 * 60)
    }

    func testCameraPriceDoesNotSilentlyOverrideTollPreference() async throws {
        let best = try await search(options: DriveOptions(reasonableCameraAvoidance: true),
            routes: [route(clearShape, minutes: 5, toll: true), route(points, minutes: 20)])
        XCTAssertFalse(best.usesTolls)
        XCTAssertEqual(best.cameraEncounters, 2)
        XCTAssertFalse(best.roadWarning)
    }

    func testUnavailableCameraDataNeverProducesAVerifiedScore() async throws {
        let result = try await RouteFallbackPlanner.search(points: points,
            requested: DriveOptions(reasonableCameraAvoidance: true), loadCameras: { _ in
                throw RoutingFailure("No camera data")
            }, requestRoutes: { _, _, _ in [self.route(self.points, minutes: 20)] })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertTrue(best.cameraCoverageUnknown)
        XCTAssertTrue(best.isFallback)
        XCTAssertTrue(best.cameraTradeoffSummary.contains("cannot be verified"))
        XCTAssertFalse(best.cameraTradeoffSummary.contains("0 mapped"))
    }

    func testEqualScorePrefersFewerCameras() {
        var fast = route(points, minutes: 20); fast.cameraEncounters = 1
        let clear = route(clearShape, minutes: 25)
        let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5)
        XCTAssertTrue(RouteFallbackPlanner.preferred(clear, over: fast, options: options))
    }

    @MainActor func testModeAndPricePersistAndChangingThemClearsStaleRoute() throws {
        let suite = "ReasonableRoutingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PrivacyMapModel(preferences: defaults)
        XCTAssertFalse(model.options.reasonableCameraAvoidance)
        XCTAssertEqual(model.options.cameraPenaltyMinutes, 5)
        model.points = points; model.routes = [route(points, minutes: 20)]
        var options = model.options
        options.reasonableCameraAvoidance = true; options.cameraPenaltyMinutes = 7
        model.editOptions(options)
        XCTAssertTrue(model.routes.isEmpty)
        XCTAssertEqual(model.points, points)
        let restored = PrivacyMapModel(preferences: defaults)
        XCTAssertTrue(restored.options.reasonableCameraAvoidance)
        XCTAssertEqual(restored.options.cameraPenaltyMinutes, 7)
        options.cameraPenaltyMinutes = -1; restored.editOptions(options)
        XCTAssertEqual(restored.options.cameraPenaltyMinutes, 0)
        XCTAssertEqual(PrivacyMapModel(preferences: defaults).options.cameraPenaltyMinutes, 0)
    }

    @MainActor func testSelectedMixedRouteShowsTradeoffInsteadOfClaimingCameraAvoidance() throws {
        let index = try RouteCameraIndex(cameras: cameras)
        let options = DriveOptions(reasonableCameraAvoidance: true)
        let mixed = RouteFallbackPlanner.assess(route(points, minutes: 20), requested: options, index: index, cameraVerified: true)
        let model = PrivacyMapModel()
        model.routes = [mixed]
        model.selectRoute(0)
        XCTAssertTrue(model.routeStatus.contains("2 mapped cameras"))
        XCTAssertTrue(model.routeStatus.contains("30 min score"))
        XCTAssertFalse(model.routeStatus.contains("Avoids mapped camera zones"))
        XCTAssertEqual(model.activeRoute?.seconds, 20 * 60)
    }
}
