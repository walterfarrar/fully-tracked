import Foundation

/// Preference fallbacks never change the requested points or vehicle access
/// rules. Assess every candidate against the original preferences, including
/// when its search allowed cameras, tolls, or unpaved roads.
enum RouteFallbackPlanner {
    typealias CameraLookup = (CameraBounds) async throws -> CameraLoad
    struct Exclusions {
        var cameras: [MappedCamera] = []
        var roads: [DrivePoint] = []
        var isEmpty: Bool { cameras.isEmpty && roads.isEmpty }
    }
    typealias RouteRequest = ([DrivePoint], DriveOptions, Exclusions) async throws -> [DriveRoute]
    typealias DirectionLookup = ([MappedCamera]) async throws -> [MappedCamera]

    static func variants(_ requested: DriveOptions) -> [DriveOptions] {
        let mask = (requested.avoidCameras ? 4 : 0) | (requested.avoidTolls ? 2 : 0) | (requested.avoidDirt ? 1 : 0)
        return (0...7).filter { $0 & mask == $0 }.sorted {
            $0.nonzeroBitCount == $1.nonzeroBitCount ? $0 > $1 : $0.nonzeroBitCount > $1.nonzeroBitCount
        }.map { mask in
            var options = requested
            options.avoidCameras = mask & 4 != 0
            options.avoidTolls = mask & 2 != 0
            options.avoidDirt = mask & 1 != 0
            return options
        }
    }

    static func assess(_ route: DriveRoute, requested: DriveOptions, index: RouteCameraIndex, cameraVerified: Bool) -> DriveRoute {
        var route = route
        route.fallbackWarnings = []
        route.cameraEncounters = requested.avoidCameras ? index.encounters(route.shape).count : 0
        route.cameraCoverageUnknown = requested.avoidCameras && !cameraVerified
        route.usesReasonableAvoidance = requested.usesReasonableAvoidance
        route.cameraPenaltySeconds = requested.usesReasonableAvoidance ? requested.cameraPenaltySeconds : 0
        if route.cameraCoverageUnknown { route.fallbackWarnings.append("camera avoidance unverified (camera data unavailable)") }
        else if requested.avoidCameras, !requested.usesReasonableAvoidance, route.cameraEncounters > 0 {
            route.fallbackWarnings.append("passes \(route.cameraEncounters) mapped camera zone\(route.cameraEncounters == 1 ? "" : "s")")
        }
        if requested.avoidTolls, route.usesTolls { route.fallbackWarnings.append("uses toll roads") }
        if requested.avoidDirt, route.usesUnpaved { route.fallbackWarnings.append("uses dirt/unpaved roads") }
        route.roadWarning = (requested.avoidTolls && route.usesTolls) || (requested.avoidDirt && route.usesUnpaved)
        return route
    }

    static func score(_ route: DriveRoute, options: DriveOptions) -> Double {
        route.seconds + (options.usesReasonableAvoidance ? Double(route.cameraEncounters) * options.cameraPenaltySeconds : 0)
    }

    static func preferred(_ a: DriveRoute, over b: DriveRoute, options: DriveOptions = DriveOptions()) -> Bool {
        if options.usesReasonableAvoidance {
            if a.cameraCoverageUnknown != b.cameraCoverageUnknown { return !a.cameraCoverageUnknown }
            let aRoads = (options.avoidTolls && a.usesTolls ? 1 : 0) + (options.avoidDirt && a.usesUnpaved ? 1 : 0)
            let bRoads = (options.avoidTolls && b.usesTolls ? 1 : 0) + (options.avoidDirt && b.usesUnpaved ? 1 : 0)
            if aRoads != bRoads { return aRoads < bRoads }
            if !a.cameraCoverageUnknown {
                let aScore = score(a, options: options), bScore = score(b, options: options)
                if aScore != bScore { return aScore < bScore }
                if a.cameraEncounters != b.cameraEncounters { return a.cameraEncounters < b.cameraEncounters }
            }
            if a.seconds != b.seconds { return a.seconds < b.seconds }
            return a.miles < b.miles
        }
        let aCameras = a.cameraCoverageUnknown ? Int.max : a.cameraEncounters
        let bCameras = b.cameraCoverageUnknown ? Int.max : b.cameraEncounters
        if aCameras != bCameras { return aCameras < bCameras }
        if a.fallbackWarnings.count != b.fallbackWarnings.count { return a.fallbackWarnings.count < b.fallbackWarnings.count }
        if a.seconds != b.seconds { return a.seconds < b.seconds }
        return a.miles < b.miles
    }

