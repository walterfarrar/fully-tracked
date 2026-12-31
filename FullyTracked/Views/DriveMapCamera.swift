import Combine
import MapKit
import SwiftUI
import QuartzCore

enum DriveHorizon: Int {
    case thirty = 30, sixty = 60

    func secondsAhead(untilEnd seconds: TimeInterval) -> TimeInterval {
        min(Double(rawValue), max(0, seconds))
    }

    // Ten seconds per interval, from arrival to a full minute of open road.
    private static let spectrum: [SIMD3<Double>] = [
        SIMD3(0.90, 0.12, 0.12), SIMD3(0.99, 0.44, 0.05), SIMD3(0.98, 0.81, 0.04),
        SIMD3(0.10, 0.70, 0.24), SIMD3(0.06, 0.49, 0.95), SIMD3(0.27, 0.22, 0.76),
        SIMD3(0.63, 0.25, 0.88)
    ]

    static func color(at seconds: TimeInterval) -> SIMD3<Double> {
        let position = DriveHorizon.sixty.secondsAhead(untilEnd: seconds) / 10
        let i = min(Int(position), spectrum.count - 2)
        return spectrum[i] + (spectrum[i + 1] - spectrum[i]) * (position - Double(i))
    }
}

/// Ease only distance. Every displayed frame samples the matched geometry.
private struct DriveGhostMotion {
    private var preview: DriveCameraPreview?
    private var meters = 0.0
    private var targetMeters = 0.0
    private var returning = false
    private(set) var point: DrivePoint?

    mutating func update(_ next: DriveCameraPreview?, travel: Double, stopped: Bool, wasStopped: Bool,
                         maxMeters: Double = .infinity) {
        guard let next else {
            if stopped { returning = true }
            else { self = DriveGhostMotion() }
            return
        }
        targetMeters = min(maxMeters, next.meters)
        if let point {
            if let along = next.offset(point, meters + travel) {
                meters = max(0, along - travel)
            } else {
                // A new branch has no valid interpolation from the old one.
                meters = min(meters, targetMeters)
            }
        } else {
            meters = wasStopped ? 0 : targetMeters
        }
        preview = next
        returning = stopped
    }

    mutating func step(travel: Double, elapsed: Double) -> Bool {
        guard let preview else { return false }
        let goal = returning ? 0 : targetMeters
        let decay = exp(-elapsed / DriveFollowCamera.blendSeconds)
        meters = goal + (meters - goal) * decay
        if returning && meters < 5 {
            self = DriveGhostMotion()
            return false
        }
        let settled = abs(meters - goal) < 0.25
        if settled { meters = goal }
        point = preview.point(meters + travel)
        return !settled
    }
}

/// Display-only motion between GPS readings.
struct DriveFollowMotion {
    static let horizon = 1.25
    private(set) var pose: DriveFollowPose
    private(set) var driver: DrivePoint?
    private var nearMotion = DriveGhostMotion()
    private var farMotion = DriveGhostMotion()
    private var driverPath: DriveCameraPreview?
    private var coastHorizon = Self.horizon
    private var secondsAtFix = TimeInterval.infinity
    private(set) var secondsToEnd = TimeInterval.infinity
    var ghost30: DrivePoint? { nearMotion.point }
    var ghost60: DrivePoint? { farMotion.point }
    private var target: DriveFollowPose
    private var turnHeading: Double
    private var origin: DrivePoint
    private var stopped = false
    private var speed = 0.0
    private var course = 0.0
    private var sampleTime: TimeInterval
    private var previousFrame: TimeInterval

    init(start: DriveFollowPose, now: TimeInterval) {
        pose = start
        target = start
        turnHeading = start.heading
        origin = start.point
        sampleTime = now
        previousFrame = now
    }

    @discardableResult
    mutating func update(target: DriveFollowPose, preview: DriveCameraPreview? = nil,
                         fix: LocationFix, age: TimeInterval, now: TimeInterval) -> Bool {
        let locked = preview?.trackedSpeed != nil
        let measured = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let point = locked ? (preview?.point(0) ?? measured) : measured
        let displaySpeed = preview?.trackedSpeed ?? fix.speed
        let moving = (displaySpeed ?? 0) >= DriveFollowCamera.minimumMovingSpeed
        // Both spheres share the same road endpoint or next maneuver. Use
        // its full along-road distance, before capping either forecast.
        if moving, let preview, let displaySpeed {
            secondsAtFix = preview.availableMeters / displaySpeed
        } else {
            secondsAtFix = secondsToEnd
        }
        // Hold the camera still when successive stopped fixes wander within GPS noise.
        if !moving, stopped, locked == (driverPath?.trackedSpeed != nil),
           LocalRouteRefinement.distance(origin, point) < 4 { return false }
        let wasStopped = stopped
        stopped = !moving
        if speed == 0 || now - previousFrame > Self.horizon { previousFrame = now }
        origin = point
        self.target = target
        sampleTime = now - max(0, age)
        coastHorizon = preview?.coastSeconds ?? Self.horizon
        if locked {
            // A tracked path supplies its own direction, even through a bad
            // GPS heading. Never carry the raw tangent across a curve.
            speed = displaySpeed ?? 0
            course = target.heading
        } else if moving, let speed = fix.speed, speed <= 70, fix.accuracy <= 20,
           let course = fix.course, (0..<360).contains(course), age < Self.horizon {
            self.speed = speed
            self.course = course
            if driver.map({ LocalRouteRefinement.distance($0, point) > 60 }) ?? true {
                driver = translated(point, seconds: max(0, age))
            }
        } else {
            speed = 0
            driver = nil
        }
        // The snap is display-only. Guidance, speed learning and check-ins
        // continue to receive the original fix, even during a turn.
        driverPath = nil
        if let preview, let snapped = preview.point(0),
           LocalRouteRefinement.distance(point, snapped) <= min(20, max(12, fix.accuracy)) {
            driverPath = preview
        }
        // Cap each horizon separately. A turn 40 seconds away should leave
        // the nearer sphere at 30 seconds, not halfway to the turn.
        let travel = speed * min(coastHorizon, max(0, age))
        nearMotion.update(preview, travel: travel, stopped: stopped, wasStopped: wasStopped,
                          maxMeters: max(0, displaySpeed ?? 0) * Double(DriveHorizon.thirty.rawValue))
        farMotion.update(preview, travel: travel, stopped: stopped, wasStopped: wasStopped)
        return true
    }

