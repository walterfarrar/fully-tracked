import Combine
import Foundation

struct DriveRoadReading {
    var point: DrivePoint
    var timestamp: Date
    var id: String
    var kind: DriveRoadKind
    var limit: Double?
    var heading: Double
    var learnable = true
    var isSectionLimit = false
    var sectionRoute: UInt16? = nil
    var supplement: LimitSource?
    var correctionKey: String?
    var wayID: UInt32?
    var isRamp = false
    var canRecordCruise = false
    var allowsOnlineLimit = false
    var unmarked: Bool {
        canRecordCruise && !isRamp && (source?.isEstimate == true || (limit == nil && sectionRoute == nil))
    }
    var source: LimitSource? { supplement ?? (isSectionLimit ? .fhwa : nil) }

    static func headingDifference(_ a: Double, _ b: Double) -> Double {
        abs((a - b + 540).truncatingRemainder(dividingBy: 360) - 180)
    }

    func applies(to fix: LocationFix) -> Bool {
        let distance = LocalRouteRefinement.distance(point, DrivePoint(lat: fix.latitude, lon: fix.longitude))
        let age = fix.timestamp.timeIntervalSince(timestamp)
        guard age >= 0, distance <= 25,
              age <= 5 || ((fix.speed ?? .infinity) < 1 && distance <= 5) else { return false }
        return (fix.speed ?? 0) < 2 || fix.course.map { Self.headingDifference($0, heading) <= 40 } != false
    }

    /// Display only. A single highway GPS update can travel farther than the
    /// 25 m match radius. Keep the sign while the next lookup is in flight
    /// only if movement is consistent with continuing along this road.
    func canDisplayDuringRefresh(to fix: LocationFix) -> Bool {
        let age = fix.timestamp.timeIntervalSince(timestamp)
        guard limit != nil, age > 0, age <= 2, let speed = fix.speed, speed.isFinite, speed >= 2,
              let course = fix.course, Self.headingDifference(course, heading) <= 25 else { return false }
        let position = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let distance = LocalRouteRefinement.distance(point, position)
        guard distance <= min(80, speed * age + 15) else { return false }
        let dx = (position.lon - point.lon) * cos(point.lat * .pi / 180)
        let bearing = atan2(dx, position.lat - point.lat) * 180 / .pi
        return Self.headingDifference(bearing, heading) <= 25
    }
}

enum DriveSpeedWarning {
    // Evenly spaced sRGB stops from the posted limit to 10 mph over.
    private static let stops: [SIMD3<Double>] = [
        SIMD3(0.15, 0.83, 0.32), SIMD3(1, 0.9, 0), SIMD3(1, 0.5, 0), SIMD3(1, 0.12, 0.12)
    ]

    static func milesPerHour(_ metersPerSecond: Double?) -> Double? {
        metersPerSecond.flatMap { $0.isFinite && $0 >= 0 ? $0 / 0.44704 : nil }
    }

    static func overageMPH(speed: Double?, limit: Double?, source: LimitSource? = nil) -> Double? {
        guard source?.isEstimate != true else { return nil }
        guard let speed = milesPerHour(speed), let limit = milesPerHour(limit), limit.rounded() > 0 else { return nil }
        // Compare to the same whole-mph sign the driver sees. OSM stores mph
        // signs as rounded km/h (e.g. 55 mph becomes 89 km/h).
        let delta = speed - limit.rounded()
        return delta > 0.000001 ? delta : 0
    }

    static func color(overageMPH: Double?) -> SIMD3<Double> {
        guard let overageMPH, overageMPH.isFinite else { return SIMD3(repeating: 1) }
        let position = min(10, max(0, overageMPH)) / 10 * Double(stops.count - 1)
        let index = min(Int(position), stops.count - 2)
        let fraction = position - Double(index)
        return stops[index] + (stops[index + 1] - stops[index]) * fraction
    }
}

