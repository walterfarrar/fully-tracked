import AVFoundation
import Combine
import Foundation

/// Speech and camera cues share a session, so finishing one never ducks music
/// indefinitely or interrupts the other prompt.
@MainActor
enum DriveAudioSession {
    private static var owners = Set<String>()
    static func acquire(_ owner: String) throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try audio.setActive(true)
        owners.insert(owner)
    }
    static func release(_ owner: String) {
        guard owners.remove(owner) != nil, owners.isEmpty else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Encounters are estimates from mapped footprints, never confirmation that a
/// camera captured the vehicle. State is in memory and is rearmed after leaving.
struct DriveCameraEncounterDetector {
    enum Kind: Equatable { case approaching, exposure }
    struct Event {
        var kind: Kind
        var camera: MappedCamera
    }
    private struct Encounter {
        var warned = false
        var entered = false
        var camera: MappedCamera
        var zone: CameraAvoidanceZone

        init(camera: MappedCamera) {
            self.camera = camera
            zone = CameraAvoidanceZone(camera: camera)
        }
    }
    private var encounters: [String: Encounter] = [:]
    private var previous: LocationFix?

    static func warningDistance(speed: Double?) -> Double { min(500, max(180, (speed ?? 0) * 15)) }

    mutating func update(_ fix: LocationFix, cameras: [MappedCamera], pathAhead: [DrivePoint] = [], now: Date) -> [Event] {
        guard fix.isRecordable(now: now), fix.accuracy <= 35,
              now.timeIntervalSince(fix.timestamp) >= -2, now.timeIntervalSince(fix.timestamp) <= 10 else {
            previous = nil; return []
        }
        guard fix.timestamp > (previous?.timestamp ?? .distantPast) else { return [] }
        defer { previous = fix }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let lookAhead = Self.warningDistance(speed: fix.speed)
        let followsPath = pathAhead.count >= 2 && pathAhead.first.map {
            LocalRouteRefinement.distance(point, $0) <= max(35, fix.accuracy * 1.5)
        } == true
        let projected: DrivePoint? = fix.course.flatMap { course in
            guard course.isFinite, course >= 0, course < 360, (fix.speed ?? 0) >= 2 else { return nil }
            let radians = course * .pi / 180
            return DrivePoint(lat: point.lat + cos(radians) * lookAhead / 111_320,
                lon: point.lon + sin(radians) * lookAhead / (111_320 * max(0.05, cos(point.lat * .pi / 180))))
        }
        var events: [Event] = []
        var nearbyIDs = Set<String>()
        // Check a crossing between samples only for plausible motion.
        var start = point
        if let previous, fix.timestamp.timeIntervalSince(previous.timestamp) <= 5 {
            let prior = DrivePoint(lat: previous.latitude, lon: previous.longitude)
            if LocalRouteRefinement.distance(prior, point) <= max(50, (fix.speed ?? 0) * 6) {
                start = prior
            }
        }
        for camera in cameras {
            let distance = LocalRouteRefinement.distance(point, camera.point)
            guard distance <= 1000 else { continue }
            nearbyIDs.insert(camera.id)
            var state = encounters[camera.id] ?? Encounter(camera: camera)
            if state.entered { continue }
            // Direction details can arrive after the initial camera index.
            if state.camera != camera {
                state.camera = camera
                state.zone = CameraAvoidanceZone(camera: camera)
            }
            let zone = state.zone
            if zone.intersects(start, point) {
                state.entered = true; state.warned = true
                events.append(Event(kind: .exposure, camera: camera))
            } else if !state.warned, (fix.speed ?? 0) >= 2, distance <= lookAhead + CameraAvoidanceZone.radius {
                let approaching = followsPath
                    ? zip(pathAhead, pathAhead.dropFirst()).contains { zone.intersects($0.0, $0.1) }
                    : projected.map { zone.intersects(point, $0) } ?? false
                if approaching {
                    state.warned = true
                    events.append(Event(kind: .approaching, camera: camera))
                }
            }
            encounters[camera.id] = state
        }
        encounters = encounters.filter { nearbyIDs.contains($0.key) }
        return events
    }
}

@MainActor
final class DriveCameraAlerts: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var message = ""
    private var detector = DriveCameraEncounterDetector()
    private var player: AVAudioPlayer?
    private var clearTask: Task<Void, Never>?

    func update(_ fix: LocationFix, cameras: [MappedCamera], pathAhead: [DrivePoint] = [], soundEnabled: Bool, now: Date = Date()) {
        let events = detector.update(fix, cameras: cameras, pathAhead: pathAhead, now: now)
        // Exposure takes priority when multiple mapped cameras are encountered.
        guard let event = events.first(where: { $0.kind == .exposure }) ?? events.first else { return }
        message = event.kind == .exposure ? "In mapped \(event.camera.brand) camera zone" : "\(event.camera.brand) camera ahead"
        if soundEnabled { play(event.kind) }
        clearTask?.cancel()
        clearTask = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            message = ""
        }
    }

    func mute() { player?.stop(); player = nil; DriveAudioSession.release("cameras") }

    func suspend() {
        mute(); clearTask?.cancel(); message = ""
    }

    func stop() { suspend(); detector = DriveCameraEncounterDetector() }

    private func play(_ kind: DriveCameraEncounterDetector.Kind) {
        let name = kind == .approaching ? "camera-approaching" : "camera-shutter"
        guard let url = Bundle.main.url(forResource: name, withExtension: "wav") else { return }
        do {
            try DriveAudioSession.acquire("cameras")
            player = try AVAudioPlayer(contentsOf: url)
            player?.delegate = self
            if player?.play() != true { mute(); message += " · Sound unavailable" }
        } catch { mute(); message += " · Sound unavailable" }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.player?.isPlaying != true { self.mute() }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.mute() }
    }
}
