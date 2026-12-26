import Combine
import MapKit
import SwiftUI
import QuartzCore

/// Display-only motion between GPS readings. The route and 60-second point
/// are evaluated per sample, never in the frame loop.
struct DriveFollowMotion {
    static let horizon = 1.25
    private(set) var pose: DriveFollowPose
    private(set) var driver: DrivePoint?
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
    mutating func update(target: DriveFollowPose, fix: LocationFix, age: TimeInterval, now: TimeInterval) -> Bool {
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let moving = (fix.speed ?? 0) >= 2
        // Hold the camera still when successive stopped fixes wander within GPS noise.
        if !moving, stopped, LocalRouteRefinement.distance(origin, point) < 4 { return false }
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
        return driver != nil || pose != goal || turnHeading != target.heading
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
    private var motion: DriveFollowMotion?
    private var link: CADisplayLink?

    private final class Tick: NSObject {
        weak var owner: DriveMapCamera?
        @MainActor @objc func frame(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.frame(link.targetTimestamp)
        }
    }

    func follow(_ target: DriveFollowPose, fix: LocationFix, age: TimeInterval, current: MapCamera?) {
        let now = CACurrentMediaTime()
        if motion == nil {
            let start = current.map {
                DriveFollowPose(point: DrivePoint(lat: $0.centerCoordinate.latitude, lon: $0.centerCoordinate.longitude),
                                heading: $0.heading, distance: $0.distance, pitch: $0.pitch)
            } ?? target
            motion = DriveFollowMotion(start: start, now: now)
        }
        guard motion?.update(target: target, fix: fix, age: age, now: now) == true, link == nil else { return }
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
        if driver != nil { objectWillChange.send(); driver = nil }
    }

    private func frame(_ time: TimeInterval) {
        guard var motion else { return }
        let running = motion.step(at: time)
        self.motion = motion
        let pose = motion.pose
        driver = motion.driver
        position = .camera(MapCamera(centerCoordinate: pose.point.coordinate, distance: pose.distance,
                                     heading: pose.heading, pitch: pose.pitch))
        if !running {
            link?.invalidate()
            link = nil
        }
    }
}
