import CoreGraphics
import CoreLocation
import MapKit
import SwiftUI

/// Gesture handlers need the exact camera, but recording a frame of an animated
/// pan should not invalidate the map or its parent view.
@MainActor
final class CheckInMapViewport {
    var region: MKCoordinateRegion?
    var camera: MapCamera?
    private(set) var zoom = 0.0
    private var pendingAimUpdate = false

    func record(region: MKCoordinateRegion, camera: MapCamera, zoom: Double, privacy: PrivacyMapModel) {
        self.region = region
        self.camera = camera
        self.zoom = zoom
        // Coalesce frames without waiting for a continuously moving map to stop.
        guard !pendingAimUpdate else { return }
        pendingAimUpdate = true
        Task { [weak self, weak privacy] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            pendingAimUpdate = false
            if let region = self.region { privacy?.updateCameraAim(in: region) }
        }
    }
}

/// Keep a margin around the screen so following the car usually reuses the
/// same polygons. Rebuild when the visible region leaves it or zooms far in.
struct CheckInCellWindow {
    let id = UUID()
    let layers: CellLayers
    let region: MKCoordinateRegion
    let cells: [HeatCell]
    let fills: [CheckInCellFill]

    init(region: MKCoordinateRegion, grid: CheckInGrid, layers: CellLayers = .polygons) {
        self.region = region
        self.layers = layers
        guard !layers.isEmpty else {
            cells = []
            fills = []
            return
        }
        cells = grid.cells.filter { cell in
            let dx = abs(cell.west + HeatCell.degrees / 2 - region.center.longitude)
            return min(dx, 360 - dx) <= region.span.longitudeDelta + HeatCell.degrees / 2
                && cell.north >= region.center.latitude - region.span.latitudeDelta
                && cell.south <= region.center.latitude + region.span.latitudeDelta
        }
        fills = layers.contains(.polygons) ? CheckInCellFill.make(from: cells) : []
    }

    func covers(_ visible: MKCoordinateRegion) -> Bool {
        let dx = abs(visible.center.longitude - region.center.longitude)
        let dy = abs(visible.center.latitude - region.center.latitude)
        return min(dx, 360 - dx) + visible.span.longitudeDelta / 2 <= region.span.longitudeDelta
            && dy + visible.span.latitudeDelta / 2 <= region.span.latitudeDelta
            && visible.span.longitudeDelta * 2 >= region.span.longitudeDelta
            && visible.span.latitudeDelta * 2 >= region.span.latitudeDelta
    }

    func contains(_ point: DrivePoint) -> Bool {
        let dx = abs(point.lon - region.center.longitude)
        return min(dx, 360 - dx) <= region.span.longitudeDelta
            && abs(point.lat - region.center.latitude) <= region.span.latitudeDelta
    }
}

/// SwiftUI owns the legend, viewport window and journal selection.
struct CheckInMapCanvas: View {
    @ObservedObject var camera: DriveMapCamera
    let viewport: CheckInMapViewport
    @Binding var follow: Bool
    let grid: CheckInGrid
    var projectedCell: HeatCell?
    @ObservedObject var privacy: PrivacyMapModel
    var navigationRoute: DriveRoute? = nil
    var driveMode = false
    var driveBarTop: CGFloat?
    var location: DrivePoint?
    var accessibilityLabel: String
    var selectCell: (HeatCell) -> Void
    @State private var window: CheckInCellWindow?
    @State private var mapFailed = false
    @State private var level = HeatLevel.cell
    @State private var heat: RegionalHeat?
    @State private var heatFailed = false
    @State private var prepareRegions = false

    private var regionalGridID: UUID? {
        prepareRegions && !driveMode && !grid.points.isEmpty ? grid.id : nil
    }

    private var layer: RegionalHeat.Layer? {
        guard let heat, heat.gridID == grid.id else { return nil }
        return level == .county ? heat.county : heat.state
    }

