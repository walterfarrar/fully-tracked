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

    /// Same-cell mode waits an hour (or the chosen interval, when that is longer),
    /// measured from the last saved check-in. A same-cell skip does not extend that wait.
    /// Once a reading leaves that cell, the hourly hold ends and the chosen interval
    /// is measured from the last saved check-in instead.
    static func isCheckDue(
        now: Date,
        intervalMinutes: Int,
        lastCheckedAt: Date?,
        lastSavedAt: Date?,
        leftPreviousCell: Bool = false
    ) -> Bool {
        let interval = TimeInterval(max(intervalMinutes, 1) * 60)
        if leftPreviousCell {
            guard let lastSavedAt else { return true }
            return now.timeIntervalSince(lastSavedAt) >= interval
        }
        let sameCellGap = max(interval, sameCellSaveInterval)
        guard let lastSavedAt else {
            guard let lastCheckedAt else { return true }
            return now.timeIntervalSince(lastCheckedAt) >= interval
        }
        return now.timeIntervalSince(lastSavedAt) >= sameCellGap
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

/// The ring measures time since a real saved check-in, including the same-cell
/// hourly hold. Reaching full means due; it does not claim a GPS save occurred.
struct CheckInTimerState {
    let progress: Double
    let remaining: TimeInterval

    init(lastSavedAt: Date?, intervalMinutes: Int, sameCell: Bool, now: Date) {
        let interval = TimeInterval(max(1, intervalMinutes) * 60)
        let duration = sameCell ? max(interval, LocationCheckInPolicy.sameCellSaveInterval) : interval
        let elapsed = lastSavedAt.map { max(0, now.timeIntervalSince($0)) } ?? duration
        progress = min(1, elapsed / duration)
        remaining = max(0, duration - elapsed)
    }
}
