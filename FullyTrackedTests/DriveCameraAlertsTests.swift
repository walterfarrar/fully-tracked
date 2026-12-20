import AVFoundation
import XCTest
@testable import FullyTracked

final class DriveCameraAlertsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func fix(east: Double, north: Double = 0, after: Double = 0,
                     course: Double = 90, accuracy: Double = 5) -> LocationFix {
        var fix = LocationFix(latitude: north / 111_320, longitude: east / 111_320,
            accuracy: accuracy, altitude: nil, timestamp: now.addingTimeInterval(after))
        fix.speed = 15; fix.course = course
        return fix
    }
    private func camera(directions: [Double] = []) -> MappedCamera {
        MappedCamera(id: "flock", point: DrivePoint(lat: 0, lon: 0), brand: "Flock", operatorName: "", directions: directions)
    }

    func testApproachThenExposureSoundIsEmittedOncePerPass() {
        var detector = DriveCameraEncounterDetector()
        let cameras = [camera()]
        XCTAssertEqual(detector.update(fix(east: -220), cameras: cameras, now: now).first?.kind, .approaching)
        XCTAssertTrue(detector.update(fix(east: -180, after: 3), cameras: cameras, now: now.addingTimeInterval(3)).isEmpty)
        XCTAssertEqual(detector.update(fix(east: -70, after: 10), cameras: cameras, now: now.addingTimeInterval(10)).first?.kind, .exposure)
        XCTAssertTrue(detector.update(fix(east: -60, after: 11), cameras: cameras, now: now.addingTimeInterval(11)).isEmpty)
        // A later pass rearms after the car has left the area.
        _ = detector.update(fix(east: -1100, after: 100), cameras: cameras, now: now.addingTimeInterval(100))
        XCTAssertEqual(detector.update(fix(east: -220, after: 200), cameras: cameras, now: now.addingTimeInterval(200)).first?.kind, .approaching)
    }

    func testCameraBehindCarAndOutsideAimDoNotWarn() {
        var detector = DriveCameraEncounterDetector()
        XCTAssertTrue(detector.update(fix(east: 200), cameras: [camera()], now: now).isEmpty)
        // The car passes 40 m south of a north-facing camera, outside its cone.
        XCTAssertTrue(detector.update(fix(east: -150, north: -40, after: 30), cameras: [camera(directions: [0])], now: now.addingTimeInterval(30)).isEmpty)
    }

    func testCrossingBetweenFixesStillEmitsExposure() {
        var detector = DriveCameraEncounterDetector()
        let cameras = [camera(directions: [0])]
        _ = detector.update(fix(east: -40, north: 40), cameras: cameras, now: now)
        let events = detector.update(fix(east: 40, north: 40, after: 5), cameras: cameras, now: now.addingTimeInterval(5))
        XCTAssertEqual(events.first?.kind, .exposure)
    }

    func testNewCameraDirectionsReplaceCachedFootprintWithoutRepeatingWarning() {
        var detector = DriveCameraEncounterDetector()
        let approach = fix(east: -150, north: -40)
        XCTAssertEqual(detector.update(approach, cameras: [camera()], now: now).first?.kind, .approaching)
        let behind = fix(east: -10, north: -40, after: 10)
        XCTAssertTrue(detector.update(behind, cameras: [camera(directions: [0])], now: now.addingTimeInterval(10)).isEmpty)
        let inside = fix(east: 0, north: -40, after: 11)
        let event = detector.update(inside, cameras: [camera(directions: [180])], now: now.addingTimeInterval(11))
        XCTAssertEqual(event.first?.kind, .exposure)
    }

    func testNavigationWarnsAboutCameraAfterAnUpcomingTurn() {
        var detector = DriveCameraEncounterDetector()
        var mapped = camera()
        mapped.point.lat = 100 / 111_320
        let path = [DrivePoint(lat: 0, lon: -150 / 111_320), DrivePoint(lat: 0, lon: 0), DrivePoint(lat: 75 / 111_320, lon: 0)]
        XCTAssertEqual(detector.update(fix(east: -150), cameras: [mapped], pathAhead: path, now: now).first?.kind, .approaching)
    }

    func testWeakStaleAndDuplicateGPSCannotInventEncounters() {
        var detector = DriveCameraEncounterDetector()
        let cameras = [camera()]
        XCTAssertTrue(detector.update(fix(east: 0, accuracy: 100), cameras: cameras, now: now).isEmpty)
        XCTAssertTrue(detector.update(fix(east: 0), cameras: cameras, now: now.addingTimeInterval(20)).isEmpty)
        XCTAssertEqual(detector.update(fix(east: 0, after: 21), cameras: cameras, now: now.addingTimeInterval(21)).first?.kind, .exposure)
        XCTAssertTrue(detector.update(fix(east: 0, after: 21), cameras: cameras, now: now.addingTimeInterval(21)).isEmpty)
    }

    func testBothBundledSoundCuesArePlayableAndDistinct() throws {
        let bundle = Bundle(for: LocationTracker.self)
        let warning = try XCTUnwrap(bundle.url(forResource: "camera-approaching", withExtension: "wav"))
        let shutter = try XCTUnwrap(bundle.url(forResource: "camera-shutter", withExtension: "wav"))
        XCTAssertNotEqual(try Data(contentsOf: warning), try Data(contentsOf: shutter))
        for url in [warning, shutter] {
            let player = try AVAudioPlayer(contentsOf: url)
            XCTAssertTrue(player.prepareToPlay())
            XCTAssertGreaterThan(player.duration, 0.1)
            XCTAssertLessThan(player.duration, 1)
        }
    }
}
