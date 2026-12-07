import Foundation

/// Preference fallbacks never change the requested points or vehicle access
/// rules. Assess every candidate against the original preferences, including
/// when its search allowed cameras, tolls, or unpaved roads.
enum RouteFallbackPlanner {
    typealias CameraLookup = (CameraBounds) async throws -> CameraLoad
    typealias RouteRequest = ([DrivePoint], DriveOptions, [MappedCamera]) async throws -> [DriveRoute]

    static func variants(_ requested: DriveOptions) -> [DriveOptions] {
        let mask = (requested.avoidCameras ? 4 : 0) | (requested.avoidTolls ? 2 : 0) | (requested.avoidDirt ? 1 : 0)
        return (0...7).filter { $0 & mask == $0 }.sorted {
            $0.nonzeroBitCount == $1.nonzeroBitCount ? $0 > $1 : $0.nonzeroBitCount > $1.nonzeroBitCount
        }.map { DriveOptions(avoidCameras: $0 & 4 != 0, avoidTolls: $0 & 2 != 0, avoidDirt: $0 & 1 != 0) }
    }

    static func assess(_ route: DriveRoute, requested: DriveOptions, index: RouteCameraIndex, cameraVerified: Bool) -> DriveRoute {
        var route = route
        route.fallbackWarnings = []
        route.cameraEncounters = requested.avoidCameras ? index.encounters(route.shape).count : 0
        route.cameraCoverageUnknown = requested.avoidCameras && !cameraVerified
        if route.cameraCoverageUnknown { route.fallbackWarnings.append("camera avoidance unverified (camera data unavailable)") }
        else if requested.avoidCameras, route.cameraEncounters > 0 {
            route.fallbackWarnings.append("passes \(route.cameraEncounters) mapped camera buffer\(route.cameraEncounters == 1 ? "" : "s")")
        }
        if requested.avoidTolls, route.usesTolls { route.fallbackWarnings.append("uses toll roads") }
        if requested.avoidDirt, route.usesUnpaved { route.fallbackWarnings.append("uses dirt/unpaved roads") }
        route.roadWarning = (requested.avoidTolls && route.usesTolls) || (requested.avoidDirt && route.usesUnpaved)
        return route
    }

    static func preferred(_ a: DriveRoute, over b: DriveRoute) -> Bool {
        let aCameras = a.cameraCoverageUnknown ? Int.max : a.cameraEncounters
        let bCameras = b.cameraCoverageUnknown ? Int.max : b.cameraEncounters
        if aCameras != bCameras { return aCameras < bCameras }
        if a.fallbackWarnings.count != b.fallbackWarnings.count { return a.fallbackWarnings.count < b.fallbackWarnings.count }
        if a.seconds != b.seconds { return a.seconds < b.seconds }
        return a.miles < b.miles
    }

    static func search(points: [DrivePoint], requested: DriveOptions, loadCameras: CameraLookup, requestRoutes: RouteRequest) async throws -> (routes: [DriveRoute], cameras: [MappedCamera], source: String) {
        guard points.count >= 2, points.count <= 12, points.allSatisfy(\.valid) else { throw RoutingFailure("Choose 2–12 route points.") }
        var box = try CameraBounds(points: points, padding: PrivacyRouting.metersPerMile, limitQuerySize: false)
        var load = CameraLoad(points: [], source: "Camera avoidance off")
        var index = try RouteCameraIndex(cameras: [])
        var verified = !requested.avoidCameras
        if requested.avoidCameras {
            do { load = try await loadCameras(box); index = try RouteCameraIndex(cameras: load.points); verified = true }
            catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }
        var candidates: [DriveRoute] = []
        var lastError: Error = RoutingFailure("The downloaded map has no drivable route through these points. Change a point or select a larger road region.")
        for applied in variants(requested) {
            var blocked: [MappedCamera] = []
            // Bound expensive camera detours; retain the best route seen even
            // if an exclusion makes the next attempt impossible.
            for _ in 0..<8 {
                try Task.checkCancellation()
                let routes: [DriveRoute]
                do { routes = try await requestRoutes(points, applied, blocked).filter { PrivacyRouting.reachesAnchors($0, points: points) } }
                catch is CancellationError { throw CancellationError() }
                catch { try Task.checkCancellation(); lastError = error; break }
                try Task.checkCancellation()
                guard !routes.isEmpty else { lastError = RoutingFailure(PrivacyRouting.anchorFailure); break }
                if requested.avoidCameras, verified, routes.contains(where: { $0.shape.contains(where: { !box.contains($0) }) }) {
                    let previousCorners = [DrivePoint(lat: box.south, lon: box.west), DrivePoint(lat: box.north, lon: box.east)]
                    box = try CameraBounds(points: previousCorners + routes.flatMap(\.shape), padding: PrivacyRouting.metersPerMile, limitQuerySize: false)
                    do { load = try await loadCameras(box); index = try RouteCameraIndex(cameras: load.points) }
                    catch is CancellationError { throw CancellationError() }
                    catch { try Task.checkCancellation(); verified = false }
                }
                for route in routes where !candidates.contains(where: { $0.shape == route.shape && $0.usesTolls == route.usesTolls && $0.usesUnpaved == route.usesUnpaved }) {
                    candidates.append(route)
                }
                let assessed = routes.map { assess($0, requested: requested, index: index, cameraVerified: verified) }
                let matched = assessed.filter { !$0.isFallback }.sorted { preferred($0, over: $1) }
                if !matched.isEmpty { return (matched, load.points, load.source) }
                guard applied.avoidCameras, verified else { break }
                let crossings = routes.map { index.encounters($0.shape) }.min { $0.count < $1.count } ?? []
                let added = crossings.filter { camera in !blocked.contains { $0.id == camera.id } }
                guard !added.isEmpty else { break }
                blocked += added
            }
        }
        try Task.checkCancellation()
        let ranked = candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }.sorted { preferred($0, over: $1) }
        guard !ranked.isEmpty else { throw lastError }
        return (Array(ranked.prefix(3)), load.points, verified ? load.source : "Camera coverage unavailable")
    }
}
