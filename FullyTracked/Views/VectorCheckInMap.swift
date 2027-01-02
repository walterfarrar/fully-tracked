import CoreLocation
import MapKit
import MapLibre
import SwiftUI

/// Place the geographic center in the open space beside Recenter. MapLibre
/// centers between the padded edges, so a 1pt shift takes 2pt of padding.
struct DriveCameraAnchor {
    let point: DrivePoint
    let padding: UIEdgeInsets

    init?(location: DrivePoint?, barTop: CGFloat?, mapHeight: CGFloat) {
        guard let location, location.valid, let barTop, barTop > 0, mapHeight > 0 else { return nil }
        point = location
        let y = min(mapHeight * 0.8, max(barTop / 2, barTop - 36))
        let offset = 2 * y - mapHeight
        padding = UIEdgeInsets(top: max(0, offset), left: 0, bottom: max(0, -offset), right: 0)
    }
}

/// Bridges the SwiftUI map screen to the native renderer. The bundled style
/// controls layer order and the app populates its local GeoJSON sources.
@MainActor
struct VectorCheckInMap: UIViewRepresentable {
    let position: MapCameraPosition
    let positionRevision: Int
    let location: DrivePoint?
    let ghost30: DrivePoint?
    let ghost60: DrivePoint?
    let secondsToEnd: TimeInterval
    let driveBarTop: CGFloat?
    let driveMode: Bool
    let rainScan: RainScan?
    let window: CheckInCellWindow?
    let heat: RegionalHeat?
    let cones: [CameraAimCone]
    let cameras: [MappedCamera]
    let route: DriveRoute?
    let handles: [DriveRouteHandle]
    let predictedCell: HeatCell?
    let editing: Bool
    let viewport: (MKCoordinateRegion, MapCamera, Double) -> Void
    let stopFollowing: () -> Void
    let selectCell: (CLLocationCoordinate2D, CGPoint) -> Void
    let beginDrag: () -> Void
    let endDrag: () -> Void
    let previewDrag: (DriveRouteHandle, CLLocationCoordinate2D) -> Void
    let commitDrag: (DriveRouteHandle, CLLocationCoordinate2D) -> Void
    let removeVia: (Int) -> Void
    let setMapFailed: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MLNMapView {
        guard let style = Bundle.main.url(forResource: "check-in-map-style", withExtension: "json") else {
            let map = MLNMapView(frame: .zero, styleJSON: #"{"version":8,"sources":{},"layers":[]}"#)
            DispatchQueue.main.async { setMapFailed(true) }
            return map
        }
        let map = ResizingMap(frame: .zero, styleURL: style)
        map.delegate = context.coordinator
        map.maximumPitch = 65
        map.maximumZoomLevel = 20
        map.showsLogoView = false
        map.showsAttributionButton = false // The screen displays linked attribution over the map.
        map.showsScale = false
        map.automaticallyAdjustsContentInset = false
        map.setCenter(CLLocationCoordinate2D(latitude: 39, longitude: -98), zoomLevel: 3.2, animated: false)
        map.didResize = { [weak coordinator = context.coordinator] map in
            coordinator?.updateCamera(on: map)
            coordinator?.queueViewport(from: map)
        }
        context.coordinator.installGestures(on: map)
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.input = self
        context.coordinator.updateCamera(on: map)
        context.coordinator.updateMarkers(on: map)
        if let style = map.style { context.coordinator.updateLayers(in: style) }
    }

    static func dismantleUIView(_ map: MLNMapView, coordinator: Coordinator) {
        map.delegate = nil
        (map as? ResizingMap)?.didResize = nil
        if coordinator.drag != nil { DispatchQueue.main.async(execute: coordinator.input.endDrag) }
    }

    private final class ResizingMap: MLNMapView {
        var didResize: ((MLNMapView) -> Void)?
        private var previousSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != previousSize, !bounds.isEmpty else { return }
            previousSize = bounds.size
            didResize?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate, UIGestureRecognizerDelegate {
        var input: VectorCheckInMap
        private var positionRevision: Int?
        private var drivePadding: UIEdgeInsets?
        private var viewportPending = false
        private var style: MLNStyle?
        private var rainScan: RainScan?
        private var cellWindowID: UUID?
        private var regionalGridID: UUID?
        private var driveMode = false
        private var routeID: UUID?
        private var coneIDs: [String] = []
        private var predicted: HeatCell.ID?
        private var previousCameras: [MappedCamera] = []
        private var cameraWindowID: UUID?
        private var previousHandles: [DriveRouteHandle] = []
        private var locationPin: MapPin?
        private weak var positionPuck: PositionPuck?
        private var spherePins: [DriveHorizon: MapPin] = [:]
        private var cameraPins: [String: MapPin] = [:]
        private var routePins: [String: MapPin] = [:]
        private weak var handlePan: UIPanGestureRecognizer?
        private var selectedHandle: DriveRouteHandle?
        fileprivate var drag: Drag?

        fileprivate struct Drag {
            let handle: DriveRouteHandle
            let origin: CGPoint
        }

        init(_ input: VectorCheckInMap) { self.input = input }

        func updateCamera(on map: MLNMapView) {
            guard !map.bounds.isEmpty, drag == nil else { return }
            let anchor = DriveCameraAnchor(location: input.location, barTop: input.driveBarTop,
                                           mapHeight: map.bounds.height)
            // Reframe a stationary driver when the destination panel changes.
            // Releasing follow must leave the user's gesture in control.
            let reframe = anchor != nil && anchor?.padding != drivePadding
            drivePadding = anchor?.padding
            guard positionRevision != input.positionRevision || reframe else { return }
            positionRevision = input.positionRevision
            if let pose = input.position.camera {
                let target = MLNMapCamera(lookingAtCenter: anchor?.point.coordinate ?? pose.centerCoordinate,
                                          acrossDistance: pose.distance, pitch: CGFloat(pose.pitch), heading: pose.heading)
                map.setCamera(target, withDuration: 0, animationTimingFunction: nil,
                              edgePadding: anchor?.padding ?? .zero, completionHandler: nil)
            } else if let region = input.position.region {
                fit(region, on: map)
            } else if let rect = input.position.rect, !rect.isNull {
                fit(MKCoordinateRegion(rect), on: map)
            }
            queueViewport(from: map)
        }

        private func fit(_ region: MKCoordinateRegion, on map: MLNMapView) {
            let center = region.center
            let span = region.span
            let latitude = min(85, max(-85, center.latitude))
            let south = max(-85, latitude - span.latitudeDelta / 2)
            let north = min(85, latitude + span.latitudeDelta / 2)
            let bounds = MLNCoordinateBounds(
                sw: CLLocationCoordinate2D(latitude: south, longitude: center.longitude - span.longitudeDelta / 2),
                ne: CLLocationCoordinate2D(latitude: north, longitude: center.longitude + span.longitudeDelta / 2))
            // Region commands are used by recenter and route fitting. Clear any
            // previous Drive pitch before evaluating the new visible bounds.
            if map.camera.pitch != 0 || map.direction != 0 {
                let camera = map.camera
                camera.pitch = 0
                camera.heading = 0
                map.setCamera(camera, animated: false)
            }
            map.setVisibleCoordinateBounds(bounds, animated: false)
        }

        func mapView(_ mapView: MLNMapView, shouldChangeFrom oldCamera: MLNMapCamera, to newCamera: MLNMapCamera) -> Bool {
            guard drag == nil, !input.editing else { return false }
            input.stopFollowing()
            return true
        }

        func mapView(_ mapView: MLNMapView, regionIsChangingWith reason: MLNCameraChangeReason) {
            queueViewport(from: mapView)
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            queueViewport(from: mapView)
        }

        func queueViewport(from map: MLNMapView) {
            guard !viewportPending, !map.bounds.isEmpty else { return }
            viewportPending = true
            DispatchQueue.main.async { [weak self, weak map] in
                guard let self else { return }
                viewportPending = false
                guard let map, map.delegate === self else { return }
                let bounds = map.visibleCoordinateBounds
                var longitudeSpan = bounds.ne.longitude - bounds.sw.longitude
                if longitudeSpan < 0 { longitudeSpan += 360 }
                let midpoint = bounds.sw.longitude + longitudeSpan / 2
                let longitude = DriveFollowCamera.normalizedHeading(midpoint + 180) - 180
                let region = MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: (bounds.sw.latitude + bounds.ne.latitude) / 2,
                                                   longitude: longitude),
                    span: MKCoordinateSpan(latitudeDelta: bounds.ne.latitude - bounds.sw.latitude,
                                           longitudeDelta: min(360, longitudeSpan)))
                let camera = map.camera
                self.positionPuck?.setPitch(camera.pitch)
                self.input.viewport(region, MapCamera(centerCoordinate: camera.centerCoordinate,
                    distance: camera.viewingDistance, heading: camera.heading, pitch: Double(camera.pitch)), map.zoomLevel)
            }
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            updateLayers(in: style)
            updateCamera(on: mapView)
            queueViewport(from: mapView)
        }

        func mapViewDidFinishLoadingMap(_ mapView: MLNMapView) { reportMapFailure(false, on: mapView) }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: Error) {
            reportMapFailure(true, on: mapView)
        }