    static func search(points: [DrivePoint], requested: DriveOptions, loadCameras: CameraLookup, loadDirections: DirectionLookup = { $0 }, requestRoutes: RouteRequest) async throws -> (routes: [DriveRoute], cameras: [MappedCamera], source: String) {
        guard points.count >= 2, points.count <= 12, points.allSatisfy(\.valid) else { throw RoutingFailure("Choose 2–12 route points.") }
        var box = try CameraBounds(points: points, padding: PrivacyRouting.metersPerMile, limitQuerySize: false)
        var load = CameraLoad(points: [], source: "Camera avoidance off")
        var index = try RouteCameraIndex(cameras: [])
        var verified = !requested.avoidCameras
        var directions: [String: [Double]] = [:]
        let seekCameraDetours = requested.avoidCameras && (!requested.usesReasonableAvoidance || requested.cameraPenaltySeconds > 0)
        if requested.avoidCameras {
            do { load = try await loadCameras(box); index = try RouteCameraIndex(cameras: load.points); verified = true }
            catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }
        var candidates: [DriveRoute] = []
        var lastError: Error = RoutingFailure("The downloaded map has no drivable route through these points. Change a point or select a larger road region.")
        func record(_ routes: [DriveRoute]) async throws -> [DriveRoute] {
            try Task.checkCancellation()
            if requested.avoidCameras, verified, routes.contains(where: { $0.shape.contains(where: { !box.contains($0) }) }) {
                let previousCorners = [DrivePoint(lat: box.south, lon: box.west), DrivePoint(lat: box.north, lon: box.east)]
                box = try CameraBounds(points: previousCorners + routes.flatMap(\.shape), padding: PrivacyRouting.metersPerMile, limitQuerySize: false)
                do { load = try await loadCameras(box); index = try RouteCameraIndex(cameras: load.points) }
                catch is CancellationError { throw CancellationError() }
                catch { try Task.checkCancellation(); verified = false }
            }
            if requested.avoidCameras, verified {
                let encountered = routes.flatMap { index.encounters($0.shape) }
                var pending: [String: MappedCamera] = [:]
                for camera in encountered where directions[camera.id] == nil { pending[camera.id] = camera }
                if !pending.isEmpty {
                    do {
                        for camera in try await loadDirections(Array(pending.values)) { directions[camera.id] = camera.directions }
                    } catch is CancellationError { throw CancellationError() }
                    catch { try Task.checkCancellation() }
                    for camera in pending.values where directions[camera.id] == nil { directions[camera.id] = camera.directions }
                }
                load.points = load.points.map { camera in
                    var camera = camera
                    camera.directions = directions[camera.id] ?? camera.directions
                    return camera
                }
                index = try RouteCameraIndex(cameras: load.points)
            }
            for route in routes {
                if let existing = candidates.firstIndex(where: { $0.shape == route.shape && $0.usesTolls == route.usesTolls && $0.usesUnpaved == route.usesUnpaved }) {
                    if route.seconds < candidates[existing].seconds { candidates[existing] = route }
                } else { candidates.append(route) }
            }
            return routes.map { assess($0, requested: requested, index: index, cameraVerified: verified) }
        }
        for applied in variants(requested) {
            var blocked: [MappedCamera] = []
            // Retain every usable route if a later hard exclusion fails.
            for _ in 0..<(requested.usesReasonableAvoidance ? 1 : 16) {
                try Task.checkCancellation()
                let routes: [DriveRoute]
                do { routes = try await requestRoutes(points, applied, Exclusions(cameras: blocked)).filter { PrivacyRouting.reachesAnchors($0, points: points) } }
                catch is CancellationError { throw CancellationError() }
                catch { try Task.checkCancellation(); lastError = error; break }
                guard !routes.isEmpty else { lastError = RoutingFailure(PrivacyRouting.anchorFailure); break }
                let assessed = try await record(routes)
                let matched = assessed.filter { !$0.isFallback }.sorted { preferred($0, over: $1, options: requested) }
                if !requested.usesReasonableAvoidance, !matched.isEmpty { return (matched, load.points, load.source) }
                guard applied.avoidCameras, verified else { break }
                let crossings = routes.map { index.encounters($0.shape) }.min { $0.count < $1.count } ?? []
                let added = crossings.filter { camera in !blocked.contains { $0.id == camera.id } }
                guard !added.isEmpty else { break }
                blocked += added
            }
        }
        // A finite camera price needs mixed routes too: avoiding one expensive
        // camera can be worthwhile even when blocking every camera is not.
        if requested.usesReasonableAvoidance, seekCameraDetours, verified {
            var frontier = candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }
                .sorted { preferred($0, over: $1, options: requested) }.prefix(2)
                .map { WeightedSeed(route: $0, roads: []) }
            var seen = Set<String>()
            var attempts = 0
            for _ in 0..<3 {
                var next: [WeightedSeed] = []
                for seed in frontier where attempts < 24 {
                    for camera in index.encounters(seed.route.shape).prefix(6) where attempts < 24 {
                        let added = index.exclusionPoints(seed.route.shape, cameraIDs: Set([camera.id])).filter { point in
                            !seed.roads.contains { abs($0.lat - point.lat) < 0.00001 && abs($0.lon - point.lon) < 0.00001 }
                        }
                        guard !added.isEmpty else { continue }
                        let roads = seed.roads + added
                        var applied = requested
                        applied.avoidTolls = requested.avoidTolls && !seed.route.usesTolls
                        applied.avoidDirt = requested.avoidDirt && !seed.route.usesUnpaved
                        let key = roads.map { "\(Int(($0.lat * 100_000).rounded())),\(Int(($0.lon * 100_000).rounded()))" }.sorted().joined(separator: ";") + "\(applied.avoidTolls):\(applied.avoidDirt)"
                        guard seen.insert(key).inserted else { continue }
                        try Task.checkCancellation()
                        attempts += 1
                        do {
                            let routes = try await requestRoutes(points, applied, Exclusions(roads: roads))
                                .filter { PrivacyRouting.reachesAnchors($0, points: points) }
                            let assessed = try await record(routes)
                            next += assessed.map { WeightedSeed(route: $0, roads: roads) }
                        } catch is CancellationError { throw CancellationError() }
                        catch { try Task.checkCancellation() }
                    }
                }
                frontier = next.sorted {
                    preferred(assess($0.route, requested: requested, index: index, cameraVerified: verified),
                              over: assess($1.route, requested: requested, index: index, cameraVerified: verified), options: requested)
                }.prefix(2).map { $0 }
                if frontier.isEmpty || attempts >= 24 { break }
            }
        }
        // An area may intersect several nearby roads, including roads behind
        // the camera. Target the actual offending road edges independently.
        if seekCameraDetours, verified {
            for applied in variants(requested) where applied.avoidCameras {
                var cuts: [DrivePoint] = []
                for _ in 0..<16 {
                    try Task.checkCancellation()
                    let routes: [DriveRoute]
                    do { routes = try await requestRoutes(points, applied, Exclusions(roads: cuts)).filter { PrivacyRouting.reachesAnchors($0, points: points) } }
                    catch is CancellationError { throw CancellationError() }
                    catch { try Task.checkCancellation(); break }
                    guard !routes.isEmpty else { break }
                    let assessed = try await record(routes)
                    let matched = assessed.filter { !$0.isFallback }.sorted { preferred($0, over: $1, options: requested) }
                    if !requested.usesReasonableAvoidance, !matched.isEmpty { return (matched, load.points, load.source) }
                    guard let best = assessed.min(by: { preferred($0, over: $1, options: requested) }), verified else { break }
                    let roadPoints = index.exclusionPoints(best.shape).filter { point in
                        !cuts.contains { old in
                            abs(old.lat - point.lat) < 0.00001 && abs(old.lon - point.lon) < 0.00001
                        }
                    }
                    guard !roadPoints.isEmpty else { break }
                    cuts += roadPoints
                }
            }
        }
        // Hard exclusions remove complete graph edges. Probe nearby roads
        // without those exclusions as well, then verify the entire resulting
        // route. A small beam retains competing detours rather than repeatedly
        // extending just one failed path. Internal steering stops are collapsed
        // back into the user's original legs before displaying a candidate.
        if seekCameraDetours, verified, points.count < 12 {
            let sorted = candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }
                .sorted { preferred($0, over: $1, options: requested) }
            var frontier = sorted.prefix(2).map { SteeringSeed(route: $0, points: points, originalIndices: Array(points.indices)) }
            var attempts = 0
            for _ in 0..<3 {
                var next: [SteeringSeed] = []
                for seed in frontier where attempts < 24 && seed.points.count < 12 {
                    guard let camera = index.encounters(seed.route.shape).last,
                          let target = steeringTarget(camera: camera, route: seed.route) else { continue }
                    for distance in [300.0, 600.0, 1_000.0] {
                        for side in [-1.0, 1.0] where attempts < 24 {
                            try Task.checkCancellation()
                            attempts += 1
                            let angle = target.bearing + side * .pi / 2
                            let via = DrivePoint(lat: camera.point.lat + distance * cos(angle) / 111_320,
                                lon: camera.point.lon + distance * sin(angle) / (111_320 * max(0.05, cos(camera.point.lat * .pi / 180))), isDragged: true)
                            var stops = seed.points
                            let insertion = target.leg + 1
                            stops.insert(via, at: insertion)
                            let originalIndices = seed.originalIndices.map { $0 >= insertion ? $0 + 1 : $0 }
                            let applied = DriveOptions(avoidCameras: true,
                                avoidTolls: requested.avoidTolls && !seed.route.usesTolls,
                                avoidDirt: requested.avoidDirt && !seed.route.usesUnpaved)
                            do {
                                let raw = try await requestRoutes(stops, applied, Exclusions())
                                for route in raw where PrivacyRouting.reachesAnchors(route, points: stops) {
                                    guard let normalized = collapsingSteering(route, originalIndices: originalIndices, requested: points) else { continue }
                                    let assessed = try await record([normalized])
                                    if !requested.usesReasonableAvoidance, let match = assessed.first, !match.isFallback { return ([match], load.points, load.source) }
                                    next.append(SteeringSeed(route: route, points: stops, originalIndices: originalIndices))
                                }
                            } catch is CancellationError { throw CancellationError() }
                            catch { try Task.checkCancellation() }
                        }
                    }
                }
                frontier = next.sorted {
                    preferred(assess($0.route, requested: requested, index: index, cameraVerified: verified),
                              over: assess($1.route, requested: requested, index: index, cameraVerified: verified), options: requested)
                }.prefix(2).map { $0 }
                if frontier.isEmpty || attempts >= 24 { break }
            }
        }
        try Task.checkCancellation()
        let ranked = candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }.sorted { preferred($0, over: $1, options: requested) }
        guard !ranked.isEmpty else { throw lastError }
        return (Array(ranked.prefix(3)), load.points, verified ? load.source : "Camera coverage unavailable")
    }

    private struct SteeringSeed {
        var route: DriveRoute
        var points: [DrivePoint]
        var originalIndices: [Int]
    }

    private struct WeightedSeed {
        var route: DriveRoute
        var roads: [DrivePoint]
    }

    static func collapsingSteering(_ route: DriveRoute, originalIndices: [Int], requested: [DrivePoint]) -> DriveRoute? {
        guard originalIndices.count == requested.count, originalIndices.first == 0,
              originalIndices.last == route.legs.count else { return nil }
        var normalized = route
        var legs: [[DrivePoint]] = []
        for (start, end) in zip(originalIndices, originalIndices.dropFirst()) {
            guard start >= 0, end > start, end <= route.legs.count else { return nil }
            legs.append(route.legs[start..<end].flatMap { $0 })
        }
        normalized.legs = legs
        return PrivacyRouting.reachesAnchors(normalized, points: requested) ? normalized : nil
    }

    private static func steeringTarget(camera: MappedCamera, route: DriveRoute) -> (leg: Int, bearing: Double)? {
        let longitudeScale = max(0.05, cos(camera.point.lat * .pi / 180))
        var nearest = Double.infinity
        var target: (leg: Int, bearing: Double)?
        for (legIndex, leg) in route.legs.enumerated() {
            for (a, b) in zip(leg, leg.dropFirst()) {
                let x = (a.lon - camera.point.lon) * longitudeScale, y = a.lat - camera.point.lat
                let dx = (b.lon - a.lon) * longitudeScale, dy = b.lat - a.lat
                let length = dx * dx + dy * dy
                guard length > 0 else { continue }
                let t = max(0, min(1, -(x * dx + y * dy) / length))
                let distance = pow(x + t * dx, 2) + pow(y + t * dy, 2)
                if distance < nearest { nearest = distance; target = (legIndex, atan2(dx, dy)) }
            }
        }
        return target
    }
}
