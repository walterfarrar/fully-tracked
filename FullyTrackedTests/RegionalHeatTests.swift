import Foundation
import MapKit
import XCTest
@testable import FullyTracked

final class RegionalHeatTests: XCTestCase {
    func testZoomLevelsAndDriveMode() {
        XCTAssertEqual(HeatLevel.level(longitudeSpan: 0.74, driveMode: false), .cell)
        XCTAssertEqual(HeatLevel.level(longitudeSpan: 0.75, driveMode: false), .county)
        XCTAssertEqual(HeatLevel.level(longitudeSpan: 11.99, driveMode: false), .county)
        XCTAssertEqual(HeatLevel.level(longitudeSpan: 12, driveMode: false), .state)
        XCTAssertEqual(HeatLevel.level(longitudeSpan: 30, driveMode: true), .cell)
    }

    func testBundledHeatMapIncludesEverySavedPoint() async throws {
        let id = UUID()
        let points = Array(repeating: DrivePoint(lat: 32.37, lon: -86.3), count: 35)
            + [DrivePoint(lat: 34.73, lon: -86.58), DrivePoint(lat: 51.5, lon: -0.12)]
        let heat = try await RegionalHeatIndex.shared.summarize(gridID: id, points: points)
        XCTAssertEqual(heat.gridID, id)
        XCTAssertEqual(heat.county.cap, 8794)
        XCTAssertEqual(heat.state.cap, 55293)
        XCTAssertEqual(heat.county.maximum, 35)
        XCTAssertEqual(heat.state.maximum, 36)
        let county = try XCTUnwrap(heat.county.parts.first { $0.id == "01101-0" })
        XCTAssertGreaterThan(county.polygon.pointCount, 3)
        XCTAssertEqual(county.count, 35)
        XCTAssertEqual(county.mix, 1)
        let state = try XCTUnwrap(heat.state.parts.first { $0.id == "01-0" })
        XCTAssertEqual(state.count, 36)
        XCTAssertEqual(state.mix, 1)
        XCTAssertEqual(heat.dots, [DrivePoint(lat: 51.5, lon: -0.12)])
    }
}