        private func reportMapFailure(_ failed: Bool, on map: MLNMapView) {
            DispatchQueue.main.async { [weak self, weak map] in
                guard let self, let map, map.delegate === self else { return }
                self.input.setMapFailed(failed)
            }
        }

        func updateLayers(in style: MLNStyle) {
            if self.style !== style {
                self.style = style
                rainScan = nil
                cellWindowID = nil
                regionalGridID = nil
                routeID = nil
                coneIDs = []
                predicted = nil
            }
            // The bundled layers may still be loading during updateUIView.
            if rainScan != input.rainScan, let cones = style.layer(withIdentifier: "camera-cones") {
                updateRain(in: style, below: cones)
            }

            // Keep both sides of the fractional zoom fade loaded.
            let windowID = input.window?.layers.isEmpty == false ? input.window?.id : nil
            if cellWindowID != windowID || driveMode != input.driveMode {
                cellWindowID = windowID
                driveMode = input.driveMode
                updateCells(in: style)
            }
            if regionalGridID != input.heat?.gridID {
                regionalGridID = input.heat?.gridID
                updateRegions(in: style)
            }

            if routeID != input.route?.id {
                routeID = input.route?.id
                let coordinates = input.route?.shape.map(\.coordinate) ?? []
                let line = coordinates.count > 1 ? MLNPolylineFeature(coordinates: coordinates, count: UInt(coordinates.count)) : nil
                setFeatures(line.map { [$0] } ?? [], on: "route", in: style)
            }

            let shownCones = input.cones.map(\.id)
            if coneIDs != shownCones {
                coneIDs = shownCones
                let features = input.cones.map { cone in
                    polygon(coordinates: cone.coordinates)
                }
                setFeatures(features, on: "camera-cones", in: style)
            }

            if predicted != input.predictedCell?.id {
                predicted = input.predictedCell?.id
                let features = input.predictedCell.map { [polygon(coordinates: $0.coordinates)] } ?? []
                setFeatures(features, on: "predicted-cell", in: style)
            }
        }

