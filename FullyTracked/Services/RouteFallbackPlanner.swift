import Foundation

/// Preference fallbacks never change the requested points or vehicle access
/// rules. Assess every candidate against the original preferences, including
/// when its search allowed cameras, tolls, or unpaved roads.
enum RouteFallbackPlanner {
    typealias CameraLookup = (CameraBounds) async throws -> CameraLoad
    struct RoadCost {
        var start: DrivePoint
        var end: DrivePoint
        var factor: Double
    }

    struct Exclusions {
        var cameras: [MappedCamera] = []
        var roads: [DrivePoint] = []
        var roadCosts: [RoadCost] = []
        var isEmpty: Bool { cameras.isEmpty && roads.isEmpty && roadCosts.isEmpty }
    }
    typealias RouteRequest = ([DrivePoint], DriveOptions, Exclusions) async throws -> [DriveRoute]
    typealias TraceRequest = ([[DrivePoint]], DriveOptions) async throws -> DriveRoute
    typealias DirectionLookup = ([MappedCamera]) async throws -> [MappedCamera]

    static func variants(_ requested: DriveOptions) -> [DriveOptions] {
        let mask = (requested.avoidCameras ? 4 : 0) | (requested.avoidTolls ? 2 : 0) | (requested.avoidDirt ? 1 : 0)
        return (0...7).filter { $0 & mask == $0 }.sorted {
            $0.nonzeroBitCount == $1.nonzeroBitCount ? $0 > $1 : $0.nonzeroBitCount > $1.nonzeroBitCount
        }.map { mask in
            var options = requested
            options.distanceCosting = requested.usesDistanceCosting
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
        route.cameraPenaltyMiles = requested.usesReasonableAvoidance ? DriveOptions.boundedCameraPenalty(requested.cameraPenaltyMiles) : 0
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
        if options.usesReasonableAvoidance {
            return route.miles + Double(route.cameraEncounters) * DriveOptions.boundedCameraPenalty(options.cameraPenaltyMiles)
        }
        return route.seconds
    }

    static func preferred(_ a: DriveRoute, over b: DriveRoute, options: DriveOptions = DriveOptions()) -> Bool {
        if options.usesReasonableAvoidance {
            if a.cameraCoverageUnknown != b.cameraCoverageUnknown { return !a.cameraCoverageUnknown }
            let aRoads = roadViolations(a, options: options)
            let bRoads = roadViolations(b, options: options)
            if aRoads != bRoads { return aRoads < bRoads }
            if !a.cameraCoverageUnknown {
                let aScore = score(a, options: options), bScore = score(b, options: options)
                if aScore != bScore { return aScore < bScore }
                if a.cameraEncounters != b.cameraEncounters { return a.cameraEncounters < b.cameraEncounters }
            }
            if a.miles != b.miles { return a.miles < b.miles }
            return a.seconds < b.seconds
        }
        let aCameras = a.cameraCoverageUnknown ? Int.max : a.cameraEncounters
        let bCameras = b.cameraCoverageUnknown ? Int.max : b.cameraEncounters
        if aCameras != bCameras { return aCameras < bCameras }
        if a.fallbackWarnings.count != b.fallbackWarnings.count { return a.fallbackWarnings.count < b.fallbackWarnings.count }
        if options.usesDistanceCosting, a.miles != b.miles { return a.miles < b.miles }
        if a.seconds != b.seconds { return a.seconds < b.seconds }
        return a.miles < b.miles
    }

    static func search(points: [DrivePoint], requested: DriveOptions, loadCameras: CameraLookup, loadDirections: DirectionLookup = { $0 },
                       requestRoutes: RouteRequest, matchTrace: TraceRequest? = nil) async throws -> (routes: [DriveRoute], cameras: [MappedCamera], source: String) {
        guard points.count >= 2, points.count <= 12, points.allSatisfy(\.valid) else { throw RoutingFailure("Choose 2–12 route points.") }
        var box = try CameraBounds(points: points, padding: PrivacyRouting.metersPerMile, limitQuerySize: false)
        var load = CameraLoad(points: [], source: "Camera avoidance off")
        var index = try RouteCameraIndex(cameras: [])
        var verified = !requested.avoidCameras
        var directions: [String: [Double]] = [:]
        let seekCameraDetours = requested.avoidCameras && (!requested.usesReasonableAvoidance || DriveOptions.boundedCameraPenalty(requested.cameraPenaltyMiles) > 0)
        // A positive price changes the final choice, not which road paths are
        // discovered. Otherwise a cheap useful bypass may only appear after
        // increasing the price used to select the next search seed.
        var discoveryOptions = requested
        discoveryOptions.distanceCosting = requested.usesDistanceCosting
        discoveryOptions.reasonableCameraAvoidance = false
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
                    let old = candidates[existing]
                    if (requested.usesReasonableAvoidance && route.miles < old.miles)
                        || (route.miles == old.miles && route.seconds < old.seconds)
                        || (!requested.usesReasonableAvoidance && route.seconds < old.seconds) { candidates[existing] = route }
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
        // Put the camera cost into the road search so the engine can find
        // detours that its ordinary alternatives never return. Valhalla
        // accepts section cost multipliers, not fixed charges per camera ID.
        // Search a range of multipliers and score every resulting path by
        // the user's exact price, once per distinct camera.
        if requested.usesReasonableAvoidance, seekCameraDetours, verified {
            var spans: [RouteCameraIndex.RoadSpan: Double] = [:]
            var explored = Set<UUID>()
            for _ in 0..<3 {
                let seeds = discoverySeeds(candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }, options: requested)
                guard let seed = seeds.first, verified else { break }
                let previous = spans
                for route in seeds where explored.insert(route.id).inserted {
                    spans.merge(index.costSpans(route.shape), uniquingKeysWith: min)
                }
                guard !spans.isEmpty, spans != previous else { break }
                var applied = requested
                applied.avoidTolls = requested.avoidTolls && !seed.usesTolls
                applied.avoidDirt = requested.avoidDirt && !seed.usesUnpaved
                let sortedSpans = spans.keys.sorted {
                    ($0.cameraID, $0.start.lat, $0.start.lon, $0.end.lat, $0.end.lon)
                        < ($1.cameraID, $1.start.lat, $1.start.lon, $1.end.lat, $1.end.lon)
                }
                for miles in [0.25, 1.0, 5.0, 20.0] {
                    try Task.checkCancellation()
                    // Add a fixed distance per camera spread across its mapped
                    // road span. No speed assumption enters this cost.
                    let costs = sortedSpans.map { span in
                        RoadCost(start: span.start, end: span.end,
                                 factor: 1 + miles * PrivacyRouting.metersPerMile / max(4, spans[span, default: 4]))
                    }
                    do {
                        let routes = try await requestRoutes(points, applied, Exclusions(roadCosts: costs))
                            .filter { PrivacyRouting.reachesAnchors($0, points: points) }
                        _ = try await record(routes)
                    } catch is CancellationError { throw CancellationError() }
                    catch { try Task.checkCancellation() }
                }
            }
        }
        // A finite camera price needs mixed routes too: avoiding one expensive
        // camera can be worthwhile even when blocking every camera is not.
        if requested.usesReasonableAvoidance, seekCameraDetours, verified {
            var frontier = discoverySeeds(candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }, options: requested)
                .map { WeightedSeed(route: $0, roads: []) }
            var seen = Set<String>()
            var attempts = 0
            for _ in 0..<3 {
                var next: [WeightedSeed] = []
                for seed in frontier where attempts < 24 {
                    for group in cameraGroups(index.encounters(seed.route.shape)) where attempts < 24 {
                        let added = index.exclusionPoints(seed.route.shape, cameraIDs: group).filter { point in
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
                let selected = discoverySeeds(next.map { assess($0.route, requested: requested, index: index, cameraVerified: verified) }, options: requested)
                frontier = selected.compactMap { route in next.first { $0.route.id == route.id } }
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
                    guard let best = assessed.min(by: { preferred($0, over: $1, options: discoveryOptions) }), verified else { break }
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
            let seeds = discoverySeeds(candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }, options: requested)
            var frontier = seeds.map { SteeringSeed(route: $0, points: points, originalIndices: Array(points.indices)) }
            var attempted = Set<SteeringRequest>()
            for round in 0..<3 {
                let limit = (round + 1) * 8
                let targets = frontier.filter { $0.points.count < 12 }.flatMap { seed in
                    index.encounters(seed.route.shape).compactMap { camera -> SteeringTarget? in
                        guard let target = steeringTarget(camera: camera, route: seed.route) else { return nil }
                        return SteeringTarget(seed: seed, camera: camera, leg: target.leg, bearing: target.bearing)
                    }
                }
                guard !targets.isEmpty else { break }
                var next: [SteeringSeed] = []
                // Try neighborhood streets around every encounter before broadening
                // the search. Tight probes must actually reach a nearby road.
                for distance in [100.0, 175.0, 300.0, 600.0, 1_000.0] {
                    for target in targets where attempted.count < limit {
                        let seed = target.seed, camera = target.camera
                        for side in [-1.0, 1.0] where attempted.count < limit {
                            let angle = target.bearing + side * .pi / 2
                            let via = DrivePoint(lat: camera.point.lat + distance * cos(angle) / 111_320,
                                lon: camera.point.lon + distance * sin(angle) / (111_320 * max(0.05, cos(camera.point.lat * .pi / 180))),
                                isDragged: distance >= 300, isSteering: true)
                            var stops = seed.points
                            let insertion = target.leg + 1
                            stops.insert(via, at: insertion)
                            let originalIndices = seed.originalIndices.map { $0 >= insertion ? $0 + 1 : $0 }
                            let applied = DriveOptions(avoidCameras: true,
                                avoidTolls: requested.avoidTolls && !seed.route.usesTolls,
                                avoidDirt: requested.avoidDirt && !seed.route.usesUnpaved)
                            try Task.checkCancellation()
                            guard attempted.insert(SteeringRequest(points: stops, avoidTolls: applied.avoidTolls, avoidDirt: applied.avoidDirt)).inserted
                            else { continue }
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
                let selected = discoverySeeds(next.map { assess($0.route, requested: requested, index: index, cameraVerified: verified) }, options: requested)
                // Keep prior seeds available for probes deferred by this round's
                // budget, even if none of the last requests returned a route.
                frontier = selected.compactMap { route in next.first { $0.route.id == route.id } } + frontier
            }
        }
        if let matchTrace, requested.usesReasonableAvoidance, seekCameraDetours, verified {
            var localRoutes: [LocalDetourRequest: [DriveRoute]] = [:]
            var traced = Set<[[DrivePoint]]>()
            for round in 0..<3 {
                let routes = candidates.map { assess($0, requested: requested, index: index, cameraVerified: verified) }
                let seeds = refinementSeeds(routes, options: requested)
                let targets = seeds.flatMap { route in
                    route.legs.enumerated().flatMap { leg, shape in
                        let path = LocalRouteRefinement.Path(shape)
                        return index.encounters(shape).compactMap { camera -> LocalDetourTarget? in
                            guard let cut = index.exclusionPoints(shape, cameraIDs: [camera.id]).first else { return nil }
                            return LocalDetourTarget(route: route, leg: leg, path: path, cameraID: camera.id, cut: cut)
                        }
                    }
                }
                let attemptsBefore = localRoutes.count
                let tracesBefore = traced.count
                for radius in [500.0, 250.0, 1_000.0, 2_000.0] {
                    for target in targets where verified && traced.count < 18 {
                        guard let window = target.path.window(leg: target.leg, crossing: target.cut, radius: radius) else { continue }
                        let route = target.route
                        var applied = requested
                        applied.avoidTolls = requested.avoidTolls && !route.usesTolls
                        applied.avoidDirt = requested.avoidDirt && !route.usesUnpaved
                        var entry = window.start, exit = window.end
                        entry.isSteering = true
                        exit.isSteering = true
                        let key = LocalDetourRequest(entry: entry, exit: exit, cut: target.cut,
                                                     avoidTolls: applied.avoidTolls, avoidDirt: applied.avoidDirt)
                        try Task.checkCancellation()
                        if localRoutes[key] == nil {
                            guard localRoutes.count < (round + 1) * 10 else { continue }
                            do { localRoutes[key] = try await requestRoutes([entry, exit], applied, Exclusions(roads: [target.cut])) }
                            catch is CancellationError { throw CancellationError() }
                            catch { try Task.checkCancellation(); localRoutes[key] = [] }
                        }
                        // The same local road can improve several complete
                        // routes that take different roads somewhere else.
                        for detour in localRoutes[key] ?? [] where traced.count < 18 {
                            guard !index.encounters(detour.shape).contains(where: { $0.id == target.cameraID }),
                                  let joined = window.replacing(in: route.legs, with: detour.shape),
                                  traced.insert(joined).inserted else { continue }
                            do {
                                let matched = try await matchTrace(joined, applied)
                                guard PrivacyRouting.reachesAnchors(matched, points: points),
                                      LocalRouteRefinement.matches(joined, matched.legs) else { continue }
                                _ = try await record([matched])
                            } catch is CancellationError { throw CancellationError() }
                            catch { try Task.checkCancellation() }
                        }
                    }
                }
                if (attemptsBefore == localRoutes.count && tracesBefore == traced.count) || traced.count >= 18 || !verified { break }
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

    private struct LocalDetourTarget {
        let route: DriveRoute
        let leg: Int
        let path: LocalRouteRefinement.Path
        let cameraID: String
        let cut: DrivePoint
    }

    private struct LocalDetourRequest: Hashable {
        let entry: DrivePoint
        let exit: DrivePoint
        let cut: DrivePoint
        let avoidTolls: Bool
        let avoidDirt: Bool
    }

    private static func refinementSeeds(_ routes: [DriveRoute], options: DriveOptions) -> [DriveRoute] {
        var seeds: [DriveRoute] = []
        // Keep the useful tradeoffs at several prices, independent of the
        // current slider setting, and improve each remaining encounter locally.
        for price in [1.0, 0.5, 5.0, 20.0] {
            var priceOptions = options
            priceOptions.cameraPenaltyMiles = price
            if let best = routes.min(by: { preferred($0, over: $1, options: priceOptions) }),
               best.cameraEncounters > 0, !seeds.contains(where: { $0.id == best.id }) {
                seeds.append(best)
            }
        }
        return seeds
    }

    private struct SteeringTarget {
        var seed: SteeringSeed
        var camera: MappedCamera
        var leg: Int
        var bearing: Double
    }

    private struct SteeringRequest: Hashable {
        var points: [DrivePoint]
        var avoidTolls: Bool
        var avoidDirt: Bool
    }

    private struct WeightedSeed {
        var route: DriveRoute
        var roads: [DrivePoint]
    }

    private static func roadViolations(_ route: DriveRoute, options: DriveOptions) -> Int {
        (options.avoidTolls && route.usesTolls ? 1 : 0) + (options.avoidDirt && route.usesUnpaved ? 1 : 0)
    }

    /// Keep short, low-exposure, and useful partial-exposure paths in play.
    /// This ordering deliberately never reads the per-camera distance price.
    private static func discoverySeeds(_ routes: [DriveRoute], options: DriveOptions) -> [DriveRoute] {
        guard options.usesReasonableAvoidance else {
            return Array(routes.sorted { preferred($0, over: $1, options: options) }.prefix(2))
        }
        guard let minimumViolations = routes.map({ roadViolations($0, options: options) }).min() else { return [] }
        let eligible = routes.filter { roadViolations($0, options: options) == minimumViolations }
        var neutral = options
        neutral.distanceCosting = true
        neutral.reasonableCameraAvoidance = false
        let byExposure = eligible.sorted { preferred($0, over: $1, options: neutral) }
        let byDistance = eligible.sorted {
            $0.miles == $1.miles ? preferred($0, over: $1, options: neutral) : $0.miles < $1.miles
        }
        var result: [DriveRoute] = []
        let choices = [byDistance.first, byExposure.first, byExposure.first { $0.cameraEncounters > 0 }].compactMap { $0 }
        for route in choices + byExposure where !result.contains(where: { $0.shape == route.shape && $0.usesTolls == route.usesTolls && $0.usesUnpaved == route.usesUnpaved }) {
            result.append(route)
            if result.count == 3 { break }
        }
        return result
    }

    /// A short bypass can avoid several cameras together even if no useful
    /// route exists around either one alone. Bound the number of trial groups,
    /// not the number of cameras included in the route's cumulative score.
    private static func cameraGroups(_ cameras: [MappedCamera]) -> [Set<String>] {
        var nearby = cameras.map { Set([$0.id]) }
        var pairs: [(ids: Set<String>, distance: Double, order: Int)] = []
        for i in cameras.indices {
            for j in cameras.indices where j > i {
                let a = cameras[i].point, b = cameras[j].point
                let dx = (a.lon - b.lon) * cos((a.lat + b.lat) * .pi / 360)
                let distance = hypot(dx, a.lat - b.lat) * 111_320
                guard distance <= 1_000 else { continue }
                if nearby[i].count < 4 { nearby[i].insert(cameras[j].id) }
                if nearby[j].count < 4 { nearby[j].insert(cameras[i].id) }
                pairs.append((Set([cameras[i].id, cameras[j].id]), distance, i * cameras.count + j))
                pairs.sort { $0.distance == $1.distance ? $0.order < $1.order : $0.distance < $1.distance }
                if pairs.count > 3 { pairs.removeLast() }
            }
        }
        var groups: [Set<String>] = []
        if let cluster = nearby.enumerated().max(by: { $0.element.count < $1.element.count }), cluster.element.count > 2 {
            groups.append(cluster.element)
        }
        groups += pairs.map { $0.ids }
        groups += cameras.map { Set([$0.id]) }
        var seen = Set<Set<String>>()
        return Array(groups.filter { seen.insert($0).inserted }.prefix(8))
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
