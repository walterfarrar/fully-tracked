import XCTest
@testable import FullyTracked

final class RouteFallbackTests: XCTestCase {
    private let points = [DrivePoint(lat: 41, lon: -87), DrivePoint(lat: 41, lon: -86.99)]
    private func route(_ shape: [DrivePoint]? = nil, toll: Bool = false, dirt: Bool = false, seconds: Double = 120) -> DriveRoute {
        let shape = shape ?? points
        return DriveRoute(shape: shape, legs: [shape], instructions: [], miles: 1, seconds: seconds,
                          roadWarning: false, usesTolls: toll, usesUnpaved: dirt)
    }
    private var camera: MappedCamera {
        MappedCamera(id: "test", point: DrivePoint(lat: 41, lon: -86.995), brand: "Test", operatorName: "")
    }

    func testPerfectRouteReturnsWithoutRelaxingPreferences() async throws {
        var calls = 0
        let result = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [], source: "Test")
        }, requestRoutes: { received, options, blocked in
            calls += 1
            XCTAssertEqual(received, self.points)
            XCTAssertEqual(options, DriveOptions())
            XCTAssertTrue(blocked.isEmpty)
            return [self.route()]
        })
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(try XCTUnwrap(result.routes.first).isFallback)
    }

    func testStrictFailureFallsBackWithoutDroppingRequestedPoints() async throws {
        let via = DrivePoint(lat: 41.001, lon: -86.995, isDragged: true)
        let required = [points[0], via, points[1]]
        let result = try await RouteFallbackPlanner.search(points: required, requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [], source: "Test")
        }, requestRoutes: { received, options, _ in
            XCTAssertEqual(received, required)
            if options.avoidTolls { throw RoutingFailure("No strict route") }
            return [DriveRoute(shape: required, legs: [[required[0], via], [via, required[2]]], instructions: [],
                               miles: 1, seconds: 120, roadWarning: false, usesTolls: true)]
        })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertEqual(best.fallbackWarnings, ["uses toll roads"])
        XCTAssertTrue(best.roadWarning)
        XCTAssertTrue(PrivacyRouting.reachesAnchors(best, points: required))
    }

    func testCameraExclusionFailureRetainsEarlierUsableRoute() async throws {
        var exclusionsAttempted = false
        let result = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [self.camera], source: "Test")
        }, requestRoutes: { _, _, blocked in
            if !blocked.isEmpty { exclusionsAttempted = true; throw RoutingFailure("Blocked all exits") }
            return [self.route()]
        })
        XCTAssertTrue(exclusionsAttempted)
        XCTAssertEqual(result.routes.count, 1)
        XCTAssertEqual(result.routes[0].cameraEncounters, 1)
        XCTAssertEqual(result.routes[0].fallbackWarnings, ["passes 1 mapped camera zone"])
    }

    func testZeroCameraRouteRanksBeforeFasterRouteWithCamera() throws {
        let index = try RouteCameraIndex(cameras: [camera])
        let cleanShape = [points[0], DrivePoint(lat: 41.01, lon: -87), DrivePoint(lat: 41.01, lon: -86.99), points[1]]
        let clean = RouteFallbackPlanner.assess(route(cleanShape, toll: true, dirt: true, seconds: 600), requested: DriveOptions(), index: index, cameraVerified: true)
        let exposed = RouteFallbackPlanner.assess(route(), requested: DriveOptions(), index: index, cameraVerified: true)
        XCTAssertTrue(RouteFallbackPlanner.preferred(clean, over: exposed))
        XCTAssertEqual(clean.cameraEncounters, 0)
        XCTAssertEqual(clean.fallbackWarnings, ["uses toll roads", "uses dirt/unpaved roads"])
    }

    func testSteeringFindsZeroCameraDetourAfterHardExclusionsFail() async throws {
        var steeringAttempted = false
        let result = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [self.camera], source: "Test")
        }, requestRoutes: { received, _, blocked in
            XCTAssertEqual(received.first, self.points.first)
            XCTAssertEqual(received.last, self.points.last)
            if !blocked.isEmpty { throw RoutingFailure("Whole edge exclusion blocked routing") }
            if received.count > 2 { steeringAttempted = true }
            let legs = zip(received, received.dropFirst()).map { [$0.0, $0.1] }
            return [DriveRoute(shape: legs.flatMap { $0 }, legs: legs, instructions: [], miles: 2, seconds: 180, roadWarning: false)]
        })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertTrue(steeringAttempted)
        XCTAssertEqual(best.cameraEncounters, 0)
        XCTAssertFalse(best.isFallback)
        XCTAssertEqual(best.legs.count, 1, "Internal steering must not become a visible user stop")
        XCTAssertTrue(PrivacyRouting.reachesAnchors(best, points: points))
    }

    func testTargetedRoadExclusionsFindZeroBeforeAddingSteeringStops() async throws {
        let detour = [points[0], DrivePoint(lat: 41.003, lon: -86.995), points[1]]
        var targetedRoad = false
        let result = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
            CameraLoad(points: [self.camera], source: "Test")
        }, requestRoutes: { received, _, exclusions in
            XCTAssertEqual(received, self.points, "Targeted exclusions preserve exactly the user's stops")
            if !exclusions.cameras.isEmpty { throw RoutingFailure("Area exclusion blocked nearby roads") }
            if !exclusions.roads.isEmpty {
                targetedRoad = true
                XCTAssertEqual(exclusions.roads[0].lat, self.camera.point.lat, accuracy: 0.000001)
                return [self.route(detour)]
            }
            return [self.route()]
        })
        XCTAssertTrue(targetedRoad)
        XCTAssertEqual(result.routes.first?.cameraEncounters, 0)
        XCTAssertEqual(result.routes.first?.isFallback, false)
    }

    func testCollapsingSteeringPreservesRequiredStopAndRejectsLostStop() throws {
        let via = DrivePoint(lat: 41.01, lon: -86.995)
        let steering = DrivePoint(lat: 41.002, lon: -86.997)
        let required = [points[0], via, points[1]]
        let legs = [[points[0], steering], [steering, via], [via, points[1]]]
        let raw = DriveRoute(shape: legs.flatMap { $0 }, legs: legs, instructions: [], miles: 2, seconds: 120, roadWarning: false)
        let result = try XCTUnwrap(RouteFallbackPlanner.collapsingSteering(raw, originalIndices: [0, 2, 3], requested: required))
        XCTAssertEqual(result.legs.count, 2)
        XCTAssertEqual(result.legs[0].last, via)
        XCTAssertEqual(result.legs[1].first, via)
        XCTAssertTrue(PrivacyRouting.reachesAnchors(result, points: required))
        XCTAssertNil(RouteFallbackPlanner.collapsingSteering(raw, originalIndices: [0, 1, 3], requested: required))
        XCTAssertNil(RouteFallbackPlanner.collapsingSteering(raw, originalIndices: [0, 3], requested: required))
    }

    func testUnavailableCameraDataReturnsExplicitlyUnverifiedRoute() async throws {
        let result = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
            throw RoutingFailure("Offline without cache")
        }, requestRoutes: { _, _, _ in [self.route()] })
        let best = try XCTUnwrap(result.routes.first)
        XCTAssertTrue(best.cameraCoverageUnknown)
        XCTAssertTrue(best.fallbackSummary.contains("unverified"))
        XCTAssertEqual(result.source, "Camera coverage unavailable")
    }

    func testCameraCoverageExpandsBeforeAcceptingDetour() async throws {
        let detour = [points[0], DrivePoint(lat: 41.03, lon: -86.995), points[1]]
        let farCamera = MappedCamera(id: "far", point: detour[1], brand: "Test", operatorName: "")
        var loads = 0
        let result = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { box in
            loads += 1
            return CameraLoad(points: box.contains(farCamera.point) ? [farCamera] : [], source: "Test")
        }, requestRoutes: { _, _, blocked in
            if !blocked.isEmpty { throw RoutingFailure("No detour") }
            return [self.route(detour)]
        })
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(result.routes.first?.cameraEncounters, 1)
    }

    func testFallbackStillRejectsMissedVia() async {
        let required = [points[0], DrivePoint(lat: 41.01, lon: -86.995, isDragged: true), points[1]]
        do {
            _ = try await RouteFallbackPlanner.search(points: required, requested: DriveOptions(), loadCameras: { _ in
                CameraLoad(points: [], source: "Test")
            }, requestRoutes: { _, _, _ in [self.route()] })
            XCTFail("A fallback must not bypass the required stop")
        } catch { XCTAssertEqual(error.localizedDescription, PrivacyRouting.anchorFailure) }
    }

    func testCancellationIsNeverConvertedIntoFallback() async {
        var calls = 0
        do {
            _ = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
                CameraLoad(points: [], source: "Test")
            }, requestRoutes: { _, _, _ in calls += 1; throw CancellationError() })
            XCTFail("Cancelled search must stop")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls, 1)
    }

    func testFallbackCannotCreateRouteWhenGraphHasNoConnection() async {
        do {
            _ = try await RouteFallbackPlanner.search(points: points, requested: DriveOptions(), loadCameras: { _ in
                CameraLoad(points: [], source: "Test")
            }, requestRoutes: { _, _, _ in throw RoutingFailure("Disconnected road map") })
            XCTFail("Disconnected graph must remain an error")
        } catch { XCTAssertEqual(error.localizedDescription, "Disconnected road map") }
    }

    func testVariantsOnlyRelaxOriginallyRequestedPreferences() {
        let requested = DriveOptions(avoidCameras: true, avoidTolls: false, avoidDirt: true)
        let variants = RouteFallbackPlanner.variants(requested)
        XCTAssertEqual(variants.count, 4)
        XCTAssertEqual(variants.first, requested)
        XCTAssertTrue(variants.allSatisfy { !$0.avoidTolls })
        XCTAssertEqual(variants.last, DriveOptions(avoidCameras: false, avoidTolls: false, avoidDirt: false))
    }

    func testParserReadsValhallaRoughAndSummaryTollFlags() throws {
        // polyline6: (0,0), (0.001,0.001)
        let json = #"{"trip":{"status":0,"summary":{"length":1,"time":120,"has_toll":true},"legs":[{"shape":"??o}@o}@","maneuvers":[{"instruction":"Continue","rough":true}]}]}}"#
        let route = try XCTUnwrap(PrivacyRouting.decodeRoutes(Data(json.utf8), options: DriveOptions()).first)
        XCTAssertTrue(route.usesTolls)
        XCTAssertTrue(route.usesUnpaved)
        XCTAssertTrue(route.roadWarning)
    }
}
