import CoreLocation
import MapKit
import SwiftData
import SwiftUI

struct MapScreen: View {
    @Query(filter: #Predicate<JournalEntry> { $0.typeRaw == "location" }) private var entries: [JournalEntry]

    var body: some View {
        // This view depends only on saved entries. Live location and camera
        // updates happen in the child without rebuilding the historical grid.
        let points = entries.filter { entry in
            guard entry.isLocationCheckIn,
                  let latitude = entry.latitude, let longitude = entry.longitude else { return false }
            return latitude >= -90 && latitude <= 90 && longitude >= -180 && longitude <= 180
        }
        LiveCheckInMap(entries: points)
    }
}

private struct LiveCheckInMap: View {
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var tracker: LocationTracker
    @ObservedObject private var liveLocation = LocationTracker.shared.liveMapLocation
    let entries: [JournalEntry]
    @State private var follow = true
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var latestRegion: MKCoordinateRegion?
    @State private var appliedToken: UUID?
    @State private var cellToClear: HeatCell?
    @State private var clearError = ""
    @StateObject private var privacy = PrivacyMapModel()
    @State private var showRoutes = false

    private var currentDrivePoint: DrivePoint? {
        guard let fix = liveLocation.fix else { return nil }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        return point.valid ? point : nil
    }

    private var cells: [HeatCell] { HeatCell.make(from: entries) }
    private var checkInCount: Int { entries.count }
    private var lastCheckInAt: Date? { entries.map(\.occurredAt).max() }

    private var countLabel: String {
        switch checkInCount {
        case 0: ""
        case 1: "1 check-in"
        default: "\(checkInCount) check-ins"
        }
    }

