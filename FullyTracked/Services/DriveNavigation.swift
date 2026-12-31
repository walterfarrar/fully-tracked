import AVFoundation
import Combine
import Foundation

enum DriveRoadKind: String, CaseIterable, Codable {
    case interstate, highway, dirt, neighborhood, local, service

    var title: String {
        switch self {
        case .interstate: "Interstates / motorways"
        case .highway: "Highways"
        case .dirt: "Dirt / unpaved roads"
        case .neighborhood: "Neighborhood roads"
        case .local: "Other local roads"
        case .service: "Service roads"
        }
    }

    static func classify(roadClass: String, unpaved: Bool, use: String) -> Self {
        if unpaved { return .dirt }
        if use == "driveway" || use == "parking_aisle" || roadClass == "service_other" { return .service }
        switch roadClass {
        case "motorway": return .interstate
        case "trunk", "primary": return .highway
        case "residential": return .neighborhood
        default: return .local
        }
    }
}

struct DriveRoadSpan {
    var start: Double // cumulative meters along the route
    var end: Double
    var kind: DriveRoadKind
    var limit: Double? // m/s, nil for missing or unlimited
    var routerSpeed: Double // m/s
    var roadID: String? = nil // directed graph edge, shared with live matching
    var learnable = true
    var missingLimit = true // false for explicit "unlimited" and other unusable tags
}

struct DriveManeuver {
    var instruction: String
    var spoken: String
    var distance: Double // cumulative meters to the maneuver
}