        private func updateRain(in style: MLNStyle, below cones: MLNStyleLayer) {
            if let layer = style.layer(withIdentifier: "rain-radar") { style.removeLayer(layer) }
            if let source = style.source(withIdentifier: "rain-radar") { style.removeSource(source) }
            rainScan = input.rainScan
            guard let rainScan else { return }
            // Reuse each timestamped mosaic at street zoom. The source grid
            // is about 1 km, so more detailed tiles add no radar resolution.
            let source = MLNRasterTileSource(identifier: "rain-radar", tileURLTemplates: [rainScan.template],
                                             options: [.tileSize: 256, .maximumZoomLevel: 8])
            style.addSource(source)
            let layer = MLNRasterStyleLayer(identifier: "rain-radar", source: source)
            layer.rasterOpacity = NSExpression(forConstantValue: 0.52)
            style.insertLayer(layer, below: cones)
        }

        private func updateCells(in style: MLNStyle) {
            let fills = (input.window?.fills ?? []).map { fill in
                let feature = polygon(from: fill.polygon)
                let opacity = HeatCell.opacity(count: fill.count)
                feature.attributes = [
                    "color": HeatCell.rgb(count: fill.count).cssColor,
                    "opacity": opacity,
                    "driveOpacity": driveMode ? opacity : 0,
                    "overviewOpacity": driveMode ? 0 : max(0.8, opacity)
                ]
                return feature
            }
            setFeatures(fills, on: "check-ins", in: style)

            // Render one fixed-size mark per visited cell. Where marks overlap,
            // put the most visited cells on top. Taps still use the true bounds.
            var centers: [MLNPointFeature] = []
            if !driveMode, let window = input.window, window.layers.contains(.centers) {
                centers = window.cells.sorted { $0.count < $1.count }.map { cell in
                    let point = MLNPointFeature()
                    point.coordinate = CLLocationCoordinate2D(latitude: (cell.south + cell.north) / 2,
                                                              longitude: (cell.west + cell.east) / 2)
                    point.attributes = ["color": HeatCell.rgb(count: cell.count).cssColor]
                    return point
                }
            }
            setFeatures(centers, on: "check-in-centers", in: style)
        }

