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

    /// Checks keep running on the chosen interval. The anchor is the later of the
    /// last check and the last save, so a same-cell skip advances the cadence and
    /// leaving the cell does not start the interval over.
    static func isCheckDue(
        now: Date,
        intervalMinutes: Int,
        lastCheckedAt: Date?,
        lastSavedAt: Date?
    ) -> Bool {
        let interval = TimeInterval(max(intervalMinutes, 1) * 60)
        let anchor = [lastCheckedAt, lastSavedAt].compactMap { $0 }.max()
        guard let anchor else { return true }
        return now.timeIntervalSince(anchor) >= interval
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
        let elapsed = anchor.map { max(0, now.timeIntervalSince($0)) } ?? interval
        progress = min(1, elapsed / interval)
        remaining = max(0, interval - elapsed)
    }
}
