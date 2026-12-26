import CoreLocation
import MapKit
import SwiftUI

/// Gesture handlers need the exact camera, but recording a frame of an animated
/// pan should not invalidate the map or its parent view.
@MainActor
final class CheckInMapViewport {
    var region: MKCoordinateRegion?
    var camera: MapCamera?
    private var pendingAimUpdate = false

    func record(_ frame: MapCameraUpdateContext, privacy: PrivacyMapModel) {
        region = frame.region
        camera = frame.camera
        // Coalesce frames without waiting for a continuously moving map to stop.
        guard !pendingAimUpdate else { return }
        pendingAimUpdate = true
        Task { [weak self, weak privacy] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            pendingAimUpdate = false
            if let region { privacy?.updateCameraAim(in: region) }
        }
    }
}

/// Keep a margin around the screen so following the car usually reuses the
/// same polygons. Rebuild when the visible region leaves it or zooms far in.
struct CheckInCellWindow {
    let region: MKCoordinateRegion
    let cells: [HeatCell]

    init(region: MKCoordinateRegion, grid: CheckInGrid?) {
        self.region = region
        guard let grid else { cells = []; return }
        cells = grid.cells.filter { cell in
            let dx = abs(cell.west + HeatCell.degrees / 2 - region.center.longitude)
            return min(dx, 360 - dx) <= region.span.longitudeDelta + HeatCell.degrees / 2
                && cell.north >= region.center.latitude - region.span.latitudeDelta
                && cell.south <= region.center.latitude + region.span.latitudeDelta
        }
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

/// Keep each overlay in its own MapContent expression so Swift can type-check
/// the map without also inferring the screen's controls and sheet content.
struct CheckInMapCanvas: View {
    @ObservedObject var camera: DriveMapCamera
    let viewport: CheckInMapViewport
    @Binding var follow: Bool
    let grid: CheckInGrid
    var projectedCell: HeatCell?
    @ObservedObject var privacy: PrivacyMapModel
    var navigationRoute: DriveRoute? = nil
    var driveMode = false
    var accessibilityLabel: String
    var selectCell: (HeatCell) -> Void
    @State private var window: CheckInCellWindow?
    @State private var routeLine: MKPolyline?
    @State private var level = HeatLevel.cell
    @State private var heat: RegionalHeat?
    @State private var heatFailed = false

    private var regionalGridID: UUID? {
        level == .cell || grid.points.isEmpty ? nil : grid.id
    }

    private var layer: RegionalHeat.Layer? {
        guard let heat, heat.gridID == regionalGridID else { return nil }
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
            HStack(spacing: 8) {
                Text("\(title) check-ins")
                Text("1")
                LinearGradient(colors: [regionalColor(0), regionalColor(1)], startPoint: .leading, endPoint: .trailing)
                    .frame(maxWidth: 90).frame(height: 9).clipShape(Capsule())
                Text("\(layer.cap)+")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title) heat map. Darkest shade at \(layer.cap) or more check-ins.")
        } else {
            Text(heatFailed ? "Regional map unavailable. Zoom in for cells." : "Loading regional map…")
        }
    }

    private var canvas: some View {
        MapReader { proxy in
            mapCanvas(proxy: proxy)
        }
        .clipShape(RoundedRectangle(cornerRadius: driveMode ? 0 : 12, style: .continuous))
        .background(Theme.surface)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minHeight: 280)
        .accessibilityLabel(accessibilityLabel)
        .onChange(of: displayedRoute?.id, initial: true) { _, _ in
            // GPS, speed and ETA updates don't change the route geometry.
            routeLine = displayedRoute.map { route in
                let coordinates = route.shape.map(\.coordinate)
                return MKPolyline(coordinates: coordinates, count: coordinates.count)
            }
        }
    }

