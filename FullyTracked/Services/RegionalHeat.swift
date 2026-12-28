import Foundation
import JavaScriptCore
import MapKit

enum HeatLevel {
    case cell, county, state

    // Midpoints of the native style's opacity ramps. Use the renderer's zoom
    // so rotating or tilting the map can't switch the legend independently.
    static func level(zoom: Double, driveMode: Bool) -> Self {
        if driveMode || zoom > 8.5 { return .cell }
        return zoom > 4.5 ? .county : .state
    }
}

/// Stage geometry half a zoom step before each style layer becomes visible.
struct CellLayers: OptionSet {
    let rawValue: Int
    static let polygons = Self(rawValue: 1)
    static let centers = Self(rawValue: 2)

    static func prepare(zoom: Double, driveMode: Bool) -> Self {
        if driveMode || zoom > 13 { return .polygons }
        if zoom >= 10.5 { return [.polygons, .centers] }
        return zoom >= 7.5 ? .centers : []
    }
}

struct RegionalHeat {
    struct Part: Identifiable {
        let id: String
        let count: Int
        let mix: Double
        let polygon: MKPolygon
    }

    struct Layer {
        let cap: Int
        let maximum: Int
        let parts: [Part]
    }

    let gridID: UUID
    let county: Layer
    let state: Layer
    let dots: [DrivePoint]
}

/// Index the bundled boundaries once, off the main thread. Only saved coordinates
/// cross into this context, and only visited polygons come back.
actor RegionalHeatIndex {
    static let shared = RegionalHeatIndex()
    private var context: JSContext?

    private struct Result: Decodable {
        struct Shape: Decodable {
            let id: String
            let count: Int
            let mix: Double
            let rings: [[[Double]]]

            func part() -> RegionalHeat.Part {
                func polygon(_ ring: [[Double]], holes: [MKPolygon]? = nil) -> MKPolygon {
                    let coordinates = ring.map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }
                    return MKPolygon(coordinates: coordinates, count: coordinates.count, interiorPolygons: holes)
                }
                let holes = rings.dropFirst().map { polygon($0) }
                return RegionalHeat.Part(id: id, count: count, mix: mix, polygon: polygon(rings[0], holes: holes))
            }
        }

        struct Layer: Decodable {
            let cap: Int
            let maximum: Int
            let parts: [Shape]
            var layer: RegionalHeat.Layer { .init(cap: cap, maximum: maximum, parts: parts.map { $0.part() }) }
        }

        let county: Layer
        let state: Layer
        let dots: [[Double]]
    }

    private func load() throws -> JSContext {
        if let context { return context }
        guard let context = JSContext(),
              let script = Bundle.main.url(forResource: "region-heat", withExtension: "js"),
              let data = Bundle.main.url(forResource: "us-boundaries", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        context.evaluateScript(try String(contentsOf: script, encoding: .utf8))
        let api = context.objectForKeyedSubscript("RegionHeat")
        api?.forProperty("loadJSON")?.call(withArguments: [try String(contentsOf: data, encoding: .utf8), HeatCell.degrees])
        guard context.exception == nil else { throw CocoaError(.fileReadCorruptFile) }
        self.context = context
        return context
    }

    func summarize(gridID: UUID, points: [DrivePoint]) throws -> RegionalHeat {
        let context = try load()
        try Task.checkCancellation()
        context.exception = nil
        let api = context.objectForKeyedSubscript("RegionHeat")
        let coordinates = points.map { [$0.lat, $0.lon] }
        let output = api?.forProperty("summarizeJSON")?.call(withArguments: [coordinates])
        guard context.exception == nil, let text = output?.toString() else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let result = try JSONDecoder().decode(Result.self, from: Data(text.utf8))
        return RegionalHeat(gridID: gridID, county: result.county.layer, state: result.state.layer,
                            dots: result.dots.map { DrivePoint(lat: $0[0], lon: $0[1]) })
    }
}