    var body: some View {
        mapLayout
            .confirmationDialog(
                clearTitle,
                isPresented: Binding(
                    get: { cellToClear != nil },
                    set: { if !$0 { cellToClear = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let cell = cellToClear {
                    Button("Clear this cell", role: .destructive) { clear(cell) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("These check-ins are removed from the journal.")
            }
            .sheet(isPresented: $showRoutes, onDismiss: fitActiveRoute) {
                PrivacyRoutePanel(model: privacy, current: currentDrivePoint)
            }
            .onChange(of: privacy.activeRoute?.id) { _, _ in
                if !privacy.preserveRouteViewport { fitActiveRoute() }
            }
            .onAppear(perform: appeared)
            .onDisappear { tracker.setMapVisible(false) }
            .onChange(of: scenePhase) { _, phase in
                tracker.setMapVisible(phase == .active && navigation.screen == .map)
                if phase == .active, navigation.screen == .map, follow {
                    followLatestLocation()
                    tracker.refreshMapLocation()
                }
            }
            .onChange(of: liveLocation.fix?.timestamp) { _, _ in
                if navigation.screen == .map { privacy.nearby(currentDrivePoint) }
                if follow, navigation.screen == .map { followLatestLocation() }
            }
            .onChange(of: navigation.mapFocus?.token) { _, _ in applyFocusIfNeeded() }
    }

    private var mapLayout: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if checkInCount == 0 {
                Text("Allow location to center this map. Visited cells darken with each check-in.")
                    .font(Theme.font(15))
                    .foregroundStyle(Theme.muted)
            }
            controls
            Text(privacy.busy || privacy.isDraggingRoute ? privacy.routeStatus : privacy.cameraStatus)
                .font(Theme.font(12))
                .foregroundStyle(Theme.muted)
            CheckInMapCanvas(
                camera: $camera,
                latestRegion: $latestRegion,
                follow: $follow,
                cells: cells,
                privacy: privacy,
                accessibilityLabel: mapAccessLabel
            ) { cell in
                clearError = ""
                cellToClear = cell
            }
            routeSummary
            if privacy.showCameras && privacy.showCameraAim {
                Text(privacy.cameraAimStatus).font(Theme.font(12)).foregroundStyle(Theme.muted)
            }
            checkInStatus
            WeatherAttributionView()
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 8)
        .background(Theme.background)
    }

    private var header: some View {
        HStack(alignment: .lastTextBaseline) {
            Text("Map")
                .font(Theme.font(28, weight: .medium))
                .foregroundStyle(Theme.ink)
            Spacer()
            Text(countLabel)
                .font(Theme.font(12))
                .tracking(1)
                .textCase(.uppercase)
                .foregroundStyle(Theme.muted)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            CapsuleButton(title: "Follow me", filled: follow, action: toggleFollow)
            CapsuleButton(title: tracker.checkingIn ? "Checking in" : "Check in now", filled: false) {
                tracker.checkInNow()
            }
            .disabled(tracker.checkingIn)
            .opacity(tracker.checkingIn ? 0.45 : 1)
            CapsuleButton(title: "Drive", filled: false) { showRoutes = true }
        }
    }

    @ViewBuilder
    private var routeSummary: some View {
        if let route = privacy.activeRoute {
            Button("\(route.miles, specifier: "%.1f") mi · \(Int((route.seconds / 60).rounded())) min · Directions & alternatives") {
                showRoutes = true
            }
            .font(Theme.font(14))
            Text(route.usesReasonableAvoidance ? route.cameraTradeoffSummary + (route.isFallback ? " " + route.fallbackSummary : "") : route.isFallback ? route.fallbackSummary : "Drag + handles to change route. Camera coverage may be incomplete.")
                .font(Theme.font(12)).foregroundStyle(Theme.muted)
        } else if !privacy.routeStatus.isEmpty && !privacy.busy {
            Text(privacy.routeStatus).font(Theme.font(12)).foregroundStyle(Theme.muted)
        }
    }

    @ViewBuilder
    private var checkInStatus: some View {
        if checkInCount > 0 {
            Text("Tap a cell to clear its check-ins.")
                .font(Theme.font(14))
                .foregroundStyle(Theme.muted)
        }
        if !clearError.isEmpty {
            Text(clearError)
                .font(Theme.font(14))
                .foregroundStyle(Theme.danger)
        }
        if follow, let fix = liveLocation.fix {
            (Text("Latest location: ") + Text(fix.timestamp, style: .relative) + Text(" ago"))
                .font(Theme.font(14))
                .foregroundStyle(Theme.muted)
        }
        if let lastCheckInAt {
            (Text("Last saved check-in: ") + Text(lastCheckInAt, style: .relative) + Text(" ago"))
                .font(Theme.font(14))
                .foregroundStyle(Theme.muted)
        } else {
            Text("No saved check-ins yet.")
                .font(Theme.font(14))
                .foregroundStyle(Theme.muted)
        }
        if !tracker.lastEvent.isEmpty {
            Text(tracker.lastEvent)
                .font(Theme.font(14))
                .foregroundStyle(Theme.muted)
        }
    }

    private func toggleFollow() {
        if follow {
            follow = false
            if let latestRegion { camera = .region(latestRegion) }
        } else {
            follow = true
            followLatestLocation()
            tracker.refreshMapLocation()
        }
    }

    private func appeared() {
        privacy.nearby(currentDrivePoint)
        tracker.setMapVisible(true)
        applyFocusIfNeeded()
        if follow {
            followLatestLocation()
            tracker.refreshMapLocation()
        }
    }

    private func fitActiveRoute() {
        guard let route = privacy.activeRoute else { return }
        follow = false
        let rect = route.shape.reduce(MKMapRect.null) { rect, point in
            let projected = MKMapPoint(point.coordinate)
            return rect.union(MKMapRect(x: projected.x, y: projected.y, width: 1, height: 1))
        }
        camera = .rect(rect.insetBy(dx: -rect.width * 0.15, dy: -rect.height * 0.15))
    }

    private var mapAccessLabel: String {
        checkInCount == 1 ? "1 location check-in" : "\(checkInCount) location check-ins"
    }

    private var clearTitle: String {
        guard let cell = cellToClear else { return "Clear this cell?" }
        let count = entries.filter { belongs($0, to: cell) }.count
        if count == 1 { return "Clear 1 check-in in this cell?" }
        return "Clear \(count) check-ins in this cell?"
    }

    private func belongs(_ entry: JournalEntry, to cell: HeatCell) -> Bool {
        guard entry.isLocationCheckIn,
              let latitude = entry.latitude, let longitude = entry.longitude else { return false }
        return cell.contains(latitude: latitude, longitude: longitude)
    }

    private func clear(_ cell: HeatCell) {
        let matches = entries.filter { belongs($0, to: cell) }
        guard !matches.isEmpty else { return }
        for entry in matches {
            context.delete(entry)
        }
        do {
            try context.save()
            tracker.reloadSavedCheckIn()
            clearError = ""
        } catch {
            clearError = "The cell could not be cleared."
        }
    }

    private func followLatestLocation() {
        let fallback: MapCameraPosition
        if let fix = liveLocation.fix,
           fix.latitude >= -90, fix.latitude <= 90,
           fix.longitude >= -180, fix.longitude <= 180 {
            fallback = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude),
                span: MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
            ))
        } else {
            fallback = .automatic
        }
        camera = .userLocation(fallback: fallback)
    }

