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
        XCTAssertEqual(result.routes[0].fallbackWarnings, ["passes 1 mapped camera buffer"])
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