    private func mapCanvas(proxy: MapProxy) -> some View {
        Map(position: $camera.position, interactionModes: privacy.isDraggingRoute ? [] : .all) {
            if driveMode, follow, let driver = camera.driver {
                Annotation("Current position", coordinate: driver.coordinate) {
                    Circle().fill(.blue).frame(width: 17, height: 17)
                        .overlay(Circle().stroke(.white, lineWidth: 3)).shadow(radius: 2)
                }
                .annotationTitles(.hidden)
            } else {
                UserAnnotation()
            }
            if level == .cell {
                CheckInCellContent(cells: window?.cells ?? [])
            } else if let layer {
                RegionalHeatContent(layer: layer, dots: heat?.dots ?? [])
            }
            if privacy.showCameras {
                if privacy.showCameraAim { CameraAimContent(cones: privacy.cameraAimCones) }
                if let window {
                    CameraMarkerContent(cameras: privacy.cameras.filter { window.contains($0.point) })
                }
            }
            DriveRouteContent(route: navigationRoute ?? privacy.activeRoute, line: routeLine, points: navigationRoute == nil ? privacy.points : [],
                begin: beginRouteDrag, end: privacy.endRouteDrag,
                remove: privacy.removeViaPoint, previewMove: { handle, translation in
                    guard let coordinate = coordinate(handle, by: translation, proxy: proxy) else { return }
                    privacy.previewHandle(leg: handle.leg, pointIndex: handle.pointIndex, to: coordinate)
                }) { handle, translation in
                    move(handle, by: translation, proxy: proxy)
                }
            if driveMode, let projectedCell {
                MapPolygon(coordinates: projectedCell.coordinates)
                    .foregroundStyle(.clear)
                    .stroke(.orange, lineWidth: 4)
            }
        }
        .coordinateSpace(name: "privacyRouteMap")
        .mapStyle(.standard(elevation: .realistic))
        .onMapCameraChange(frequency: .continuous) {
            viewport.record($0, privacy: privacy)
            let next = HeatLevel.level(longitudeSpan: $0.region.span.longitudeDelta, driveMode: driveMode)
            if level != next || window?.covers($0.region) != true {
                level = next
                window = CheckInCellWindow(region: $0.region, grid: next == .cell ? grid : nil)
            }
        }
        .onChange(of: camera.position.positionedByUser) { _, byUser in
            if byUser { camera.stop(); follow = false }
        }
        .onChange(of: grid.id) { _, _ in
            if level == .cell, let region = viewport.region {
                window = CheckInCellWindow(region: region, grid: grid)
            }
        }
        .onChange(of: privacy.showCameras) { _, _ in refreshCameraAim() }
        .onChange(of: privacy.showCameraAim) { _, _ in refreshCameraAim() }
        // MapPolygon is MapContent, not a View: recognize taps on the Map and
        // resolve the occupied cell from the geographic coordinate instead.
        .simultaneousGesture(
            SpatialTapGesture(coordinateSpace: .named("privacyRouteMap"))
                .onEnded { selectCell(at: $0.location, proxy: proxy) }
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onChanged { _ in stopFollowing() }
        )
    }

    private func refreshCameraAim() {
        if let region = viewport.region { privacy.updateCameraAim(in: region) }
    }

    private func selectCell(at position: CGPoint, proxy: MapProxy) {
        guard level == .cell, !driveMode, navigationRoute == nil, !privacy.isDraggingRoute,
              let coordinate = proxy.convert(position, from: .named("privacyRouteMap")),
              let cell = window?.cells.first(where: {
                  $0.contains(latitude: coordinate.latitude, longitude: coordinate.longitude)
              }) else { return }
        selectCell(cell)
    }

    private func beginRouteDrag() {
        camera.stop()
        follow = false
        if let latestCamera = viewport.camera { camera.position = .camera(latestCamera) }
        privacy.beginRouteDrag()
    }

    private func coordinate(_ handle: DriveRouteHandle, by translation: CGPoint, proxy: MapProxy) -> CLLocationCoordinate2D? {
        guard let origin = proxy.convert(handle.point.coordinate, to: .named("privacyRouteMap")) else { return nil }
        return proxy.convert(CGPoint(x: origin.x + translation.x, y: origin.y + translation.y), from: .named("privacyRouteMap"))
    }

    private func move(_ handle: DriveRouteHandle, by translation: CGPoint, proxy: MapProxy) {
        guard let coordinate = coordinate(handle, by: translation, proxy: proxy) else { return }
        follow = false
        privacy.moveHandle(leg: handle.leg, pointIndex: handle.pointIndex, to: coordinate)
    }

