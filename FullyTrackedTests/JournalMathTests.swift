import Foundation
import XCTest
@testable import FullyTracked

@MainActor
final class JournalMathTests: XCTestCase {
    func testChartRangeAndDailyGroupsAcrossDaylightSavingChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12)))
        let day = calendar.startOfDay(for: now)
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: day))
        let end = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
        let drinks = [start.addingTimeInterval(-1), start, day, now, end].map { time in
            let entry = JournalEntry(type: .hydration, occurredAt: time)
            entry.amountMl = 100
            entry.drinkName = "Coffee"
            return entry
        }
        let series = JournalMath.series(drinks, metric: .hydration, dayCount: 7, now: now, calendar: calendar)
        XCTAssertEqual(series.points.map(\.value), [100, 0, 0, 0, 0, 0, 200])
        let coffee = JournalMath.series(drinks, metric: .coffee, dayCount: 7, now: now, calendar: calendar)
        XCTAssertEqual(coffee.points.map(\.value), [100, 200])
        XCTAssertTrue(JournalMath.series(drinks, metric: .meals, dayCount: 7, now: now, calendar: calendar).empty)
    }

    func testDailyStepsPreferNewestHealthSaveAndSearchSortsMatches() {
        let now = Date()
        let entries = [2, 1, 3].map { index in
            let entry = JournalEntry(type: .steps, occurredAt: now)
            entry.savedAt = now.addingTimeInterval(Double(index))
            entry.source = index == 3 ? "manual" : "apple-health"
            entry.stepCount = index * 100
            return entry
        }
        let series = JournalMath.series(entries, metric: .steps, dayCount: 30, now: now)
        XCTAssertEqual(series.points.map(\.value), [200])
        XCTAssertEqual(JournalMath.search(entries, query: "APPLE-HEALTH").map(\.id), [entries[0].id, entries[1].id])
    }
}
