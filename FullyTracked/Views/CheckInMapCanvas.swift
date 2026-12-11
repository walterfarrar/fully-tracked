import CoreLocation
import MapKit
import SwiftUI

/// Keep each overlay in its own MapContent expression so Swift can type-check
/// the map without also inferring the screen's controls and sheet content.
struct CheckInMapCanvas: View {
    @Binding var camera: MapCameraPosition
    @Binding var latestRegion: MKCoordinateRegion?
    @Binding var follow: Bool
    var cells: [HeatCell]
    @ObservedObject var privacy: PrivacyMapModel
    var navigationRoute: DriveRoute? = nil
    var driveMode = false
    var accessibilityLabel: String
    var selectCell: (HeatCell) -> Void
    @State private var latestCamera: MapCamera?

    var body: some View {
        MapReader { proxy in
            mapCanvas(proxy: proxy)
        }
        .clipShape(RoundedRectangle(cornerRadius: driveMode ? 0 : 12, style: .continuous))
        .background(Theme.surface)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minHeight: 280)
        .accessibilityLabel(accessibilityLabel)
    }

    private func mapCanvas(proxy: MapProxy) -> some View {
        Map(position: $camera, interactionModes: privacy.isDraggingRoute ? [] : .all) {
            UserAnnotation()
            CheckInCellContent(cells: cells)
            if privacy.showCameras {
                CameraAimContent(cones: privacy.cameraAimCones)
                CameraMarkerContent(cameras: privacy.cameras)
            }
            DriveRouteContent(route: navigationRoute ?? privacy.activeRoute, preview: privacy.dragPreviewRoute, points: navigationRoute == nil ? privacy.points : [],
                begin: beginRouteDrag, end: privacy.endRouteDrag,
                remove: privacy.removeViaPoint, previewMove: { handle, translation in
                    guard let coordinate = coordinate(handle, by: translation, proxy: proxy) else { return }
                    privacy.previewHandle(leg: handle.leg, pointIndex: handle.pointIndex, to: coordinate)
                }) { handle, translation in
                    move(handle, by: translation, proxy: proxy)
                }
        }
        .coordinateSpace(name: "privacyRouteMap")
        .mapStyle(.standard(elevation: .realistic))
        .onMapCameraChange(frequency: .continuous) {
            latestRegion = $0.region
            latestCamera = $0.camera
            privacy.updateCameraAim(in: $0.region)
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
        if let latestRegion { privacy.updateCameraAim(in: latestRegion) }
    }

    private func selectCell(at position: CGPoint, proxy: MapProxy) {
        guard !driveMode, navigationRoute == nil, !privacy.isDraggingRoute,
              let coordinate = proxy.convert(position, from: .named("privacyRouteMap")),
              let cell = cells.first(where: {
                  $0.contains(latitude: coordinate.latitude, longitude: coordinate.longitude)
              }) else { return }
        selectCell(cell)
    }

    private func beginRouteDrag() {
        follow = false
        if let latestCamera { camera = .camera(latestCamera) }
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
        guard !privacy.isDraggingRoute, follow, let latestRegion else { return }
        follow = false
        if let latestCamera { camera = .camera(latestCamera) }
        else { camera = .region(latestRegion) }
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
    var preview: DriveRoute?
    var points: [DrivePoint]
    var begin: () -> Void
    var end: () -> Void
    var remove: (Int) -> Void
    var previewMove: (DriveRouteHandle, CGPoint) -> Void
    var move: (DriveRouteHandle, CGPoint) -> Void

    @MapContentBuilder
    var body: some MapContent {
        if let displayed = preview ?? route {
            MapPolyline(coordinates: displayed.shape.map(\.coordinate))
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