        private func updateRegions(in style: MLNStyle) {
            func features(_ layer: RegionalHeat.Layer?) -> [MLNPolygonFeature] {
                (layer?.parts ?? []).map { part in
                    let feature = polygon(from: part.polygon)
                    feature.attributes = ["color": MapRGB.regional(part.mix).cssColor]
                    return feature
                }
            }
            setFeatures(features(input.heat?.county), on: "check-in-counties", in: style)
            setFeatures(features(input.heat?.state), on: "check-in-states", in: style)
            let dots = (input.heat?.dots ?? []).map { point in
                let feature = MLNPointFeature()
                feature.coordinate = point.coordinate
                return feature
            }
            setFeatures(dots, on: "check-in-dots", in: style)
        }

        private func polygon(coordinates: [CLLocationCoordinate2D], holes: [MLNPolygon] = []) -> MLNPolygonFeature {
            let ring = closed(coordinates)
            return MLNPolygonFeature(coordinates: ring, count: UInt(ring.count), interiorPolygons: holes)
        }

        private func polygon(from shape: MKPolygon) -> MLNPolygonFeature {
            let holes = (shape.interiorPolygons ?? []).map { hole in
                let ring = closed(coordinates(of: hole))
                return MLNPolygon(coordinates: ring, count: UInt(ring.count))
            }
            return polygon(coordinates: coordinates(of: shape), holes: holes)
        }

        private func coordinates(of shape: MKPolygon) -> [CLLocationCoordinate2D] {
            let points = shape.points()
            return (0..<shape.pointCount).map { points[$0].coordinate }
        }

        private func closed(_ coordinates: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
            guard let first = coordinates.first, let last = coordinates.last,
                  first.latitude != last.latitude || first.longitude != last.longitude else { return coordinates }
            return coordinates + [first]
        }

        private func setFeatures(_ features: [MLNShape & MLNFeature], on id: String, in style: MLNStyle) {
            guard let source = style.source(withIdentifier: id) as? MLNShapeSource else { return }
            source.shape = MLNShapeCollectionFeature(shapes: features)
        }