    private var displayedRoute: DriveRoute? {
        privacy.dragPreviewRoute ?? navigationRoute ?? privacy.activeRoute
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            canvas
            if !driveMode, !grid.cells.isEmpty {
                legend.font(Theme.font(14)).foregroundStyle(Theme.muted)
            }
        }
        .task(id: regionalGridID) {
            guard let id = regionalGridID, heat?.gridID != id else { return }
            heatFailed = false
            do {
                let result = try await RegionalHeatIndex.shared.summarize(gridID: id, points: grid.points)
                if !Task.isCancelled { heat = result }
            } catch {
                if !Task.isCancelled { heatFailed = true }
            }
        }
    }

    @ViewBuilder
    private var legend: some View {
        if level == .cell {
            Text("Tap a cell to clear its check-ins.")
        } else if let layer {
            let title = level == .county ? "County" : "State"
            if layer.maximum == 0 {
                Text("Check-ins outside U.S. boundaries appear as dots.")
            } else if layer.maximum == 1 {
                Text(level == .county ? "1 check-in per visited county" : "1 check-in per visited state")
            } else {
                let capped = layer.maximum == layer.cap
                HStack(spacing: 8) {
                    Text("\(title) check-ins")
                    Text("1")
                    LinearGradient(colors: [MapRGB.regional(0).color, MapRGB.regional(1).color],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(maxWidth: 90).frame(height: 9).clipShape(Capsule())
                    Text("\(layer.maximum)\(capped ? "+" : "")")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title) heat map. Darkest shade at \(layer.maximum)\(capped ? " or more" : "") check-ins.")
            }
        } else {
            Text(heatFailed ? "Regional map unavailable. Zoom in for cells." : "Loading regional map…")
        }
    }

    private var canvas: some View {
        VectorCheckInMap(
            position: camera.position,
            positionRevision: camera.positionRevision,
            location: camera.driver ?? location,
            ghost30: driveMode && follow ? camera.ghost30 : nil,
            ghost60: driveMode && follow ? camera.ghost60 : nil,
            driveBarTop: driveMode && follow ? driveBarTop : nil,
            driveMode: driveMode,
            window: window,
            heat: !driveMode && heat?.gridID == grid.id ? heat : nil,
            cones: privacy.showCameras && privacy.showCameraAim ? privacy.cameraAimCones : [],
            cameras: privacy.showCameras ? privacy.cameras : [],
            route: displayedRoute,
            handles: navigationRoute == nil ? DriveRouteHandle.make(route: privacy.activeRoute, points: privacy.points) : [],
            predictedCell: driveMode ? projectedCell : nil,
            editing: privacy.isDraggingRoute,
            viewport: updateViewport,
            stopFollowing: stopFollowing,
            selectCell: selectCell,
            beginDrag: {
                stopFollowing()
                privacy.beginRouteDrag()
            },
            endDrag: privacy.endRouteDrag,
            previewDrag: { handle, coordinate in
                privacy.previewHandle(leg: handle.leg, pointIndex: handle.pointIndex, to: coordinate)
            },
            commitDrag: { handle, coordinate in
                privacy.moveHandle(leg: handle.leg, pointIndex: handle.pointIndex, to: coordinate)
            },
            removeVia: privacy.removeViaPoint,
            setMapFailed: { mapFailed = $0 }
        )
        .overlay(alignment: .top) {
            if mapFailed {
                Text("Basemap unavailable")
                    .font(Theme.font(13)).padding(8)
                    .background(Theme.surface, in: Capsule())
                    .padding(.top, driveMode ? 100 : 8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !driveMode { MapDataCredit().padding(6) }
        }
        .clipShape(RoundedRectangle(cornerRadius: driveMode ? 0 : 12, style: .continuous))
        .background(Theme.surface)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minHeight: 280)
        .accessibilityLabel(accessibilityLabel)
        .onChange(of: grid.id) { _, _ in rebuildWindow() }
        .onChange(of: driveMode) { _, _ in rebuildWindow() }
        .onChange(of: privacy.showCameras) { _, _ in refreshCameraAim() }
        .onChange(of: privacy.showCameraAim) { _, _ in refreshCameraAim() }
    }

    private func updateViewport(_ region: MKCoordinateRegion, _ pose: MapCamera, _ zoom: Double) {
        viewport.record(region: region, camera: pose, zoom: zoom, privacy: privacy)
        updateWindow(region, zoom: zoom, force: false)
    }

    private func rebuildWindow() {
        if let region = viewport.region {
            updateWindow(region, zoom: viewport.zoom, force: true)
        }
    }

    private func updateWindow(_ region: MKCoordinateRegion, zoom: Double, force: Bool) {
        let next = HeatLevel.level(zoom: zoom, driveMode: driveMode)
        if next != level { level = next }
        // Start the background summary well before the first overlap at zoom 9.
        let preload = !driveMode && zoom <= 11.5
        if preload != prepareRegions { prepareRegions = preload }
        let layers = CellLayers.prepare(zoom: zoom, driveMode: driveMode)
        if force || window?.layers != layers || window?.covers(region) != true {
            window = CheckInCellWindow(region: region, grid: grid, layers: layers)
        }
    }

    private func refreshCameraAim() {
        if let region = viewport.region { privacy.updateCameraAim(in: region) }
    }

    private func selectCell(at coordinate: CLLocationCoordinate2D) {
        guard level == .cell, !driveMode, navigationRoute == nil, !privacy.isDraggingRoute,
              let cell = window?.cells.first(where: {
                  $0.contains(latitude: coordinate.latitude, longitude: coordinate.longitude)
              }) else { return }
        selectCell(cell)
    }

    private func stopFollowing() {
        guard follow else { return }
        camera.stop()
        follow = false
    }
}

struct MapDataCredit: View {
    var body: some View {
        HStack(spacing: 6) {
            Link("© OpenStreetMap", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
            Link("OpenMapTiles", destination: URL(string: "https://openmaptiles.org/")!)
            Link("OpenFreeMap", destination: URL(string: "https://openfreemap.org/")!)
        }
        .font(Theme.font(10, weight: .medium))
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Theme.surface.opacity(0.92), in: Capsule())
    }
}

struct MapRGB {
    let red: Double
    let green: Double
    let blue: Double

    var color: Color { Color(red: red / 255, green: green / 255, blue: blue / 255) }
    var cssColor: String { "rgb(\(Int(red.rounded())),\(Int(green.rounded())),\(Int(blue.rounded())))" }

    static func regional(_ mix: Double) -> Self {
        Self(red: 255 - 75 * mix, green: 196 - 166 * mix, blue: 76 - 18 * mix)
    }
}

struct CheckInCellFill: Identifiable {
    let id = UUID()
    let count: Int
    let polygon: MKPolygon

    static func make(from cells: [HeatCell]) -> [Self] {
        let shades = Dictionary(grouping: cells) { min($0.count, HeatCell.maximumShadeCount) }
        return shades.flatMap { count, cells in
            // Dissolve shared edges in integer grid units. Separate filled
            // components let the renderer cull them and preserve unvisited holes.
            let path = CGMutablePath()
            for cell in cells {
                path.addRect(CGRect(x: CGFloat(cell.id.column), y: CGFloat(cell.id.row), width: 1, height: 1))
            }
            return path.normalized().componentsSeparated().compactMap { component in
                polygon(from: component).map { Self(count: count, polygon: $0) }
            }
        }
    }

    private static func polygon(from component: CGPath) -> MKPolygon? {
        var rings: [[CLLocationCoordinate2D]] = []
        var ring: [CLLocationCoordinate2D] = []
        component.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint, .addLineToPoint:
                let point = element.points[0]
                ring.append(CLLocationCoordinate2D(latitude: Double(point.y) * HeatCell.degrees,
                                                   longitude: Double(point.x) * HeatCell.degrees))
            case .closeSubpath:
                if ring.count >= 3 { rings.append(ring) }
                ring = []
            default: break // Rectangles have no curved segments.
            }
        }
        let contours = rings.map { MKPolygon(coordinates: $0, count: $0.count) }
        // Each component has one exterior enclosing all its other contours.
        func boundsArea(_ polygon: MKPolygon) -> Double {
            let bounds = polygon.boundingMapRect
            return bounds.width * bounds.height
        }
        guard let exterior = contours.indices.max(by: { boundsArea(contours[$0]) < boundsArea(contours[$1]) }) else {
            return nil
        }
        if contours.count == 1 { return contours[0] }
        let holes = contours.enumerated().compactMap { $0.offset == exterior ? nil : $0.element }
        let coordinates = rings[exterior]
        return MKPolygon(coordinates: coordinates, count: coordinates.count, interiorPolygons: holes)
    }
}

struct DriveRouteHandle: Identifiable, Equatable {
    var id: String
    var point: DrivePoint
    var label: String
    var leg: Int?
    var pointIndex: Int?
    var removableIndex: Int?

    static func make(route: DriveRoute?, points: [DrivePoint]) -> [DriveRouteHandle] {
        var handles: [DriveRouteHandle] = []
        for (index, leg) in (route?.legs ?? []).enumerated() where !leg.isEmpty && points.count < 12 {
            handles.append(DriveRouteHandle(
                id: "leg-\(index)", point: leg[leg.count / 2], label: "+", leg: index
            ))
        }
        for (index, point) in points.enumerated() {
            let label = index == 0 ? "A" : index == points.count - 1 ? "B" : "\(index)"
            handles.append(DriveRouteHandle(
                id: "point-\(index)", point: point, label: label, pointIndex: index,
                removableIndex: index > 0 && index < points.count - 1 ? index : nil
            ))
        }
        return handles
    }
}