/// Live road metadata is independent of route guidance. It works without a
/// destination, and fills gaps when route metadata lacks a posted speed limit.
@MainActor
final class DriveRoadMonitor: ObservableObject {
    @Published private(set) var speed: Double?
    @Published private(set) var limit: Double?
    @Published private(set) var currentReading: DriveRoadReading?
    @Published private(set) var roadAhead: DriveRoadAhead?
    @Published private(set) var status = "Waiting for an accurate GPS reading."
    private let profile: DriveSpeedProfile
    private let lookup: ([LocationFix]) async throws -> DriveRoadReading
    private let loadAhead: (DriveRoadReading, Double) async throws -> DriveRoadAhead?
    private var fixes: [LocationFix] = []
    private var reading: DriveRoadReading?
    private var previous: (fix: LocationFix, reading: DriveRoadReading)?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var lastAttempt = Date.distantPast
    private var usesPlannedLimit = false
    private var allowsCruise = true
    private var lookAheadSeconds: TimeInterval?
    private var previewTask: Task<Void, Never>?
    private var lastPreviewAttempt = Date.distantPast
    private var possibleRoadChange: DriveRoadReading?
    private var track: DriveRoadTrack?

    func cameraPreview(for fix: LocationFix) -> DriveCameraPreview? {
        guard let lookAheadSeconds else { return nil }
        return track?.cameraPreview(at: fix.timestamp, seconds: lookAheadSeconds)
    }

    private func setTrack(_ next: DriveRoadTrack?) {
        possibleRoadChange = nil
        track = next
        // Publish after installing progress so the first frame uses the new road.
        if next != nil || roadAhead != nil { roadAhead = next?.path }
    }

    init(profile: DriveSpeedProfile = .shared,
         loadAhead: @escaping (DriveRoadReading, Double) async throws -> DriveRoadAhead? = DriveRoadAhead.load,
         lookup: @escaping ([LocationFix]) async throws -> DriveRoadReading = { try await DriveRoadMetadata.locate(fixes: $0) }) {
        self.profile = profile; self.lookup = lookup; self.loadAhead = loadAhead
    }

    func update(_ fix: LocationFix, plannedRoad: DriveRoadSpan? = nil, allowCruise: Bool = true, now: Date = Date()) {
        allowsCruise = allowCruise && (plannedRoad?.learnable ?? true) && (plannedRoad?.missingLimit ?? true)
        // Update the lock even if the metadata engine is busy or offline.
        // Never count the same GPS sample twice as evidence for a turn.
        if let time = track?.timestamp, fix.timestamp <= time { return }
        if (-2...10).contains(now.timeIntervalSince(fix.timestamp)), track?.advance(fix) == false {
            setTrack(nil)
            lastPreviewAttempt = .distantPast
        }
        guard fix.isRecordable(now: now), fix.accuracy <= 35,
              now.timeIntervalSince(fix.timestamp) >= -2, now.timeIntervalSince(fix.timestamp) <= 10 else {
            // Don't throw out the last good trace for one noisy GPS sample.
            // Hide the sign and break speed learning until a fresh match.
            if let last = fixes.last, now.timeIntervalSince(last.timestamp) <= 10 {
                reset(keepTrace: true)
            } else { suspend() }
            return
        }
        guard fix.timestamp > (fixes.last?.timestamp ?? .distantPast) else { return }
        if let last = fixes.last, fix.timestamp.timeIntervalSince(last.timestamp) > 10 { suspend() }
        fixes.append(fix)
        fixes = Array(fixes.filter { fix.timestamp.timeIntervalSince($0.timestamp) <= 20 }.suffix(8))
        speed = fix.speed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        usesPlannedLimit = plannedRoad?.limit != nil
        if let known = plannedRoad?.limit {
            generation = UUID(); task?.cancel(); task = nil
            limit = known; previous = nil; reading = nil; currentReading = nil
            status = "Posted speed limit from the selected route's downloaded road data."
            // DriveNavigation records these samples; do not count them twice.
            return
        }
        if let reading, reading.applies(to: fix) {
            apply(reading, to: fix)
            if (fix.speed ?? .infinity) < 1, now.timeIntervalSince(lastAttempt) < 30 { return }
        } else if currentReading?.canDisplayDuringRefresh(to: fix) != true {
            clearDisplay()
        }
        guard fixes.count >= 2 else { status = "Identifying your current road…"; return }
        requestIfNeeded(now: now)
    }