        private func updateSpheres(on map: MLNMapView) {
            guard input.ghost30 != nil || input.ghost60 != nil || !spherePins.isEmpty else { return }
            func place(_ horizon: DriveHorizon, at point: DrivePoint?) {
                guard let point else {
                    if let pin = spherePins.removeValue(forKey: horizon) { map.removeAnnotation(pin) }
                    return
                }
                let seconds = horizon.secondsAhead(untilEnd: input.secondsToEnd)
                if let pin = spherePins[horizon], case .sphere(let sphere) = pin.kind {
                    // A sphere waiting at a turn changes color in place.
                    sphere.update(seconds: seconds)
                    pin.move(to: point.coordinate)
                } else {
                    let pin = MapPin(kind: .sphere(DriveSphere(seconds: seconds)), coordinate: point.coordinate)
                    spherePins[horizon] = pin
                    map.addAnnotation(pin)
                }
            }

            // Keep the blue puck clear. On a pitched map, widely separated
            // points on a switchback can still cover one another on screen.
            let driver = locationPin.map { map.convert($0.coordinate, toPointTo: map) }
            func visible(_ point: DrivePoint?, clearOf other: CGPoint? = nil) -> DrivePoint? {
                guard let point, point.valid else { return nil }
                let center = map.convert(point.coordinate, toPointTo: map)
                let clearance = (PositionPuck.size + DriveSphere.size) / 2
                if let driver, hypot(center.x - driver.x, center.y - driver.y) < clearance { return nil }
                if let other, hypot(center.x - other.x, center.y - other.y) < DriveSphere.size { return nil }
                return point
            }
            let far = visible(input.ghost60)
            let farCenter = far.map { map.convert($0.coordinate, toPointTo: map) }
            place(.thirty, at: visible(input.ghost30, clearOf: farCenter))
            place(.sixty, at: far)
        }

        func updateMarkers(on map: MLNMapView) {
            if let point = input.location, point.valid {
                if let pin = locationPin { pin.move(to: point.coordinate) }
                else {
                    let pin = MapPin(kind: .puck, coordinate: point.coordinate)
                    locationPin = pin
                    map.addAnnotation(pin)
                }
            } else if let pin = locationPin {
                map.removeAnnotation(pin)
                locationPin = nil
            }

            updateSpheres(on: map)

            if previousCameras != input.cameras || cameraWindowID != input.window?.id {
                previousCameras = input.cameras
                cameraWindowID = input.window?.id
                let visible = input.cameras.filter { input.window?.contains($0.point) == true }
                let wanted = Set(visible.map(\.id))
                for id in cameraPins.keys.filter({ !wanted.contains($0) }) {
                    if let pin = cameraPins.removeValue(forKey: id) { map.removeAnnotation(pin) }
                }
                for camera in visible {
                    if let pin = cameraPins[camera.id] { pin.move(to: camera.point.coordinate) }
                    else {
                        let pin = MapPin(kind: .camera(camera), coordinate: camera.point.coordinate)
                        cameraPins[camera.id] = pin
                        map.addAnnotation(pin)
                    }
                }
            }

            if drag == nil, previousHandles != input.handles {
                previousHandles = input.handles
                let wanted = Set(input.handles.map(\.id))
                for id in routePins.keys.filter({ !wanted.contains($0) }) {
                    if let pin = routePins.removeValue(forKey: id) { map.removeAnnotation(pin) }
                }
                for handle in input.handles {
                    // A numbered point can be added or removed before this one.
                    // Refresh its annotation if its role or label has changed.
                    if let pin = routePins[handle.id], case .handle(let old) = pin.kind,
                       old.label == handle.label, old.removableIndex == handle.removableIndex {
                        pin.move(to: handle.point.coordinate)
                    } else {
                        if let pin = routePins[handle.id] { map.removeAnnotation(pin) }
                        let pin = MapPin(kind: .handle(handle), coordinate: handle.point.coordinate)
                        routePins[handle.id] = pin
                        map.addAnnotation(pin)
                    }
                }
            }
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            guard let pin = annotation as? MapPin else { return nil }
            let view = MapBadgeView(pin: pin) { [weak self] index in self?.input.removeVia(index) }
            if let puck = view.puck {
                positionPuck = puck
                puck.setPitch(mapView.camera.pitch)
            }
            return view
        }

