import Foundation
import MapKit
import XCTest
@testable import FullyTracked

final class RegionalHeatTests: XCTestCase {
    func testZoomLevelsAndDriveMode() {
        XCTAssertEqual(HeatLevel.level(zoom: 8.51, driveMode: false), .cell)
        XCTAssertEqual(HeatLevel.level(zoom: 8.5, driveMode: false), .county)
        XCTAssertEqual(HeatLevel.level(zoom: 4.51, driveMode: false), .county)
        XCTAssertEqual(HeatLevel.level(zoom: 4.5, driveMode: false), .state)
        XCTAssertEqual(HeatLevel.level(zoom: 3, driveMode: true), .cell)
        XCTAssertEqual(CellLayers.prepare(zoom: 3, driveMode: true), .polygons)
        XCTAssertEqual(CellLayers.prepare(zoom: 14, driveMode: false), .polygons)
        XCTAssertEqual(CellLayers.prepare(zoom: 12, driveMode: false), [.polygons, .centers])
        XCTAssertEqual(CellLayers.prepare(zoom: 8.1, driveMode: false), .centers)
        XCTAssertEqual(CellLayers.prepare(zoom: 7.8, driveMode: false), .centers)
        XCTAssertTrue(CellLayers.prepare(zoom: 6, driveMode: false).isEmpty)
    }

    func testSmallCellMarksKeepIndividualCellsAndOriginalBounds() {
        let first = HeatCell(latitude: 0.0001, longitude: 0.0001)
        let second = HeatCell(latitude: 0.0001, longitude: 0.0008)
        let region = MKCoordinateRegion(center: .init(latitude: 0, longitude: 0),
                                        span: .init(latitudeDelta: 1, longitudeDelta: 1))
        let window = CheckInCellWindow(region: region, grid: CheckInGrid(cells: [first, second]), layers: .centers)
        XCTAssertEqual(window.cells, [first, second])
        XCTAssertFalse(first.contains(latitude: 0.0001, longitude: 0.0008))
        XCTAssertTrue(window.fills.isEmpty)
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