    private func requestIfNeeded(now: Date) {
        // Allow jitter in the nominal 1 Hz GPS stream.
        guard task == nil, now.timeIntervalSince(lastAttempt) >= 0.75, fixes.count >= 2 else { return }
        lastAttempt = now
        let samples = fixes, token = generation
        task = Task {
            do {
                let value = try await lookup(samples)
                try Task.checkCancellation()
                guard generation == token, !usesPlannedLimit, let current = fixes.last else { return }
                reading = value
                // A highway fix can be more than 25 m old by the time the
                // lookup finishes. Validate the path against the latest fix.
                refreshPreview(road: value, fix: current)
                // Another fix may have arrived while the engine was busy.
                if value.applies(to: current) || value.canDisplayDuringRefresh(to: current) { apply(value, to: current) }
                else { clearDisplay(); previous = nil }
            } catch {
                guard !Task.isCancelled, generation == token else { return }
                previous = nil
                if let latest = fixes.last, currentReading?.applies(to: latest) != true,
                   currentReading?.canDisplayDuringRefresh(to: latest) != true { clearDisplay() }
                status = "Speed limit lookup: \(error.localizedDescription)"
            }
            guard generation == token else { return }
            task = nil
            if let latest = fixes.last, latest.timestamp > samples[samples.count - 1].timestamp {
                requestIfNeeded(now: latest.timestamp)
            }
        }
    }

    private func clearDisplay() {
        limit = nil
        currentReading = nil
        status = "Updating the speed limit for your current road…"
    }

    private func apply(_ value: DriveRoadReading, to fix: LocationFix) {
        limit = value.limit
        currentReading = value
        if value.isSectionLimit {
            status = (value.source ?? .fhwa).description + " Follow posted signs."
            if !value.unmarked { previous = nil; return }
        } else {
            status = value.limit == nil ? "Speed limit unavailable in map data." : "Posted speed limit from the current downloaded road."
        }
        // A recently cached sign can remain visible during a lookup, but only
        // a road match for this exact GPS sample may teach driving speeds.
        guard value.timestamp == fix.timestamp else { return }
        if value.unmarked && !allowsCruise { previous = nil; return }
        defer { previous = (fix, value) }
        guard let old = previous, old.reading.id == value.id, old.reading.kind == value.kind,
              fix.timestamp > old.fix.timestamp,
              let speed = fix.speed, let oldSpeed = old.fix.speed, speed >= 2, oldSpeed >= 2,
              fix.accuracy <= 20, old.fix.accuracy <= 20,
              let accuracy = fix.speedAccuracy, let oldAccuracy = old.fix.speedAccuracy, accuracy >= 0, oldAccuracy >= 0,
              accuracy <= 3, oldAccuracy <= 3,
              fix.course.flatMap({ course in old.fix.course.map { DriveRoadReading.headingDifference(course, $0) <= 20 } }) == true
        else { return }
        let seconds = fix.timestamp.timeIntervalSince(old.fix.timestamp)
        if value.unmarked && old.reading.unmarked {
            profile.recordCruise(kind: value.kind, speed: (speed + oldSpeed) / 2, seconds: seconds)
        } else if value.learnable, old.reading.learnable, let limit = value.limit, old.reading.limit == limit {
            profile.record(kind: value.kind, speed: (speed + oldSpeed) / 2, limit: limit, seconds: seconds, fix: fix)
        }
    }

    func setPreviewDeadline(_ deadline: Date?) {
        setLookAheadSeconds(deadline.map { max(0, $0.timeIntervalSinceNow) })
    }

    func setLookAheadSeconds(_ seconds: TimeInterval?) {
        let value = seconds.flatMap { $0 > 0 ? $0 : nil }
        guard lookAheadSeconds != value else { return }
        lookAheadSeconds = value
        previewTask?.cancel()
        previewTask = nil
        lastPreviewAttempt = .distantPast
        possibleRoadChange = nil
        if value == nil { setTrack(nil) }
        if let currentReading, let fix = fixes.last, currentReading.applies(to: fix) {
            refreshPreview(road: currentReading, fix: fix)
        }
    }