    private func applyFocusIfNeeded() {
        guard let focus = navigation.mapFocus, focus.token != appliedToken else { return }
        appliedToken = focus.token
        follow = false
        camera = .region(
            MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: focus.latitude, longitude: focus.longitude),
                span: MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
            )
        )
    }
}

struct HeatCell: Identifiable {
    /// Half the save-policy cell on each side, so one policy cell is four map cells.
    static let degrees = LocationGridCell.degrees / 2

    var id: String
    var south: Double
    var west: Double
    var north: Double
    var east: Double
    var count: Int

    var coordinates: [CLLocationCoordinate2D] {
        [
            CLLocationCoordinate2D(latitude: south, longitude: west),
            CLLocationCoordinate2D(latitude: south, longitude: east),
            CLLocationCoordinate2D(latitude: north, longitude: east),
            CLLocationCoordinate2D(latitude: north, longitude: west),
        ]
    }

    var color: Color { Self.color(count: count) }
    var opacity: Double { Self.opacity(count: count) }

    func contains(latitude: Double, longitude: Double) -> Bool {
        guard latitude >= -90, latitude <= 90, longitude >= -180, longitude <= 180 else { return false }
        let size = Self.degrees
        let row = Int((latitude / size).rounded(.down))
        let column = Int((longitude / size).rounded(.down))
        return id == "\(row),\(column)"
    }

    static func make(from entries: [JournalEntry]) -> [HeatCell] {
        var buckets: [String: HeatCell] = [:]
        let size = degrees
        for entry in entries {
            guard let latitude = entry.latitude, let longitude = entry.longitude else { continue }
            let row = Int((latitude / size).rounded(.down))
            let column = Int((longitude / size).rounded(.down))
            let south = Double(row) * size
            let west = Double(column) * size
            let key = "\(row),\(column)"
            if var cell = buckets[key] {
                cell.count += 1
                buckets[key] = cell
            } else {
                buckets[key] = HeatCell(
                    id: key,
                    south: south,
                    west: west,
                    north: south + degrees,
                    east: west + degrees,
                    count: 1
                )
            }
        }
        return buckets.values.sorted { $0.count > $1.count }
    }

    private static func mix(count: Int) -> Double {
        min(1, max(0, Double(count - 1) / 99))
    }

    static func color(count: Int) -> Color {
        let mix = mix(count: count)
        return Color(
            red: (214 + (192 - 214) * mix) / 255,
            green: (236 + (48 - 236) * mix) / 255,
            blue: (196 + (42 - 196) * mix) / 255
        )
    }

    /// Visits darken the cell color, and denser cells are also more opaque.
    static func opacity(count: Int) -> Double {
        0.35 + 0.55 * min(1, Double(max(count, 1)) / 12)
    }
}