        func installGestures(on map: MLNMapView) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delegate = self
            let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
            drag.maximumNumberOfTouches = 1
            drag.delegate = self
            for recognizer in map.gestureRecognizers ?? [] {
                if let nativeTap = recognizer as? UITapGestureRecognizer,
                   nativeTap.numberOfTapsRequired > 1 || nativeTap.numberOfTouchesRequired > 1 {
                    tap.require(toFail: nativeTap)
                }
                if recognizer is UIPanGestureRecognizer { recognizer.require(toFail: drag) }
            }
            map.addGestureRecognizer(tap)
            map.addGestureRecognizer(drag)
            handlePan = drag
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let map = gestureRecognizer.view as? MLNMapView else { return false }
            let point = gestureRecognizer.location(in: map)
            if gestureRecognizer === handlePan {
                guard !input.editing else { return false }
                selectedHandle = handle(at: point, on: map)
                return selectedHandle != nil
            }
            return handle(at: point, on: map) == nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer is UITapGestureRecognizer && otherGestureRecognizer is UITapGestureRecognizer
        }

        private func handle(at point: CGPoint, on map: MLNMapView) -> DriveRouteHandle? {
            var nearest: DriveRouteHandle?
            var distance: CGFloat = 24
            for handle in input.handles {
                let center = map.convert(handle.point.coordinate, toPointTo: map)
                let separation = hypot(point.x - center.x, point.y - center.y)
                if separation < distance { nearest = handle; distance = separation }
            }
            return nearest
        }

        @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
            guard let map = recognizer.view as? MLNMapView, drag == nil else { return }
            let point = recognizer.location(in: map)
            input.selectCell(map.convert(point, toCoordinateFrom: map), point)
        }

        @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
            guard let map = recognizer.view as? MLNMapView else { return }
            if recognizer.state == .began, let handle = selectedHandle {
                drag = Drag(handle: handle, origin: map.convert(handle.point.coordinate, toPointTo: map))
                input.beginDrag()
            }
            guard let drag else { return }
            let delta = recognizer.translation(in: map)
            let point = CGPoint(x: drag.origin.x + delta.x, y: drag.origin.y + delta.y)
            let coordinate = map.convert(point, toCoordinateFrom: map)
            switch recognizer.state {
            case .began, .changed:
                guard CLLocationCoordinate2DIsValid(coordinate) else { return }
                routePins[drag.handle.id]?.move(to: coordinate)
                input.previewDrag(drag.handle, coordinate)
            case .ended, .cancelled, .failed:
                routePins[drag.handle.id]?.move(to: drag.handle.point.coordinate)
                self.drag = nil
                selectedHandle = nil
                if recognizer.state == .ended, CLLocationCoordinate2DIsValid(coordinate) {
                    input.commitDrag(drag.handle, coordinate)
                }
                input.endDrag()
            default: break
            }
        }
    }
}

/// Fixed-size, front-facing markers. Only the driver's puck tilts with the map.
@MainActor
private final class DriveSphere {
    static let size: CGFloat = 14
    private weak var globe: CAGradientLayer?
    private weak var view: UIView?
    private var seconds: TimeInterval

    init(seconds: TimeInterval) { self.seconds = seconds }

    func update(seconds: TimeInterval) {
        guard seconds != self.seconds else { return }
        let updateLabel = seconds.rounded() != self.seconds.rounded()
        self.seconds = seconds
        if updateLabel { view?.accessibilityLabel = label }
        if let globe { shade(globe) }
    }