    private func stopFollowing() {
        guard !privacy.isDraggingRoute, follow, let latestRegion = viewport.region else { return }
        camera.stop()
        follow = false
        if let latestCamera = viewport.camera { camera.position = .camera(latestCamera) }
        else { camera.position = .region(latestRegion) }
    }
}

private struct CameraAimContent: MapContent {
    var cones: [CameraAimCone]

    var body: some MapContent {
        ForEach(cones) { cone in
            MapPolygon(coordinates: cone.coordinates)
                .foregroundStyle(.orange.opacity(0.25))
                .stroke(.orange.opacity(0.65), lineWidth: 1)
        }
    }
}

private func regionalColor(_ mix: Double) -> Color {
    Color(red: (255 - 75 * mix) / 255, green: (196 - 166 * mix) / 255, blue: (76 - 18 * mix) / 255)
}

private struct RegionalHeatContent: MapContent {
    let layer: RegionalHeat.Layer
    let dots: [DrivePoint]

    @MapContentBuilder
    var body: some MapContent {
        ForEach(layer.parts) { part in
            MapPolygon(part.polygon)
                .foregroundStyle(regionalColor(part.mix).opacity(0.65))
                .stroke(regionalColor(1).opacity(0.8), lineWidth: 0.8)
        }
        ForEach(dots, id: \.self) { point in
            Annotation("Check-in", coordinate: point.coordinate) {
                Circle().fill(regionalColor(0)).frame(width: 6, height: 6)
                    .overlay(Circle().stroke(regionalColor(1), lineWidth: 1))
            }
            .annotationTitles(.hidden)
        }
    }
}

private struct CheckInCellContent: MapContent {
    var cells: [HeatCell]

    var body: some MapContent {
        ForEach(cells) { cell in
            MapPolygon(coordinates: cell.coordinates)
                .foregroundStyle(cell.color.opacity(cell.opacity))
        }
    }
}

private struct CameraMarkerContent: MapContent {
    var cameras: [MappedCamera]

    var body: some MapContent {
        ForEach(cameras) { camera in
            Annotation(camera.brand, coordinate: camera.point.coordinate) {
                CameraMapSymbol(camera: camera)
            }
        }
    }
}

private struct CameraMapSymbol: View {
    var camera: MappedCamera

    var body: some View {
        Image(systemName: "camera.fill")
            .font(.system(size: 12))
            .foregroundStyle(.white)
            .padding(6)
            .background(.orange, in: Circle())
            .accessibilityLabel("\(camera.brand) camera. \(camera.operatorName)")
    }
}

private struct DriveRouteContent: MapContent {
    var route: DriveRoute?
    var line: MKPolyline?
    var points: [DrivePoint]
    var begin: () -> Void
    var end: () -> Void
    var remove: (Int) -> Void
    var previewMove: (DriveRouteHandle, CGPoint) -> Void
    var move: (DriveRouteHandle, CGPoint) -> Void

    @MapContentBuilder
    var body: some MapContent {
        if let line {
            MapPolyline(line)
                .stroke(.blue, lineWidth: 5)
        }
        if !points.isEmpty {
            DriveRouteHandleContent(handles: DriveRouteHandle.make(route: route, points: points), begin: begin, end: end, remove: remove, previewMove: previewMove, move: move)
        }
    }
}

private struct DriveRouteHandleContent: MapContent {
    var handles: [DriveRouteHandle]
    var begin: () -> Void
    var end: () -> Void
    var remove: (Int) -> Void
    var previewMove: (DriveRouteHandle, CGPoint) -> Void
    var move: (DriveRouteHandle, CGPoint) -> Void

    var body: some MapContent {
        ForEach(handles) { handle in
            Annotation(handle.title, coordinate: handle.point.coordinate, anchor: .center) {
                RouteDragHandle(label: handle.label, begin: begin, end: end, preview: { previewMove(handle, $0) },
                    remove: handle.removableIndex.map { index in { remove(index) } }) { move(handle, $0) }
            }
        }
    }
}

private struct DriveRouteHandle: Identifiable {
    var id: String
    var point: DrivePoint
    var label: String
    var leg: Int?
    var pointIndex: Int?
    var removableIndex: Int?
    var title: String { leg == nil ? "Route point" : "Change route" }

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
