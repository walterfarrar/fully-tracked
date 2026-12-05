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