    private var label: String { "Drive forecast, \(Int(seconds.rounded())) seconds ahead" }

    private func shade(_ globe: CAGradientLayer) {
        let base = DriveHorizon.color(at: seconds)
        let light = base + (SIMD3<Double>(repeating: 1) - base) * 0.31
        let colors = [light, base, base * 0.52].map {
            UIColor(red: CGFloat($0.x), green: CGFloat($0.y), blue: CGFloat($0.z), alpha: 1).cgColor
        }
        // The display link already interpolates time. Avoid a second layer
        // animation that would leave the color lagging behind the driver.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        globe.colors = colors
        CATransaction.commit()
    }

    func configure(_ view: UIView) {
        self.view = view
        let globe = CAGradientLayer()
        self.globe = globe
        globe.frame = view.bounds
        globe.cornerRadius = Self.size / 2
        globe.masksToBounds = true
        globe.type = .radial
        globe.startPoint = CGPoint(x: 0.34, y: 0.28)
        globe.endPoint = CGPoint(x: 1, y: 0.94)
        shade(globe)
        globe.locations = [0, 0.55, 1]
        let falloff = CAGradientLayer()
        falloff.frame = globe.bounds
        falloff.type = .radial
        falloff.startPoint = CGPoint(x: 0.5, y: 0.5)
        falloff.endPoint = CGPoint(x: 1, y: 1)
        falloff.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.22).cgColor]
        falloff.locations = [0.72, 1]
        globe.addSublayer(falloff)
        view.layer.addSublayer(globe)
        view.layer.zPosition = 0.5
        view.layer.shadowPath = UIBezierPath(ovalIn: view.bounds).cgPath
        view.layer.shadowOffset = CGSize(width: 0, height: 1)
        view.layer.shadowOpacity = 0.28
        view.layer.shadowRadius = 1.5
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = true
        view.accessibilityLabel = label
    }
}

private final class MapPin: MLNPointAnnotation {
    enum Kind {
        case puck
        case sphere(DriveSphere)
        case camera(MappedCamera)
        case handle(DriveRouteHandle)
    }

    let kind: Kind

    init(kind: Kind, coordinate: CLLocationCoordinate2D) {
        self.kind = kind
        super.init()
        self.coordinate = coordinate
    }

    required init?(coder: NSCoder) { return nil }

    func move(to coordinate: CLLocationCoordinate2D) {
        if self.coordinate.latitude != coordinate.latitude || self.coordinate.longitude != coordinate.longitude {
            self.coordinate = coordinate
        }
    }
}

private final class MapBadgeView: MLNAnnotationView, UIContextMenuInteractionDelegate {
    private let remove: (() -> Void)?
    private(set) var puck: PositionPuck?

