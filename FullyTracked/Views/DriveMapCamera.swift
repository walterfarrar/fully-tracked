import Combine
import MapKit
import SwiftUI
import QuartzCore

/// Ease distance along the road, so a speed change follows the bend instead
/// of cutting across it. Also ease any residual shift when the path changes.
private struct DriveGhostMotion {
    private var preview: DriveCameraPreview?
    private var meters = 0.0
    private var correction = DrivePoint(lat: 0, lon: 0)
    private(set) var point: DrivePoint?

    mutating func update(_ next: DriveCameraPreview?, origin: DrivePoint, travel: Double, stopped: Bool) {
        if next == nil && !stopped {
            self = DriveGhostMotion()
            return
        }
        preview = next
        guard let point else {
            meters = stopped ? 0 : next?.meters ?? 0
            return
        }
        let start = next?.point(meters + travel) ?? origin
        correction = DrivePoint(lat: point.lat - start.lat, lon: point.lon - start.lon)
    }

    mutating func step(origin: DrivePoint, travel: Double, elapsed: Double) -> Bool {
        guard preview != nil || point != nil else { return false }
        let goal = preview?.meters ?? 0
        let decay = exp(-elapsed / DriveFollowCamera.blendSeconds)
        meters = goal + (meters - goal) * decay
        correction.lat *= decay
        correction.lon *= decay
        let settled = abs(meters - goal) < 0.25 && hypot(correction.lat, correction.lon) < 0.000002
        if settled {
            meters = goal
            correction = DrivePoint(lat: 0, lon: 0)
        }
        guard let preview else {
            point = settled ? nil : DrivePoint(lat: origin.lat + correction.lat, lon: origin.lon + correction.lon)
            return !settled
        }
        point = preview.point(meters + travel).map {
            DrivePoint(lat: $0.lat + correction.lat, lon: $0.lon + correction.lon)
        }
        return !settled
    }
}

/// Display-only motion between GPS readings.
struct DriveFollowMotion {
    static let horizon = 1.25
    private(set) var pose: DriveFollowPose
    private(set) var driver: DrivePoint?
    private var ghostMotion = DriveGhostMotion()
    var ghost: DrivePoint? { ghostMotion.point }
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
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let moving = (fix.speed ?? 0) >= DriveFollowCamera.minimumMovingSpeed
        // Hold the camera still when successive stopped fixes wander within GPS noise.
        if !moving, stopped, LocalRouteRefinement.distance(origin, point) < 4 { return false }
        let wasStopped = stopped
        stopped = !moving
        if speed == 0 || now - previousFrame > Self.horizon { previousFrame = now }
        origin = point
        self.target = target
        sampleTime = now - max(0, age)
        if moving, let speed = fix.speed, speed <= 70, fix.accuracy <= 20,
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
        ghostMotion.update(preview, origin: point, travel: speed * max(0, age), stopped: stopped || wasStopped)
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
        let travel = min(age, Self.horizon)
        let delta = min(elapsed, max(0, Self.horizon - max(0, previousFrame - sampleTime)))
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
        if let current = driver {
            driver = age >= Self.horizon ? nil : DriveFollowCamera.interpolate(
                translated(current, seconds: delta), translated(origin, seconds: travel),
                1 - exp(-elapsed / 0.18))
        }
        let ghostMoving = ghostMotion.step(origin: origin, travel: speed * travel, elapsed: dt)
        return driver != nil || ghostMoving || pose != goal || turnHeading != target.heading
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
    private(set) var ghost: DrivePoint?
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
        if driver != nil || ghost != nil {
            objectWillChange.send()
            driver = nil
            ghost = nil
        }
    }

    private func frame(_ time: TimeInterval) {
        guard var motion else { return }
        let running = motion.step(at: time)
        self.motion = motion
        let pose = motion.pose
        driver = motion.driver
        ghost = motion.ghost
        position = .camera(MapCamera(centerCoordinate: pose.point.coordinate, distance: pose.distance,
                                     heading: pose.heading, pitch: pose.pitch))
        if !running {
            link?.invalidate()
            link = nil
        }
    }
}