    private func refreshPreview(road: DriveRoadReading, fix: LocationFix) {
        guard let lookAheadSeconds, let speed = fix.speed, (DriveFollowCamera.minimumMovingSpeed...70).contains(speed),
              (0...3).contains(fix.timestamp.timeIntervalSince(road.timestamp)) else { return }
        let meters = speed * lookAheadSeconds
        if let track {
            if track.departures > 0 {
                // An edge ID can change on the same street, or stay the same
                // through a turn. Require actual movement away from the path.
                guard track.departures >= 2, road.applies(to: fix),
                      travelAgrees(with: road, at: fix) else { return }
                // A pending extension of the old road must not delay a turn.
                previewTask?.cancel()
                previewTask = nil
                lastPreviewAttempt = .distantPast
            } else if track.remaining > meters + speed * 6 {
                // Even repeated nearby edge IDs are not a reason to take an
                // exit while the trace continues down the current road.
                possibleRoadChange = nil
                return
            } else if !track.path.matches(road) {
                // A new edge may extend a short path. Confirm its identity
                // first, then verify its actual geometry before swapping.
                let prior = possibleRoadChange
                possibleRoadChange = road
                guard let prior, road.timestamp > prior.timestamp,
                      road.timestamp.timeIntervalSince(prior.timestamp) <= 4,
                      prior.id == road.id || (road.wayID != nil && prior.wayID == road.wayID) else { return }
                lastPreviewAttempt = .distantPast
            }
        }
        possibleRoadChange = nil
        // Refresh before the horizon runs out. Keep the usable portion on
        // screen until a longer continuation is ready, even on lookup failure.
        let cooldown: TimeInterval = track == nil ? 1 : 4
        guard previewTask == nil, fix.timestamp.timeIntervalSince(lastPreviewAttempt) >= cooldown else { return }
        lastPreviewAttempt = fix.timestamp
        previewTask = Task {
            let result = try? await loadAhead(road, meters)
            guard !Task.isCancelled else { return }
            previewTask = nil
            guard let result, let latest = fixes.last, let reading, result.matches(reading),
                  let candidate = DriveRoadTrack(path: result, fix: latest) else { return }
            if let track {
                if track.departures == 0 {
                    guard candidate.extends(track) else { return }
                } else {
                    guard track.departures >= 2, travelAgrees(with: reading, at: latest) else { return }
                }
            }
            setTrack(candidate)
        }
    }

    private func travelAgrees(with road: DriveRoadReading, at fix: LocationFix) -> Bool {
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        for prior in fixes.dropLast().reversed() {
            guard fix.timestamp.timeIntervalSince(prior.timestamp) <= 6 else { break }
            let start = DrivePoint(lat: prior.latitude, lon: prior.longitude)
            guard LocalRouteRefinement.distance(start, point) >= max(12, prior.accuracy + fix.accuracy) else { continue }
            let heading = DriveFollowCamera.bearing(from: start, to: point)
            return DriveRoadReading.headingDifference(heading, road.heading) <= 30
        }
        return false
    }

    func saveLimit(_ mph: Int?, key: String) {
        guard let currentReading, currentReading.correctionKey == key, (speed ?? .infinity) < 1,
              abs(currentReading.timestamp.timeIntervalSinceNow) < 30 else { return }
        SpeedPacks.save(mph, for: key)
        reset(keepTrace: true)
        requestIfNeeded(now: Date())
    }

    func checkSignal(now: Date = Date()) {
        guard let last = fixes.last, now.timeIntervalSince(last.timestamp) > 10 else { return }
        suspend()
    }

    func suspend() {
        reset(keepTrace: false)
        Task { await LiveSpeedLimits.shared.cancelDownloads() }
        profile.flush()
    }

    private func reset(keepTrace: Bool) {
        possibleRoadChange = nil
        previewTask?.cancel(); previewTask = nil; lastPreviewAttempt = .distantPast
        if !keepTrace {
            fixes = []
            setTrack(nil)
        }
        generation = UUID(); task?.cancel(); task = nil
        reading = nil; previous = nil; lastAttempt = .distantPast; usesPlannedLimit = false
        speed = nil; limit = nil; currentReading = nil; status = "Waiting for an accurate GPS reading."
    }
}
