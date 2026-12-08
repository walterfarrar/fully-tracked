import XCTest
@testable import FullyTracked

final class ReasonableRoutingTests: XCTestCase {
    func testLocalDetourKeepsAnExistingBypassAndRejectsAnExpensiveSecondDetour() async throws {
        let start = DrivePoint(lat: 41, lon: -87), end = DrivePoint(lat: 41, lon: -86.94)
        let earlierBypass = DrivePoint(lat: 41.004, lon: -86.951)
        let original = [start, DrivePoint(lat: 41, lon: -86.957), earlierBypass, end]
        let mapped = [-86.99, -86.973, -86.951].enumerated().map { i, lon in
            MappedCamera(id: "passage-\(i)", point: DrivePoint(lat: 41, lon: lon), brand: "Test", operatorName: "")
        }
        let index = try RouteCameraIndex(cameras: mapped)
        XCTAssertEqual(index.encounters(original).map(\.id), [mapped[0].id, mapped[1].id])
        let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5)
        let result = try await RouteFallbackPlanner.search(points: [start, end], requested: options, loadCameras: { _ in
            CameraLoad(points: mapped, source: "Test")
        }, requestRoutes: { stops, _, exclusions in
            if stops == [start, end], exclusions.isEmpty { return [self.route(original, minutes: 31)] }
            guard stops.count == 2, stops.allSatisfy(\.isSteering), let cut = exclusions.roads.first else { return [] }
            let via = DrivePoint(lat: 41.003, lon: cut.lon)
            return [self.route([stops[0], via, stops[1]], minutes: 2)]
        }, matchTrace: { legs, _ in
            let joined = try XCTUnwrap(legs.first)
            XCTAssertTrue(joined.contains(earlierBypass), "Improving one passage must keep the existing bypass.")
            let remaining = index.encounters(joined).map(\.id)
            let minutes: Double = remaining.isEmpty ? 39 : remaining.contains(mapped[0].id) ? 32.3 : 38
            return self.route(joined, minutes: minutes)
        })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertEqual(best.cameraEncounters, 1)
        XCTAssertEqual(best.seconds, 32.3 * 60, accuracy: 0.001)
        XCTAssertTrue(best.shape.contains(earlierBypass))
        XCTAssertEqual(index.encounters(best.shape).map(\.id), [mapped[0].id])
    }

    func testWholeTripTraceRejectsMissingRoadOrStop() {
        let a = DrivePoint(lat: 41, lon: -87), b = DrivePoint(lat: 41, lon: -86.99)
        let c = DrivePoint(lat: 41, lon: -86.98), bypass = DrivePoint(lat: 41.002, lon: -86.985)
        let planned = [[a, b], [b, bypass, c]]
        XCTAssertTrue(LocalRouteRefinement.matches(planned, planned))
        XCTAssertFalse(LocalRouteRefinement.matches(planned, [[a, b], [b, c]]))
        XCTAssertFalse(LocalRouteRefinement.matches(planned, [[a, b, bypass, c]]))
        XCTAssertFalse(LocalRouteRefinement.matches(planned, [[b], [b, bypass, c]]))
    }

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

    func testNearbyCameraPairGetsSharedBypassAtFiveAndTenMinutes() async throws {
        let stops = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41, lon: -86.96)]
        let mapped = [-86.995, -86.985, -86.975, -86.965].enumerated().map { i, lon in
            MappedCamera(id: "corridor-\(i)", point: DrivePoint(lat: 41, lon: lon), brand: "Test", operatorName: "")
        }
        let bypass = [stops[0], DrivePoint(lat: 41, lon: -86.98), DrivePoint(lat: 41.003, lon: -86.98),
                      DrivePoint(lat: 41.003, lon: -86.96), stops[1]]
        let clear = [stops[0], DrivePoint(lat: 41.006, lon: -87), DrivePoint(lat: 41.006, lon: -86.96), stops[1]]
        let index = try RouteCameraIndex(cameras: mapped)
        let baseline = route(stops, minutes: 30)
        XCTAssertEqual(index.encounters(baseline.shape).count, 4)
        XCTAssertEqual(index.encounters(bypass).count, 2)
        for price in [5, 10] {
            let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: price)
            var sharedBypassRequested = false
            let result = try await RouteFallbackPlanner.search(points: stops, requested: options, loadCameras: { _ in
                CameraLoad(points: mapped, source: "Test")
            }, requestRoutes: { received, _, exclusions in
                XCTAssertEqual(received.first, stops.first)
                XCTAssertEqual(received.last, stops.last)
                if !exclusions.cameras.isEmpty { throw RoutingFailure("Area blocks unrelated roads") }
                if exclusions.roads.count == 2, exclusions.roads.allSatisfy({ $0.lon > -86.98 }) {
                    sharedBypassRequested = true
                    return [self.route(bypass, minutes: 33)]
                }
                if !exclusions.roads.isEmpty { throw RoutingFailure("Only the shared bypass is available") }
                return [baseline, self.route(clear, minutes: 60)]
            })
            let best = try XCTUnwrap(result.routes.first)
            XCTAssertTrue(sharedBypassRequested, "Must try skipping the camera pair together, not only one at a time")
            XCTAssertEqual(best.shape, bypass)
            XCTAssertEqual(best.seconds, 33 * 60)
            XCTAssertEqual(best.cameraEncounters, 2)
            XCTAssertEqual(best.cameraAdjustedSeconds, Double(33 + 2 * price) * 60)
        }
    }

    func testPositivePriceChangesRankingButNotRouterQueries() async throws {
        let alternatives = [route(points, minutes: 30), route(partialShape, minutes: 38), route(clearShape, minutes: 55)]
        func run(_ price: Int) async throws -> (Set<String>, DriveRoute) {
            var queries = Set<String>()
            let result = try await RouteFallbackPlanner.search(points: points,
                requested: DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: price), loadCameras: { _ in
                    CameraLoad(points: self.cameras, source: "Test")
                }, requestRoutes: { received, applied, exclusions in
                    let payload = try PrivacyRouting.payload(points: received, options: applied, cameras: exclusions.cameras,
                                                             roadPoints: exclusions.roads, roadCosts: exclusions.roadCosts)
                    queries.insert(try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]).base64EncodedString())
                    if !exclusions.isEmpty { throw RoutingFailure("No further detour") }
                    return alternatives
                })
            return (queries, try XCTUnwrap(result.routes.first))
        }
        let five = try await run(5), ten = try await run(10)
        XCTAssertEqual(five.0, ten.0, "Changing the positive camera price must rescore the same candidate search")
        XCTAssertEqual(five.1.seconds, 30 * 60)
        XCTAssertEqual(ten.1.seconds, 38 * 60)
    }

    func testOverlappingCameraZonesEachContributeTheirFullPenalty() throws {
        var second = cameras[0]
        second.id = "another-camera-on-same-road"
        let index = try RouteCameraIndex(cameras: [cameras[0], second])
        let assessed = RouteFallbackPlanner.assess(route(points, minutes: 20),
            requested: DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 5), index: index, cameraVerified: true)
        XCTAssertEqual(assessed.cameraEncounters, 2)
        XCTAssertEqual(assessed.cameraAdjustedSeconds, 30 * 60, "Two cameras must add ten minutes, even where their zones overlap")
    }

    func testRouteEngineCanFindLowerScoreWithCameraCostsBeforeFinalRanking() async throws {
        let mapped = [-86.997, -86.994, -86.988, -86.984].enumerated().map { index, lon in
            MappedCamera(id: "cost-\(index)", point: DrivePoint(lat: 41, lon: lon), brand: "Test", operatorName: "")
        }
        let direct = route(points, minutes: 30)
        let mixed = route(partialShape, minutes: 31)
        let clear = route(clearShape, minutes: 47)
        let index = try RouteCameraIndex(cameras: mapped)
        XCTAssertEqual(index.encounters(mixed.shape).count, 2)

        for (price, expectedCameras, expectedMinutes) in [(5, 2, 41), (10, 0, 47)] {
            let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: price)
            let result = try await RouteFallbackPlanner.search(points: points, requested: options, loadCameras: { _ in
                CameraLoad(points: mapped, source: "Test")
            }, requestRoutes: { points, applied, exclusions in
                guard points == self.points, exclusions.roads.isEmpty, exclusions.cameras.isEmpty else { return [] }
                if exclusions.roadCosts.isEmpty { return [direct] }
                let payload = try PrivacyRouting.payload(points: points, options: applied, cameras: [], roadCosts: exclusions.roadCosts)
                let costs = try XCTUnwrap(payload["linear_cost_factors"] as? [[String: Any]])
                XCTAssertEqual(costs.count, 4)
                XCTAssertTrue(exclusions.roadCosts.allSatisfy { $0.factor > 1 })
                return [mixed, clear]
            })
            let best = try XCTUnwrap(result.routes.first)
            XCTAssertEqual(best.cameraEncounters, expectedCameras)
            XCTAssertEqual(best.cameraAdjustedSeconds, Double(expectedMinutes * 60))
            XCTAssertEqual(best.seconds, expectedCameras == 0 ? clear.seconds : mixed.seconds)
        }
    }

    func testShortBypassIsTriedForCameraBeforeLastEncounter() async throws {
        let options = DriveOptions(reasonableCameraAvoidance: true, cameraPenaltyMinutes: 10)
        let result = try await RouteFallbackPlanner.search(points: points, requested: options, loadCameras: { _ in
            CameraLoad(points: self.cameras, source: "Test")
        }, requestRoutes: { received, _, exclusions in
            guard exclusions.isEmpty else { throw RoutingFailure("Blocking whole road edges does not find the local bypass") }
            if received.count == 2 { return [self.route(self.points, minutes: 30)] }
            let via = received[1]
            guard received.count == 3, !via.isDragged, abs(via.lon - self.cameras[0].point.lon) < 0.00001,
                  (90...120).contains((via.lat - self.cameras[0].point.lat) * 111_320) else {
                throw RoutingFailure("Only the nearby street bypasses the first camera")
            }
            let payload = try PrivacyRouting.payload(points: received, options: options, cameras: [])
            let locations = try XCTUnwrap(payload["locations"] as? [[String: Any]])
            XCTAssertEqual(locations.map { $0["type"] as? String }, ["break", "break_through", "break"],
                           "The side street is a pass-through, while user stops keep their existing behavior")
            var bypass = self.route([self.points[0], via, DrivePoint(lat: 41, lon: -86.991), self.points[1]], minutes: 31)
            bypass.legs = [Array(bypass.shape.prefix(2)), Array(bypass.shape.dropFirst())]
            return [bypass]
        })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertEqual(best.seconds, 31 * 60)
        XCTAssertEqual(best.cameraEncounters, 1)
        XCTAssertEqual(best.cameraAdjustedSeconds, 41 * 60)
        XCTAssertEqual(best.legs.count, 1)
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