/// Only time-weighted averages and sample durations are persisted.
/// No locations, trip paths, or individual speed readings are written to disk.
@MainActor
final class DriveSpeedProfile: ObservableObject {
    static let shared = DriveSpeedProfile()
    static let key = "drive.speedDifferences.v1"
    private static let cruiseKey = "drive.unmarkedSpeeds.v1"
    struct Cruise: Codable {
        var speed: Double // actual m/s, never a speed limit
        var seconds: Double
    }
    @Published private(set) var cruising: [String: Cruise] = [:]
    struct Average: Codable {
        var delta: Double // m/s above/below the posted limit
        var seconds: Double
    }
    enum Context: String, CaseIterable {
        case day = "Day", night = "Night", wetDay = "Wet day", dryDay = "Dry day"
        case wetNight = "Wet night", dryNight = "Dry night"
        func key(_ kind: DriveRoadKind) -> String { kind.rawValue + "." + rawValue }
    }
    @Published var weather = DriveWeather()
    @Published private(set) var averages: [String: Average] = [:]
    private let preferences: UserDefaults
    private var unsavedSeconds = 0.0

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        if let data = preferences.data(forKey: Self.cruiseKey),
           let saved = try? JSONDecoder().decode([String: Cruise].self, from: data) {
            cruising = saved.filter { DriveRoadKind(rawValue: $0.key) != nil && (2...70).contains($0.value.speed)
                && $0.value.seconds.isFinite && $0.value.seconds > 0 }
        }
        if let data = preferences.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([String: Average].self, from: data) {
            let keys = Set(DriveRoadKind.allCases.flatMap { kind in
                [kind.rawValue] + Context.allCases.map { $0.key(kind) }
            })
            averages = saved.filter { keys.contains($0.key) && $0.value.delta.isFinite
                && abs($0.value.delta) <= 40 && $0.value.seconds.isFinite && $0.value.seconds > 0 }
        }
    }

    func record(kind: DriveRoadKind, speed: Double, limit: Double, seconds: Double, fix: LocationFix? = nil) {
        guard speed.isFinite, limit.isFinite, seconds.isFinite,
              speed >= 2, speed <= 70, limit > 0, limit <= 70, seconds >= 1, seconds <= 10,
              abs(speed - limit) <= 40 else { return }
        var keys = [kind.rawValue]
        if let fix {
            let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
            let day = DriveWeather.daylight(at: point, time: fix.timestamp)
            keys.append((day ? Context.day : .night).key(kind))
            // Never train a dry sample from missing radar or a forecast.
            if let wet = weather.observation(at: point, time: fix.timestamp) {
                let context: Context = day ? (wet ? .wetDay : .dryDay) : (wet ? .wetNight : .dryNight)
                keys.append(context.key(kind))
            }
        }
        var updated = averages
        for key in keys {
            let old = updated[key] ?? Average(delta: 0, seconds: 0)
            let weight = min(old.seconds, 36_000)
            updated[key] = Average(delta: (old.delta * weight + (speed - limit) * seconds) / (weight + seconds),
                                   seconds: weight + seconds)
        }
        averages = updated
        unsavedSeconds += seconds
        if unsavedSeconds >= 30 { flush() }
    }

    func recordCruise(kind: DriveRoadKind, speed: Double, seconds: Double) {
        guard (2...70).contains(speed), (1...10).contains(seconds) else { return }
        let old = cruising[kind.rawValue] ?? Cruise(speed: speed, seconds: 0)
        let weight = min(old.seconds, 36_000)
        cruising[kind.rawValue] = Cruise(speed: (old.speed * weight + speed * seconds) / (weight + seconds),
                                         seconds: weight + seconds)
        unsavedSeconds += seconds
        if unsavedSeconds >= 30 { flush() }
    }

    func expectedSpeed(for span: DriveRoadSpan, day: Bool? = nil, wetChance: Double? = nil) -> Double {
        guard let limit = span.limit else {
            guard span.learnable, span.missingLimit, let sample = cruising[span.kind.rawValue] else {
                return span.routerSpeed
            }
            // Keep the router's distinction between faster and slower streets
            // of the same type. Ease in over five minutes of moving samples.
            let change = min(0.25 * span.routerSpeed, max(-0.25 * span.routerSpeed, sample.speed - span.routerSpeed))
            return span.routerSpeed + change * min(1, sample.seconds / 300)
        }
        var delta = averages[span.kind.rawValue]?.delta ?? 0
        // Ease in a more specific average over its first minute of observations.
        func blended(_ context: Context, fallback: Double) -> Double {
            guard let sample = averages[context.key(span.kind)] else { return fallback }
            return fallback + (sample.delta - fallback) * min(1, sample.seconds / 60)
        }
        if let day {
            delta = blended(day ? .day : .night, fallback: delta)
            if let wetChance {
                let wet = blended(day ? .wetDay : .wetNight, fallback: delta)
                let dry = blended(day ? .dryDay : .dryNight, fallback: delta)
                delta = dry + (wet - dry) * wetChance
            }
        }
        return max(2, min(70, limit + delta))
    }

    func estimatedSeconds(for route: DriveRoute, after progress: Double = 0, totalMeters: Double? = nil,
                          distances known: [Double]? = nil, departure: Date = Date()) -> Double {
        let distances = known ?? DriveGeometry.distances(route.shape)
        let total = totalMeters ?? distances.last ?? 0
        guard total > 0 else { return route.seconds }
        let remaining = max(0, total - progress)
        var seconds = route.seconds * remaining / total
        let hasConditions = averages.keys.contains { $0.contains(".") }
        if !hasConditions {
            for span in route.roads where span.routerSpeed > 0 {
                let length = max(0, span.end - max(progress, span.start))
                seconds += length / expectedSpeed(for: span) - length / span.routerSpeed
            }
            return max(0, seconds)
        }
        var elapsed = 0.0, cursor = progress, sampleEnd = progress
        var day: Bool?, wet: Double?
        let cruise = route.roads.reduce(0.0) { sum, span in
            sum + (span.routerSpeed > 0 ? max(0, span.end - span.start) / span.routerSpeed : 0)
        }
        let delayPerMeter = max(0, route.seconds - cruise) / total
        for span in route.roads {
            var start = max(span.start, progress)
            guard span.end.isFinite, span.end > start, span.routerSpeed > 0 else { continue }
            elapsed += max(0, start - cursor) * route.seconds / total
            while start < span.end {
                // Share a condition sample across short edges, but split long
                // highway stretches so one storm doesn't affect the whole trip.
                if start >= sampleEnd {
                    sampleEnd = start + 2_000
                    let mid = (start + min(total, sampleEnd)) / 2
                    day = nil
                    wet = nil
                    if let point = DriveGeometry.point(at: mid, shape: route.shape, distances: distances) {
                        let arrival = departure.addingTimeInterval(elapsed + (mid - start) / span.routerSpeed)
                        day = DriveWeather.daylight(at: point, time: arrival)
                        wet = weather.wetChance(at: point, arrival: arrival, departure: departure)
                    }
                }
                let end = min(span.end, sampleEnd)
                let length = end - start
                let travel = length / expectedSpeed(for: span, day: day, wetChance: wet)
                seconds += travel - length / span.routerSpeed
                elapsed += travel + length * delayPerMeter
                start = end
            }
            cursor = span.end
        }
        // Preserve the engine's modeled turn/delay time while replacing only
        // cruising times with a known limit or a separate unmarked-road sample.
        return max(0, seconds)
    }

    func flush() {
        if let data = try? JSONEncoder().encode(averages) { preferences.set(data, forKey: Self.key) }
        if let data = try? JSONEncoder().encode(cruising) { preferences.set(data, forKey: Self.cruiseKey) }
        unsavedSeconds = 0
    }

    func reset() {
        averages = [:]
        cruising = [:]
        preferences.removeObject(forKey: Self.key)
        preferences.removeObject(forKey: Self.cruiseKey)
        unsavedSeconds = 0
    }
}

