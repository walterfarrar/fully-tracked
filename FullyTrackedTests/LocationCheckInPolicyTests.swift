import Foundation
import MapKit
import XCTest
@testable import FullyTracked

final class LocationCheckInPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let cell = LocationGridCell(latitude: 41.0001, longitude: -87.0001)

    func testSameCellWaitsOneHourFromLastSave() {
        XCTAssertFalse(LocationCheckInPolicy.shouldSave(
            cell: cell, previousCell: cell, lastSavedAt: start, now: start.addingTimeInterval(3599)
        ))
        XCTAssertTrue(LocationCheckInPolicy.shouldSave(
            cell: cell, previousCell: cell, lastSavedAt: start, now: start.addingTimeInterval(3600)
        ))
    }

    func testFirstCheckAndCellChangesSaveBeforeAnHour() {
        XCTAssertTrue(LocationCheckInPolicy.shouldSave(cell: cell, previousCell: nil, lastSavedAt: nil, now: start))
        let other = LocationGridCell(latitude: 41.002, longitude: -87.0001)
        XCTAssertTrue(LocationCheckInPolicy.shouldSave(
            cell: other, previousCell: cell, lastSavedAt: start, now: start.addingTimeInterval(600)
        ))
    }

    func testSmallMovementsWithinCellAreSkippedAndNegativeCoordinatesUseFloor() {
        let nearby = LocationGridCell(latitude: 41.0002, longitude: -87.0002)
        XCTAssertEqual(cell, nearby)
        let eitherSideOfZero = LocationGridCell(latitude: -0.0001, longitude: 0.0001)
        XCTAssertEqual(eitherSideOfZero.south, -LocationGridCell.degrees)
        XCTAssertEqual(eitherSideOfZero.west, 0)
    }

    func testLeavingTheCellDoesNotRestartTheInterval() {
        let interval = 3
        let checked = start.addingTimeInterval(180)
        XCTAssertFalse(LocationCheckInPolicy.isCheckDue(
            now: start.addingTimeInterval(120), intervalMinutes: interval,
            lastCheckedAt: start, lastSavedAt: start
        ))
        XCTAssertTrue(LocationCheckInPolicy.isCheckDue(
            now: checked, intervalMinutes: interval,
            lastCheckedAt: start, lastSavedAt: start
        ))
        XCTAssertFalse(LocationCheckInPolicy.isCheckDue(
            now: checked.addingTimeInterval(30), intervalMinutes: interval,
            lastCheckedAt: checked, lastSavedAt: start
        ))
        XCTAssertTrue(LocationCheckInPolicy.isCheckDue(
            now: checked.addingTimeInterval(180), intervalMinutes: interval,
            lastCheckedAt: checked, lastSavedAt: start
        ))
        let other = LocationGridCell(latitude: 41.002, longitude: -87.0001)
        let due = checked.addingTimeInterval(180)
        XCTAssertTrue(LocationCheckInPolicy.shouldSave(
            cell: other, previousCell: cell, lastSavedAt: start, now: due
        ))
        XCTAssertFalse(LocationCheckInPolicy.shouldSave(
            cell: cell, previousCell: cell, lastSavedAt: start, now: due
        ))
    }

    func testSkippedCheckAdvancesCadenceWithoutPostponingHourlySave() {
        let skippedAt = start.addingTimeInterval(1800)
        XCTAssertFalse(LocationCheckInPolicy.isCheckDue(
            now: skippedAt.addingTimeInterval(1), intervalMinutes: 30,
            lastCheckedAt: skippedAt, lastSavedAt: start
        ))
        let next = start.addingTimeInterval(3600)
        XCTAssertTrue(LocationCheckInPolicy.isCheckDue(
            now: next, intervalMinutes: 30, lastCheckedAt: skippedAt, lastSavedAt: start
        ))
        XCTAssertTrue(LocationCheckInPolicy.shouldSave(cell: cell, previousCell: cell, lastSavedAt: start, now: next))
    }

    func testLongerIntervalsAndRecentManualSavesKeepTheirMinimumGap() {
        XCTAssertFalse(LocationCheckInPolicy.isCheckDue(
            now: start.addingTimeInterval(3600), intervalMinutes: 90,
            lastCheckedAt: start, lastSavedAt: start
        ))
        XCTAssertFalse(LocationCheckInPolicy.isCheckDue(
            now: start.addingTimeInterval(1800), intervalMinutes: 30,
            lastCheckedAt: start, lastSavedAt: start.addingTimeInterval(1700)
        ))
    }

    func testDriveRingShowsMinutesAndSecondsThroughoutCountdown() {
        func timer(_ remaining: Double) -> CheckInTimerState {
            CheckInTimerState(anchor: start, intervalMinutes: 3, now: start.addingTimeInterval(180 - remaining))
        }
        XCTAssertEqual(timer(180).countdown.text, "3:00")
        XCTAssertEqual(timer(125).countdown.text, "2:05")
        XCTAssertEqual(timer(60.2).countdown.text, "1:01")
        XCTAssertEqual(timer(61).countdown.accessibility, "Next check-in in 1 minute and 1 second")
        XCTAssertEqual(timer(60).countdown.text, "1:00")
        XCTAssertEqual(timer(60).countdown.accessibility, "Next check-in in 1 minute")
        XCTAssertEqual(timer(59).countdown.text, "0:59")
        XCTAssertEqual(timer(59).countdown.accessibility, "Next check-in in 59 seconds")
        XCTAssertEqual(timer(0.2).countdown.text, "0:01")
        XCTAssertEqual(timer(0.2).countdown.accessibility, "Next check-in in 1 second")
        XCTAssertEqual(timer(0).countdown.text, "0:00")
        XCTAssertEqual(timer(0).countdown.accessibility, "Next check-in due")
        let longest = CheckInTimerState(anchor: start, intervalMinutes: 10_080, now: start)
        XCTAssertEqual(longest.countdown.text, "10080:00")
    }

    func testDriveRingFollowsTheCheckIntervalWithoutRestartingOnACellChange() {
        let running = CheckInTimerState(anchor: start, intervalMinutes: 3, now: start.addingTimeInterval(60))
        XCTAssertEqual(running.remaining, 120, accuracy: 0.001)
        XCTAssertEqual(running.progress, 60 / 180, accuracy: 0.001)
        let due = CheckInTimerState(anchor: start, intervalMinutes: 3, now: start.addingTimeInterval(180))
        XCTAssertEqual(due.remaining, 0)
        XCTAssertEqual(due.progress, 1)
        let afterCheck = CheckInTimerState(anchor: start.addingTimeInterval(180), intervalMinutes: 3, now: start.addingTimeInterval(180))
        XCTAssertEqual(afterCheck.remaining, 180)
        XCTAssertEqual(afterCheck.progress, 0)
        let first = CheckInTimerState(anchor: nil, intervalMinutes: 3, now: start)
        XCTAssertEqual(first.progress, 1)
        XCTAssertEqual(first.remaining, 0)
    }

    func testMapRequestsOnlyWhenDueAndRetriesWithoutAdvancingTheCheck() {
        var request = MapCheckInRequest()
        let due = start.addingTimeInterval(60)
        func begin(_ offset: Double, checked: Date? = nil) -> Bool {
            request.beginIfDue(now: due.addingTimeInterval(offset), intervalMinutes: 1,
                               lastCheckedAt: checked, lastSavedAt: start)
        }
        func fix(_ offset: Double, accuracy: Double = 5) -> LocationFix {
            LocationFix(latitude: 41, longitude: -87, accuracy: accuracy, altitude: nil,
                        timestamp: due.addingTimeInterval(offset))
        }
        XCTAssertFalse(begin(-1))
        XCTAssertNil(request.measurement(fix(-1), now: due))
        XCTAssertTrue(begin(0))
        XCTAssertNil(request.measurement(fix(-60), now: due))
        XCTAssertNil(request.measurement(fix(0, accuracy: -1), now: due))
        XCTAssertFalse(begin(2))
        XCTAssertFalse(begin(29))
        XCTAssertTrue(begin(30))
        let checked = due.addingTimeInterval(31)
        XCTAssertEqual(request.measurement(fix(31), now: checked)?.timestamp, checked)
        // Even when the same-cell save is skipped, the next check waits a full minute.
        XCTAssertFalse(begin(61, checked: checked))
        XCTAssertTrue(begin(91, checked: checked))
    }

    func testMapRingShowsWaitingAndResumesAfterACheck() {
        let due = CheckInTimerState(anchor: nil, intervalMinutes: 1, now: start)
        XCTAssertEqual(due.mapCountdown(trackingEnabled: true, locationAuthorized: true).text, "GPS…")
        XCTAssertEqual(due.mapCountdown(trackingEnabled: false, locationAuthorized: true).text, "Off")
        XCTAssertEqual(due.mapCountdown(trackingEnabled: true, locationAuthorized: false).text, "No GPS")
        let running = CheckInTimerState(anchor: start, intervalMinutes: 1, now: start)
        XCTAssertEqual(running.mapCountdown(trackingEnabled: true, locationAuthorized: true).text, "1:00")
    }

    func testDriveDeadlineDoesNotFireEarlyOrUseUnreliableFixes() throws {
        let due = try XCTUnwrap(LocationCheckInPolicy.deadline(anchor: start, intervalMinutes: 1))
        func fix(_ offset: Double, accuracy: Double = 5) -> LocationFix {
            LocationFix(latitude: 32, longitude: -86, accuracy: accuracy, altitude: nil,
                        timestamp: due.addingTimeInterval(offset))
        }
        var window = DriveCheckInWindow(deadline: due)
        window.consider([fix(-2), fix(0, accuracy: 100), fix(0.1)], now: due)
        XCTAssertNil(window.measurement(at: due, receivedAfterDeadline: false))
        window.consider([fix(-0.8)], now: due)
        XCTAssertNil(window.measurement(at: due, receivedAfterDeadline: false))
        let nearby = fix(-0.25)
        window.consider([nearby], now: nearby.timestamp)
        XCTAssertNil(window.measurement(at: nearby.timestamp, receivedAfterDeadline: false))
        XCTAssertEqual(window.measurement(at: due, receivedAfterDeadline: false)?.timestamp, nearby.timestamp)
        XCTAssertNil(window.measurement(at: due.addingTimeInterval(4), receivedAfterDeadline: true))
        var next = DriveCheckInWindow(deadline: due)
        let after = fix(0.2)
        next.consider([fix(-0.8), after], now: after.timestamp)
        XCTAssertEqual(next.measurement(at: after.timestamp, receivedAfterDeadline: true)?.timestamp, after.timestamp)
    }

    func testMapWindowKeepsNearbyQuartersAndWrapsAtDateLine() {
        let nearby = HeatCell(latitude: -0.0001, longitude: -179.999)
        let distant = HeatCell(latitude: 1, longitude: 170)
        let grid = CheckInGrid(cells: [nearby, distant])
        var region = MKCoordinateRegion(center: .init(latitude: 0, longitude: 179.999),
                                        span: .init(latitudeDelta: 0.01, longitudeDelta: 0.01))
        let window = CheckInCellWindow(region: region, grid: grid)
        XCTAssertEqual(window.cells, [nearby])
        region.center.longitude = -179.999
        XCTAssertTrue(window.covers(region))
        region.center.latitude = 0.007
        XCTAssertFalse(window.covers(region))
        region.center.latitude = 0
        region.span.latitudeDelta = 0.001
        XCTAssertFalse(window.covers(region))
    }

    @MainActor
    func testCheckInFillsJoinMatchingCellsAndPreserveUnvisitedHoles() throws {
        func cell(_ row: Int, _ column: Int, count: Int = 1) -> HeatCell {
            var cell = HeatCell(latitude: (Double(row) + 0.5) * HeatCell.degrees,
                                longitude: (Double(column) + 0.5) * HeatCell.degrees)
            cell.count = count
            return cell
        }
        let ring = (0..<3).flatMap { row in
            (0..<3).filter { row != 1 || $0 != 1 }.map { cell(row, $0) }
        }
        let fills = CheckInCellFill.make(from: ring + [cell(1, 1, count: 2), cell(3, 3)])
        XCTAssertEqual(fills.count, 3, "A corner-only neighbor and a different shade each get their own fill.")
        let joined = try XCTUnwrap(fills.first { $0.polygon.interiorPolygons?.count == 1 })
        XCTAssertEqual(joined.count, 1)
        XCTAssertEqual(fills.filter { $0.count == 2 }.count, 1)
        XCTAssertEqual(ring[0].east, ring[1].west)
    }

    @MainActor
    func testCellPopupUsesOnlyMatchingCheckInsInMeasurementOrder() {
        func entry(_ offset: Double, latitude: Double = 0.0001) -> JournalEntry {
            let result = JournalEntry(type: .location, occurredAt: start.addingTimeInterval(offset))
            result.latitude = latitude
            result.longitude = -0.0001
            return result
        }
        let first = entry(0)
        let recent = entry(86400)
        first.savedAt = recent.savedAt.addingTimeInterval(60)
        let trip = entry(10)
        trip.source = "trip"
        let tapped = HeatCell(latitude: 0.0001, longitude: -0.0001)
        let matches = tapped.checkIns(in: [first, entry(20, latitude: 0.0008), trip, recent])
        XCTAssertEqual(matches.map(\.id), [recent.id, first.id])
    }

    @MainActor
    func testMapDrawsOccupiedQuartersOfEachSaveCell() {
        XCTAssertEqual(HeatCell.degrees * 2, LocationGridCell.degrees, accuracy: 1e-12)
        let northwest = JournalEntry(type: .location, occurredAt: start)
        northwest.latitude = -0.0001
        northwest.longitude = 41.0001
        let sameQuarter = JournalEntry(type: .location, occurredAt: start)
        sameQuarter.latitude = -0.0002
        sameQuarter.longitude = 41.0002
        let southeast = JournalEntry(type: .location, occurredAt: start)
        southeast.latitude = -0.001
        southeast.longitude = 41.001

        let saveCell = LocationGridCell(latitude: northwest.latitude!, longitude: northwest.longitude!)
        XCTAssertEqual(saveCell, LocationGridCell(latitude: southeast.latitude!, longitude: southeast.longitude!))
        XCTAssertEqual(HeatCell.make(from: [northwest]).count, 1)

        let cells = HeatCell.make(from: [northwest, sameQuarter, southeast])
        XCTAssertEqual(cells.count, 2)
        XCTAssertEqual(Set(cells.map(\.count)), Set([1, 2]))
        for cell in cells {
            XCTAssertGreaterThanOrEqual(cell.south, saveCell.south - 1e-9)
            XCTAssertLessThanOrEqual(cell.north, saveCell.south + LocationGridCell.degrees + 1e-9)
            XCTAssertGreaterThanOrEqual(cell.west, saveCell.west - 1e-9)
            XCTAssertLessThanOrEqual(cell.east, saveCell.west + LocationGridCell.degrees + 1e-9)
            XCTAssertEqual(cell.north - cell.south, HeatCell.degrees, accuracy: 1e-9)
            XCTAssertEqual(cell.east - cell.west, HeatCell.degrees, accuracy: 1e-9)
        }
        XCTAssertNotEqual(cells[0].id, cells[1].id)
        let northwestCell = cells.first { $0.contains(latitude: northwest.latitude!, longitude: northwest.longitude!) }
        let southeastCell = cells.first { $0.contains(latitude: southeast.latitude!, longitude: southeast.longitude!) }
        XCTAssertNotNil(northwestCell)
        let preview = HeatCell(latitude: northwest.latitude!, longitude: northwest.longitude!)
        XCTAssertEqual(northwestCell?.id, preview.id)
        XCTAssertEqual(preview.count, 0)
        XCTAssertNotNil(southeastCell)
        XCTAssertNotEqual(northwestCell?.id, southeastCell?.id)
        XCTAssertTrue(northwestCell?.contains(latitude: sameQuarter.latitude!, longitude: sameQuarter.longitude!) == true)
        XCTAssertFalse(northwestCell?.contains(latitude: southeast.latitude!, longitude: southeast.longitude!) == true)
    }
}