    init(pin: MapPin, removeVia: @escaping (Int) -> Void) {
        if case .handle(let handle) = pin.kind, let index = handle.removableIndex {
            remove = { removeVia(index) }
        } else {
            remove = nil
        }
        super.init(annotation: pin, reuseIdentifier: nil)
        let size: CGFloat
        switch pin.kind {
        case .puck:
            size = PositionPuck.size
            let marker = PositionPuck(frame: CGRect(x: 0, y: 0, width: size, height: size))
            frame.size = marker.bounds.size
            addSubview(marker)
            puck = marker
            layer.zPosition = 1
            accessibilityLabel = "Current position"
            isAccessibilityElement = true
            return
        case .sphere(let sphere):
            size = DriveSphere.size
            frame.size = CGSize(width: size, height: size)
            sphere.configure(self)
            return
        case .camera(let camera):
            size = 25
            backgroundColor = UIColor(red: 0.76, green: 0.33, blue: 0.06, alpha: 1)
            let icon = UIImageView(image: UIImage(systemName: "camera.fill"))
            icon.tintColor = .white
            icon.contentMode = .scaleAspectFit
            icon.frame = CGRect(x: 6, y: 6, width: 13, height: 13)
            addSubview(icon)
            accessibilityLabel = "\(camera.brand) camera. \(camera.operatorName)"
        case .handle(let handle):
            size = 32
            backgroundColor = UIColor(red: 0.09, green: 0.39, blue: 0.79, alpha: 1)
            let label = UILabel(frame: CGRect(x: 0, y: 0, width: size, height: size))
            label.text = handle.label
            label.textColor = .white
            label.textAlignment = .center
            label.font = .systemFont(ofSize: 15, weight: .bold)
            addSubview(label)
            accessibilityLabel = handle.leg == nil ? "Route point \(handle.label)" : "Drag to add route via point"
        }
        frame.size = CGSize(width: size, height: size)
        layer.cornerRadius = size / 2
        layer.borderColor = UIColor.white.cgColor
        layer.borderWidth = 2
        layer.shadowOpacity = 0.24
        layer.shadowRadius = 2.5
        layer.shadowOffset = CGSize(width: 0, height: 1)
        isAccessibilityElement = true
        if let remove {
            addInteraction(UIContextMenuInteraction(delegate: self))
            accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Remove via point") { _ in
                remove()
                return true
            }]
        }
    }

    required init?(coder: NSCoder) { return nil }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let remove else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [UIAction(title: "Remove via point", attributes: .destructive) { _ in remove() }])
        }
    }
}

/// The base stays centered on the fix. Tilting reveals the side of the puck
/// without changing its screen width or moving the annotation.
private final class PositionPuck: UIView {
    static let size: CGFloat = 28
    private let face = CAGradientLayer()
    private let side = CAGradientLayer()
    private let silhouette = CAShapeLayer()
    private var lastPitch: CGFloat?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 2.5
        layer.shadowOffset = CGSize(width: 0, height: 2)

        side.frame = bounds
        silhouette.frame = bounds
        side.startPoint = CGPoint(x: 0, y: 0.5)
        side.endPoint = CGPoint(x: 1, y: 0.5)
        let navy = UIColor(red: 0.03, green: 0.19, blue: 0.48, alpha: 1).cgColor
        side.colors = [navy, UIColor(red: 0.12, green: 0.47, blue: 0.92, alpha: 1).cgColor, navy]
        side.mask = silhouette
        layer.addSublayer(side)

        face.frame = bounds.insetBy(dx: 2, dy: 2)
        face.cornerRadius = face.bounds.width / 2
        face.masksToBounds = true
        face.borderWidth = 3
        face.borderColor = UIColor.white.cgColor
        face.colors = [UIColor(red: 0.34, green: 0.77, blue: 1, alpha: 1).cgColor,
                       UIColor(red: 0.01, green: 0.31, blue: 0.98, alpha: 1).cgColor]
        layer.addSublayer(face)
    }

    required init?(coder: NSCoder) { return nil }

    func setPitch(_ pitch: CGFloat) {
        let degrees = min(60, max(0, pitch)).rounded()
        guard degrees != lastPitch else { return }
        lastPitch = degrees
        let angle = degrees * .pi / 180
        let rise = bounds.width * (6.0 / 28) * sin(angle)
        let radius = face.bounds.width / 2
        let base = CGRect(x: bounds.midX - radius, y: bounds.midY - radius * cos(angle),
                          width: 2 * radius, height: 2 * radius * cos(angle))
        let wall = UIBezierPath(ovalIn: base)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowPath = wall.cgPath
        wall.append(UIBezierPath(rect: CGRect(x: base.minX, y: base.midY - rise, width: base.width, height: rise)))
        silhouette.path = wall.cgPath
        face.position = CGPoint(x: base.midX, y: base.midY - rise)
        face.setAffineTransform(CGAffineTransform(scaleX: 1, y: cos(angle)))
        CATransaction.commit()
    }
}