enum DriveGeometry {
    static func advance(_ point: DrivePoint, heading: Double, meters: Double) -> DrivePoint? {
        guard heading.isFinite, (0..<360).contains(heading), meters.isFinite else { return nil }
        let radians = heading * .pi / 180
        let latitude = point.lat + cos(radians) * meters / 111_320
        let scale = cos((point.lat + latitude) * .pi / 360)
        guard abs(latitude) <= 90, scale > 0.000001 else { return nil }
        var longitude = point.lon + sin(radians) * meters / (111_320 * scale)
        if longitude > 180 { longitude -= 360 }
        if longitude < -180 { longitude += 360 }
        let projected = DrivePoint(lat: latitude, lon: longitude)
        return projected.valid ? projected : nil
    }

    static func distances(_ shape: [DrivePoint]) -> [Double] {
        guard !shape.isEmpty else { return [] }
        var result = [0.0]
        result.reserveCapacity(shape.count)
        for (a, b) in zip(shape, shape.dropFirst()) { result.append(result.last! + LocalRouteRefinement.distance(a, b)) }
        return result
    }

    struct Match {
        var progress: Double
        var separation: Double
        var heading: Double
        var segment: Int
    }

    /// First segment whose end reaches the requested cumulative distance.
    static func segment(at meters: Double, distances: [Double]) -> Int {
        var low = 0, high = max(0, distances.count - 2)
        while low < high {
            let mid = low + (high - low) / 2
            if distances[mid + 1] < meters { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    static func point(at meters: Double, shape: [DrivePoint], distances: [Double]) -> DrivePoint? {
        guard shape.count >= 2, shape.count == distances.count, let end = distances.last else { return nil }
        if meters >= end { return shape.last }
        if meters <= 0 { return shape.first }
        let i = segment(at: meters, distances: distances)
        let length = distances[i + 1] - distances[i]
        guard length > 0 else { return nil }
        return CameraAvoidanceZone.interpolate(shape[i], shape[i + 1], at: (meters - distances[i]) / length)
    }

    static func match(_ point: DrivePoint, shape: [DrivePoint], distances: [Double],
                      near progress: Double?, forward: Double = 500, course: Double? = nil,
                      expected: Double? = nil) -> Match? {
        guard shape.count >= 2, distances.count == shape.count else { return nil }
        let scale = max(0.01, cos(point.lat * .pi / 180))
        var best: Match?
        var bestScore = Double.infinity
        let first = progress.map { segment(at: $0 - 40, distances: distances) } ?? 0
        for i in first..<(shape.count - 1) {
            if let progress, distances[i] > progress + forward { break }
            if let progress, distances[i + 1] < progress - 40 { continue }
            let a = shape[i], b = shape[i + 1]
            let ax = (a.lon - point.lon) * scale * 111_320, ay = (a.lat - point.lat) * 111_320
            let dx = (b.lon - a.lon) * scale * 111_320, dy = (b.lat - a.lat) * 111_320
            let length2 = dx * dx + dy * dy
            guard length2 > 0 else { continue }
            let t = min(1, max(0, -(ax * dx + ay * dy) / length2))
            let separation = hypot(ax + t * dx, ay + t * dy)
            let heading = (atan2(dx, dy) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            let difference = course.map { abs(($0 - heading + 540).truncatingRemainder(dividingBy: 360) - 180) } ?? 0
            let along = distances[i] + t * (distances[i + 1] - distances[i])
            // Prefer the expected part of a loop when it passes the same spot twice.
            let continuity = expected.map { abs(along - $0) * 0.25 } ?? 0
            let score = separation + (difference > 90 ? 50 : 0) + continuity
            if score < bestScore {
                bestScore = score
                best = Match(progress: along, separation: separation, heading: heading, segment: i)
            }
        }
        return best
    }
}

/// Match once per fix. The ghost can then move along the same bends as the
/// camera target without running navigation or road matching on every frame.
struct DriveCameraPreview {
    let meters: Double
    let availableMeters: Double
    let point: (Double) -> DrivePoint?
    let offset: (DrivePoint, Double) -> Double?
    let trackedSpeed: Double?
    let coastSeconds: TimeInterval
    var target: DrivePoint? { point(meters) }

    init(meters: Double, shape: [DrivePoint], distances: [Double], progress: Double, limit: Double,
         trackedSpeed: Double? = nil, coastSeconds: TimeInterval = 1.25) {
        self.trackedSpeed = trackedSpeed
        self.coastSeconds = coastSeconds
        let available = max(0, min(limit, (distances.last ?? 0) - progress))
        availableMeters = available
        self.meters = min(meters, available)
        point = { distance in
            DriveGeometry.point(at: progress + min(max(0, distance), available), shape: shape, distances: distances)
        }
        // Re-anchor the old ghost by distance on the new path. Blending
        // latitude/longitude across different paths cuts through the bend.
        offset = { previous, expected in
            guard let match = DriveGeometry.match(previous, shape: shape, distances: distances,
                    near: progress + min(expected, available), forward: 80),
                  match.separation <= 5 else { return nil }
            return max(0, min(available, match.progress - progress))
        }
    }
}

/// Drive-mode follow camera. Frame the next direction or up to a minute of road.
enum DriveFollowCamera {
    // Keep the horizon above the map even with the driver low in the viewport.
    static let pitch = 60.0
    static let lookAheadSeconds: TimeInterval = 60
    static let minimumMovingSpeed = 1.0
    static let lookAtFraction = 0.34
    static let lookAheadFraction = 0.22
    static let blendSeconds = 0.55
    static let minDistance = 150.0
    static let cruisingMinDistance = 480.0
    static let maxDistance = 3000.0
    static let distancePerMeter = 1.28

    static func distance(forSpan span: Double) -> Double {
        min(maxDistance, max(minDistance, span * distancePerMeter))
    }

    static func lookAt(from point: DrivePoint, heading: Double, distance: Double) -> DrivePoint {
        guard point.valid, heading.isFinite, distance.isFinite else { return point }
        let course = normalizedHeading(heading)
        let meters = max(0, distance) * lookAheadFraction
        return DriveGeometry.advance(point, heading: course, meters: meters) ?? point
    }

    static func pose(user: DrivePoint, ahead: DrivePoint?, fallbackHeading: Double, speed: Double?) -> DriveFollowPose {
        let fallback = normalizedHeading(fallbackHeading)
        var heading = fallback
        let minute = max(0, speed ?? 0) * lookAheadSeconds
        var span = minute
        var target: DrivePoint?
        if let ahead, ahead.valid {
            let measured = LocalRouteRefinement.distance(user, ahead)
            span = measured
            if measured >= 12 {
                heading = bearing(from: user, to: ahead)
                target = ahead
            }
        }
        // A nearby instruction alone shouldn't trigger the stopped zoom at speed.
        let floor = min(cruisingMinDistance, distance(forSpan: minute))
        let distance = max(floor, distance(forSpan: span))
        let lookAt: DrivePoint
        if let target {
            lookAt = interpolate(user, target, lookAtFraction)
        } else {
            lookAt = Self.lookAt(from: user, heading: heading, distance: distance)
        }
        return DriveFollowPose(point: lookAt, heading: heading, distance: distance, pitch: pitch)
    }

    static func bearing(from: DrivePoint, to: DrivePoint) -> Double {
        let scale = cos((from.lat + to.lat) * .pi / 360)
        let dx = (to.lon - from.lon) * scale
        let dy = to.lat - from.lat
        return normalizedHeading(atan2(dx, dy) * 180 / .pi)
    }

    static func interpolate(_ a: DrivePoint, _ b: DrivePoint, _ fraction: Double) -> DrivePoint {
        let t = min(1, max(0, fraction))
        return DrivePoint(lat: a.lat + (b.lat - a.lat) * t, lon: a.lon + (b.lon - a.lon) * t)
    }

    static func normalizedHeading(_ heading: Double) -> Double {
        guard heading.isFinite else { return 0 }
        return (heading.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
    }

    static func headingDelta(from: Double, to: Double) -> Double {
        (to - from + 540).truncatingRemainder(dividingBy: 360) - 180
    }

    static func blendHeading(from: Double, to: Double, fraction: Double) -> Double {
        let t = min(1, max(0, fraction))
        return normalizedHeading(from + headingDelta(from: from, to: to) * t)
    }

    static func blend(_ current: DriveFollowPose, toward target: DriveFollowPose, elapsed: TimeInterval) -> DriveFollowPose {
        let fraction = 1 - exp(-max(0, elapsed) / blendSeconds)
        if fraction >= 0.995 || current.isNear(target) { return target }
        return DriveFollowPose(
            point: DrivePoint(
                lat: current.point.lat + (target.point.lat - current.point.lat) * fraction,
                lon: current.point.lon + (target.point.lon - current.point.lon) * fraction
            ),
            heading: blendHeading(from: current.heading, to: target.heading, fraction: fraction),
            distance: current.distance + (target.distance - current.distance) * fraction,
            pitch: current.pitch + (target.pitch - current.pitch) * fraction
        )
    }
}

struct DriveFollowPose: Equatable {
    var point: DrivePoint
    var heading: Double
    var distance: Double
    var pitch: Double

    func isNear(_ other: DriveFollowPose) -> Bool {
        LocalRouteRefinement.distance(point, other.point) < 0.4
            && abs(DriveFollowCamera.headingDelta(from: heading, to: other.heading)) < 0.2
            && abs(distance - other.distance) < 1
            && abs(pitch - other.pitch) < 0.2
    }
}

/// Foreground guidance state, independent of journal/check-in persistence.
@MainActor
final class DriveNavigation: ObservableObject {
    @Published private(set) var route: DriveRoute?
    @Published private(set) var progress = 0.0
    @Published private(set) var remainingSeconds = 0.0
    @Published private(set) var remainingMeters = 0.0
    @Published private(set) var instruction = ""
    @Published private(set) var turnMeters = 0.0
    @Published private(set) var heading = 0.0
    @Published private(set) var speed: Double?
    @Published private(set) var limit: Double?
    @Published private(set) var arrived = false
    @Published private(set) var rerouting = false
    @Published private(set) var status = ""
    @Published var voiceEnabled = true { didSet { if !voiceEnabled { voice.stop() } } }
    var active: Bool { route != nil }
    var allowsCruiseLearning: Bool {
        guard let route else { return true }
        return !arrived && !rerouting && offRouteCount == 0 &&
            !route.maneuvers.contains { abs($0.distance - progress) < 40 }
    }
    var currentRoad: DriveRoadSpan? {
        guard active, !arrived, offRouteCount == 0, speed != nil else { return nil }
        return route?.roads.first { progress >= $0.start && progress < $0.end }
    }
    private let profile: DriveSpeedProfile
    private let voice = DriveVoice()
    private let planner: ([DrivePoint], DriveOptions) async throws -> PrivacyMapModel.RoutePlan
    private var distances: [Double] = []
    private var stops: [(point: DrivePoint, distance: Double)] = []
    private var options = DriveOptions()
    private var previous: (fix: LocationFix, span: Int)?
    private var lastFixAt: Date?
    private var offRouteSince: Date?
    private var offRouteCount = 0
    private var lastReroute = Date.distantPast
    private var rerouteTask: Task<Void, Never>?
    private var spoken = Set<String>()
    private var generation = UUID()

    init(profile: DriveSpeedProfile = .shared,
         planner: @escaping ([DrivePoint], DriveOptions) async throws -> PrivacyMapModel.RoutePlan = { try await PrivacyRouting.plan(points: $0, options: $1) }) {
        self.profile = profile; self.planner = planner
    }

    @discardableResult
    func start(route: DriveRoute, points: [DrivePoint], options: DriveOptions, fix: LocationFix?, now: Date = Date()) -> Bool {
        guard let fix, usable(fix, now: now) else { status = "Waiting for an accurate current GPS location."; return false }
        stop()
        self.options = options
        install(route, points: points)
        // Start at the beginning. Starting far from the planned origin triggers
        // recalculation from the actual car location, preserving all via stops.
        update(fix, now: now)
        return true
    }

    func stop() {
        generation = UUID(); rerouteTask?.cancel(); rerouteTask = nil
        profile.flush(); voice.stop(); route = nil; previous = nil; lastFixAt = nil
        arrived = false; rerouting = false; status = ""; offRouteSince = nil; offRouteCount = 0
        lastReroute = .distantPast
    }

    func suspend() { previous = nil; voice.stop(); profile.flush() }

    private func install(_ value: DriveRoute, points: [DrivePoint]) {
        route = value; distances = DriveGeometry.distances(value.shape); progress = 0
        var offset = 0.0
        stops = value.legs.enumerated().compactMap { index, leg in
            offset += DriveGeometry.distances(leg).last ?? 0
            guard index + 1 < points.count else { return nil }
            return (points[index + 1], offset)
        }
        remainingMeters = distances.last ?? 0
        remainingSeconds = profile.estimatedSeconds(for: value, distances: distances)
        let next = value.maneuvers.first { $0.distance > 8 }
        instruction = next?.instruction ?? "Continue to your destination"
        turnMeters = next?.distance ?? remainingMeters
        if let first = value.shape.first,
           let match = DriveGeometry.match(first, shape: value.shape, distances: distances, near: 0) { heading = match.heading }
        previous = nil; lastFixAt = nil; spoken = []; offRouteSince = nil; offRouteCount = 0
    }

    func update(_ fix: LocationFix, now: Date = Date()) {
        guard let route, !arrived else { return }
        guard usable(fix, now: now) else {
            previous = nil; speed = nil; limit = nil; voice.stop()
            status = "GPS signal is weak. Waiting for an accurate location."; return
        }
        guard fix.timestamp > (lastFixAt ?? .distantPast) else { return }
        let elapsed = lastFixAt.map { min(30, max(1, fix.timestamp.timeIntervalSince($0))) } ?? 1
        lastFixAt = fix.timestamp
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        speed = fix.speed
        let course = (fix.speed ?? 0) >= 2 ? fix.course : nil
        guard let match = DriveGeometry.match(point, shape: route.shape, distances: distances, near: progress,
                                               forward: max(150, (fix.speed ?? 15) * elapsed + 80), course: course) else { return }
        let headingDifference = course.map { abs(($0 - match.heading + 540).truncatingRemainder(dividingBy: 360) - 180) } ?? 0
        if match.separation > max(35, fix.accuracy * 1.5) || headingDifference > 110 {
            voice.stop()
            previous = nil; limit = nil; offRouteCount += 1
            if let course { heading = course }
            if offRouteSince == nil { offRouteSince = fix.timestamp }
            if !rerouting && !status.hasPrefix("Could not recalculate") { status = "Off route. Finding your position…" }
            if offRouteCount >= 3, fix.timestamp.timeIntervalSince(offRouteSince!) >= 5 { recalculate(from: point, now: now) }
            return
        }
        offRouteSince = nil; offRouteCount = 0
        if !rerouting { status = route.isFallback ? route.fallbackSummary : "" }
        progress = max(progress, match.progress)
        if let course {
            // Smooth small course noise across north without rotating the long way.
            let change = (course - heading + 540).truncatingRemainder(dividingBy: 360) - 180
            heading = (heading + change * 0.6 + 360).truncatingRemainder(dividingBy: 360)
        } else if (fix.speed ?? 0) >= 2 { heading = match.heading }
        remainingMeters = max(0, (distances.last ?? 0) - progress)
        let spanIndex = route.roads.firstIndex { progress >= $0.start && progress < $0.end }
        limit = spanIndex.flatMap { route.roads[$0].limit }
        if match.separation <= 15 { learn(fix, spanIndex: spanIndex, route: route) }
        else { previous = nil }
        refreshEstimate(now: now)
        if remainingMeters <= 35, let end = route.shape.last, LocalRouteRefinement.distance(point, end) <= 35 {
            arrived = true; remainingMeters = 0; remainingSeconds = 0; instruction = "You have arrived"; status = ""
            profile.flush(); if voiceEnabled { voice.say(instruction) }; return
        }
        let next = route.maneuvers.enumerated().first { $0.element.distance > progress + 8 }
        instruction = next?.element.instruction ?? "Continue to your destination"
        turnMeters = max(0, (next?.element.distance ?? (distances.last ?? 0)) - progress)
        if let next, voiceEnabled, !rerouting {
            let threshold = max(80, (fix.speed ?? 10) * 20)
            let stage = turnMeters < max(20, (fix.speed ?? 5) * 5) ? "now" : "soon"
            let key = "\(next.offset)-\(stage)"
            if turnMeters <= threshold, spoken.insert(key).inserted {
                let distance = turnMeters < 160 ? "\(Int((turnMeters * 3.28084 / 10).rounded()) * 10) feet" : String(format: "%.1f miles", turnMeters / 1609.344)
                let prefix = stage == "now" ? "Now, " : "In \(distance), "
                voice.say(prefix + next.element.spoken)
            }
        }
    }

    func refreshEstimate(now: Date = Date()) {
        guard let route, !arrived else { return }
        remainingSeconds = profile.estimatedSeconds(for: route, after: progress, distances: distances, departure: now)
    }

    func checkSignal(now: Date = Date()) {
        guard active, !arrived, let lastFixAt, now.timeIntervalSince(lastFixAt) > 10 else { return }
        previous = nil; speed = nil; limit = nil; voice.stop()
        status = "GPS signal is weak. Waiting for an accurate location."
    }

    func acceptLiveRoadLimit(_ reading: DriveRoadReading) {
        guard !reading.isSectionLimit, var route, !arrived, offRouteCount == 0, reading.timestamp == lastFixAt, let posted = reading.limit,
              let index = route.roads.firstIndex(where: { progress >= $0.start && progress < $0.end }),
              route.roads[index].roadID == reading.id, route.roads[index].kind == reading.kind,
              route.roads[index].limit == nil else { return }
        // Fill a missing route limit only for the very same directed edge.
        // Do not spread a nearby road's sign across another road or the trip.
        route.roads[index].limit = posted
        self.route = route; limit = posted
        refreshEstimate(now: reading.timestamp)
    }

    /// Project from the time of the fix so a delayed sample doesn't pull the
    /// estimate backwards between GPS updates. Never advance guidance or save it.
    func checkInProjection(fix: LocationFix?, timer: CheckInTimerState, now: Date,
                           roadAhead: DriveRoadAhead? = nil) -> DrivePoint? {
        guard timer.remaining > 0, timer.remaining <= CheckInTimerState.previewWindow else { return nil }
        return projectedPoint(fix: fix, now: now, seconds: timer.remaining, roadAhead: roadAhead)
    }

    func cameraTarget(fix: LocationFix, roadAhead: DriveRoadAhead?) -> DrivePoint? {
        cameraPreview(fix: fix, roadAhead: roadAhead)?.target
    }

    /// Aim at the same instruction as the banner. A check-in can be beyond
    /// that turn, so only the camera and ghost stop there.
    func cameraPreview(fix: LocationFix, roadAhead: DriveRoadAhead?) -> DriveCameraPreview? {
        let speed = fix.speed ?? 0
        guard (0...70).contains(speed), usable(fix, now: fix.timestamp) else { return nil }
        // Keep the car anchored to an already matched street at a light.
        let meters = speed >= DriveFollowCamera.minimumMovingSpeed ? speed * DriveFollowCamera.lookAheadSeconds : 0
        if let route, lastFixAt == fix.timestamp, !arrived, !rerouting, offRouteCount == 0 {
            return DriveCameraPreview(meters: meters, shape: route.shape, distances: distances,
                                      progress: progress, limit: turnMeters)
        }
        // An unverified GPS tangent is not a road. Wait for the next match.
        return active ? nil : roadAhead?.cameraPreview(fix, meters: meters)
    }

    func projectedPoint(fix: LocationFix?, now: Date, seconds: TimeInterval,
                        roadAhead: DriveRoadAhead? = nil) -> DrivePoint? {
        guard seconds > 0, let fix, usable(fix, now: now),
              let speed = fix.speed, speed.isFinite, speed >= 0 else { return nil }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let meters = speed * max(0, seconds + now.timeIntervalSince(fix.timestamp))
        guard meters > 0 else { return point }
        if let route, lastFixAt == fix.timestamp, !arrived, !rerouting, offRouteCount == 0 {
            return DriveGeometry.point(at: progress + meters, shape: route.shape, distances: distances)
        }
        if !active, let predicted = roadAhead?.project(fix, meters: meters) { return predicted }
        guard let course = fix.course else { return nil }
        return DriveGeometry.advance(point, heading: course, meters: meters)
    }

    /// Follow bends and upcoming turns for camera warnings, using only the next
    /// portion of the route while GPS still matches it.
    func cameraLookAhead(meters: Double) -> [DrivePoint] {
        guard let route, !arrived, !rerouting, offRouteCount == 0, meters > 0 else { return [] }
        var path: [DrivePoint] = []
        let end = progress + meters
        let first = DriveGeometry.segment(at: progress, distances: distances)
        for i in first..<max(0, route.shape.count - 1) {
            let startDistance = distances[i], endDistance = distances[i + 1]
            guard endDistance > progress, endDistance > startDistance else { continue }
            if startDistance >= end { break }
            if path.isEmpty {
                let fraction = max(0, (progress - startDistance) / (endDistance - startDistance))
                path.append(CameraAvoidanceZone.interpolate(route.shape[i], route.shape[i + 1], at: fraction))
            }
            let fraction = min(1, (end - startDistance) / (endDistance - startDistance))
            path.append(CameraAvoidanceZone.interpolate(route.shape[i], route.shape[i + 1], at: fraction))
            if endDistance >= end { break }
        }
        return path
    }

    private func usable(_ fix: LocationFix, now: Date) -> Bool {
        fix.isRecordable(now: now) && fix.accuracy <= 35 && now.timeIntervalSince(fix.timestamp) >= -2
            && now.timeIntervalSince(fix.timestamp) <= 10
    }

    private func learn(_ fix: LocationFix, spanIndex: Int?, route: DriveRoute) {
        defer { previous = spanIndex.map { (fix, $0) } }
        guard !rerouting, let spanIndex, let previous, previous.span == spanIndex,
              route.roads[spanIndex].learnable,
              let limit = route.roads[spanIndex].limit,
              let speed = fix.speed, let previousSpeed = previous.fix.speed,
              let accuracy = fix.speedAccuracy, let previousAccuracy = previous.fix.speedAccuracy,
              accuracy <= 3, previousAccuracy <= 3, fix.accuracy <= 20, previous.fix.accuracy <= 20,
              speed >= 2, previousSpeed >= 2,
              !route.maneuvers.contains(where: { abs($0.distance - progress) < 40 }) else { return }
        profile.record(kind: route.roads[spanIndex].kind, speed: (speed + previousSpeed) / 2, limit: limit,
                       seconds: fix.timestamp.timeIntervalSince(previous.fix.timestamp), fix: fix)
    }

    private func recalculate(from point: DrivePoint, now: Date) {
        guard !rerouting, now.timeIntervalSince(lastReroute) >= 20 else { return }
        let pending = stops.enumerated().compactMap { index, stop in
            index == stops.count - 1 || stop.distance > progress + 25 ? stop.point : nil
        }
        guard !pending.isEmpty else { return }
        rerouting = true; status = "Recalculating with your avoidance settings…"; lastReroute = now
        voice.stop()
        let token = generation, options = options, strategy = route?.cameraStrategy
        rerouteTask = Task {
            do {
                let points = [point] + pending
                let result = try await planner(points, options)
                try Task.checkCancellation()
                guard token == generation else { return }
                guard var best = result.routes.first(where: { PrivacyRouting.reachesAnchors($0, points: points) }) else {
                    throw RoutingFailure("Could not recalculate a route through the remaining stops.")
                }
                best.cameraStrategy = strategy
                install(best, points: points); rerouting = false
                status = best.isFallback ? best.fallbackSummary : "Route recalculated."
            } catch {
                guard !Task.isCancelled, token == generation else { return }
                rerouting = false; status = "Could not recalculate. \(error.localizedDescription)"
            }
        }
    }
}

@MainActor
private final class DriveVoice: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    override init() { super.init(); synthesizer.delegate = self }
    func say(_ text: String) {
        guard !synthesizer.isSpeaking else { return }
        try? DriveAudioSession.acquire("directions")
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        synthesizer.speak(utterance)
    }
    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        DriveAudioSession.release("directions")
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.synthesizer.isSpeaking { DriveAudioSession.release("directions") }
        }
    }
}