    private func translated(_ point: DrivePoint, seconds: Double) -> DrivePoint {
        guard speed > 0, seconds > 0 else { return point }
        return DriveGeometry.advance(point, heading: course, meters: speed * seconds) ?? point
    }

    /// Carry forward the steady part of the motion and ease only the correction.
    /// This avoids repeatedly slowing to a stop just before each new GPS fix.
    mutating func step(at time: TimeInterval) -> Bool {
        let elapsed = max(0, time - previousFrame)
        let age = max(0, time - sampleTime)
        let travel = min(age, coastHorizon)
        // Count down only while the displayed driver is advancing. A GPS
        // outage must freeze the colors along with the markers.
        secondsToEnd = max(0, secondsAtFix - (speed > 0 ? travel : 0))
        let delta = min(elapsed, max(0, coastHorizon - max(0, previousFrame - sampleTime)))
        previousFrame = time
        var goal = target
        goal.point = translated(goal.point, seconds: travel)
        pose.point = translated(pose.point, seconds: delta)
        // Ease the requested bearing before the pose blend. A new road bearing
        // then accelerates the turn gradually without slowing the marker or zoom.
        let dt = min(0.12, elapsed)
        let turn = DriveFollowCamera.headingDelta(from: turnHeading, to: target.heading)
        if abs(turn) < 0.05 {
            turnHeading = target.heading
        } else {
            let limit = 100 * dt // degrees per second, including abrupt route changes
            let step = turn * (1 - exp(-dt / 0.32))
            turnHeading = DriveFollowCamera.normalizedHeading(turnHeading + min(limit, max(-limit, step)))
        }
        goal.heading = turnHeading
        pose = DriveFollowCamera.blend(pose, toward: goal, elapsed: dt)
        if let driverPath {
            driver = driverPath.point(speed * travel)
        } else if let current = driver {
            driver = age >= Self.horizon ? nil : DriveFollowCamera.interpolate(
                translated(current, seconds: delta), translated(origin, seconds: travel),
                1 - exp(-elapsed / 0.18))
        }
        let nearMoving = nearMotion.step(travel: speed * travel, elapsed: dt)
        let farMoving = farMotion.step(travel: speed * travel, elapsed: dt)
        return (speed > 0 && age < coastHorizon) || nearMoving || farMoving || pose != goal || turnHeading != target.heading
    }
}

/// Only the canvas observes per-frame changes. The HUD, journal grid and route
/// calculations are independent of the refresh rate.
@MainActor
final class DriveMapCamera: ObservableObject {
    @Published var position: MapCameraPosition = .automatic {
        didSet { positionRevision &+= 1 }
    }
    private(set) var positionRevision = 0
    // Publish one change per frame, with the marker and camera in sync.
    private(set) var driver: DrivePoint?
    private(set) var ghost30: DrivePoint?
    private(set) var ghost60: DrivePoint?
    var secondsToEnd: TimeInterval { motion?.secondsToEnd ?? .infinity }
    private var motion: DriveFollowMotion?
    private var link: CADisplayLink?

    private final class Tick: NSObject {
        weak var owner: DriveMapCamera?
        @MainActor @objc func frame(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.frame(link.targetTimestamp)
        }
    }

    func follow(_ target: DriveFollowPose, preview: DriveCameraPreview?, fix: LocationFix, age: TimeInterval, current: MapCamera?) {
        let now = CACurrentMediaTime()
        if motion == nil {
            let start = current.map {
                DriveFollowPose(point: DrivePoint(lat: $0.centerCoordinate.latitude, lon: $0.centerCoordinate.longitude),
                                heading: $0.heading, distance: $0.distance, pitch: $0.pitch)
            } ?? target
            motion = DriveFollowMotion(start: start, now: now)
        }
        guard motion?.update(target: target, preview: preview, fix: fix, age: age, now: now) == true, link == nil else { return }
        let tick = Tick()
        tick.owner = self
        let display = CADisplayLink(target: tick, selector: #selector(Tick.frame(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        display.add(to: .main, forMode: .common)
        link = display
    }

    func stop() {
        link?.invalidate()
        link = nil
        motion = nil
        if driver != nil || ghost30 != nil || ghost60 != nil {
            objectWillChange.send()
            driver = nil
            ghost30 = nil
            ghost60 = nil
        }
    }

    private func frame(_ time: TimeInterval) {
        guard var motion else { return }
        let running = motion.step(at: time)
        self.motion = motion
        let pose = motion.pose
        driver = motion.driver
        ghost30 = motion.ghost30
        ghost60 = motion.ghost60
        position = .camera(MapCamera(centerCoordinate: pose.point.coordinate, distance: pose.distance,
                                     heading: pose.heading, pitch: pose.pitch))
        if !running {
            link?.invalidate()
            link = nil
        }
    }
}
