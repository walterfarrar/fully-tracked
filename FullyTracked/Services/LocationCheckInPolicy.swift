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

    var countdown: (text: String, accessibility: String) {
        guard remaining > 0 else { return ("Due", "Next check-in due") }
        if remaining <= 60 {
            let seconds = Int(ceil(remaining))
            return ("\(seconds)s", "Next check-in in \(seconds) \(seconds == 1 ? "second" : "seconds")")
        }
        let minutes = Int(ceil(remaining / 60))
        return ("\(minutes)m", "Next check-in in \(minutes) minutes")
    }

    init(anchor: Date?, intervalMinutes: Int, now: Date) {
        let interval = TimeInterval(max(1, intervalMinutes) * 60)
        let deadline = LocationCheckInPolicy.deadline(anchor: anchor, intervalMinutes: intervalMinutes)
        remaining = min(interval, max(0, deadline?.timeIntervalSince(now) ?? 0))
        progress = (interval - remaining) / interval
    }
}
