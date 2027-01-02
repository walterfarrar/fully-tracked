import Foundation

/// Save-policy cell. The map draws four quarters of this cell and skips empty ones.
struct LocationGridCell: Equatable, Sendable {
    static let degrees = 0.00125

    let south: Double
    let west: Double

    init(latitude: Double, longitude: Double) {
        south = (latitude / Self.degrees).rounded(.down) * Self.degrees
        west = (longitude / Self.degrees).rounded(.down) * Self.degrees
    }
}

enum LocationCheckInPolicy {
    static let sameCellSaveInterval: TimeInterval = 60 * 60

    static func deadline(anchor: Date?, intervalMinutes: Int) -> Date? {
        anchor?.addingTimeInterval(TimeInterval(max(1, intervalMinutes) * 60))
    }

    /// Checks keep running on the chosen interval. The anchor is the later of the
    /// last check and the last save, so a same-cell skip advances the cadence and
    /// leaving the cell does not start the interval over.
    static func isCheckDue(
        now: Date,
        intervalMinutes: Int,
        lastCheckedAt: Date?,
        lastSavedAt: Date?
    ) -> Bool {
        let anchor = [lastCheckedAt, lastSavedAt].compactMap { $0 }.max()
        guard let due = deadline(anchor: anchor, intervalMinutes: intervalMinutes) else { return true }
        return now >= due
    }

    static func shouldSave(
        cell: LocationGridCell,
        previousCell: LocationGridCell?,
        lastSavedAt: Date?,
        now: Date
    ) -> Bool {
        guard let previousCell, let lastSavedAt else { return true }
        return cell != previousCell || now.timeIntervalSince(lastSavedAt) >= sameCellSaveInterval
    }
}

/// A quiet location stream can leave the ordinary map waiting past the
/// deadline. Space out one-shot requests, including after errors or timeouts.
struct MapCheckInRequest {
    private static let retryInterval: TimeInterval = 30
    private var requestedAt: Date?

    mutating func beginIfDue(now: Date, intervalMinutes: Int, lastCheckedAt: Date?, lastSavedAt: Date?) -> Bool {
        guard now.timeIntervalSince(requestedAt ?? .distantPast) >= Self.retryInterval,
              LocationCheckInPolicy.isCheckDue(now: now, intervalMinutes: intervalMinutes,
                                              lastCheckedAt: lastCheckedAt, lastSavedAt: lastSavedAt) else { return false }
        requestedAt = now
        return true
    }

    func measurement(_ fix: LocationFix?, now: Date) -> LocationFix? {
        guard let requestedAt, now.timeIntervalSince(requestedAt) < Self.retryInterval,
              let fix, fix.isRecordable(now: now),
              fix.timestamp >= requestedAt.addingTimeInterval(-5) else { return nil }
        return fix
    }
}

/// A single real measurement near the upcoming deadline. The nominal drive
/// stream is 1 Hz, so a fix within half a second can be used at the deadline.
/// Otherwise compare the fixes on either side when the next sample arrives.
struct DriveCheckInWindow {
    let deadline: Date
    private(set) var nearest: LocationFix?

    init(deadline: Date) { self.deadline = deadline }

    mutating func consider(_ fixes: [LocationFix], now: Date) {
        for fix in fixes {
            let offset = abs(fix.timestamp.timeIntervalSince(deadline))
            guard offset <= 1.5, fix.timestamp <= now, fix.isRecordable(now: now),
                  fix.accuracy <= 35 else { continue }
            if let nearest {
                let previous = abs(nearest.timestamp.timeIntervalSince(deadline))
                if offset > previous || (offset == previous && fix.accuracy >= nearest.accuracy) { continue }
            }
            nearest = fix
        }
    }

    func measurement(at now: Date, receivedAfterDeadline: Bool) -> LocationFix? {
        guard now >= deadline, now.timeIntervalSince(deadline) <= 3, let nearest,
              receivedAfterDeadline || abs(nearest.timestamp.timeIntervalSince(deadline)) <= 0.5 else { return nil }
        return nearest
    }
}

/// The ring follows the check cadence. Reaching full means a check is due.
/// A same-cell check may still skip the save.
struct CheckInTimerState {
    /// Drive outlines the predicted check-in cell during this final window.
    static let previewWindow: TimeInterval = 60

    let progress: Double
    let remaining: TimeInterval

    func mapCountdown(trackingEnabled: Bool, locationAuthorized: Bool) -> (text: String, accessibility: String) {
        guard trackingEnabled else { return ("Off", "Automatic check-ins off") }
        guard locationAuthorized else { return ("No GPS", "Location access needed") }
        guard remaining > 0 else { return ("GPS…", "Waiting for location") }
        return countdown
    }

    var countdown: (text: String, accessibility: String) {
        let total = Int(ceil(remaining))
        guard total > 0 else { return ("0:00", "Next check-in due") }
        let minutes = total / 60
        let seconds = total % 60
        var parts: [String] = []
        if minutes > 0 { parts.append("\(minutes) \(minutes == 1 ? "minute" : "minutes")") }
        if seconds > 0 { parts.append("\(seconds) \(seconds == 1 ? "second" : "seconds")") }
        return (String(format: "%d:%02d", minutes, seconds), "Next check-in in " + parts.joined(separator: " and "))
    }

    init(anchor: Date?, intervalMinutes: Int, now: Date) {
        let interval = TimeInterval(max(1, intervalMinutes) * 60)
        let deadline = LocationCheckInPolicy.deadline(anchor: anchor, intervalMinutes: intervalMinutes)
        remaining = min(interval, max(0, deadline?.timeIntervalSince(now) ?? 0))
        progress = (interval - remaining) / interval
    }
}
