import Combine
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
        LiveCheckInMap(entries: points, grid: CheckInGrid.make(from: points))
    }
}

private struct LiveCheckInMap: View {
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var tracker: LocationTracker
    @ObservedObject private var liveLocation = LocationTracker.shared.liveMapLocation
    let entries: [JournalEntry]
    let grid: CheckInGrid
    @State private var follow = true
    @State private var camera = DriveMapCamera()
    @State private var viewport = CheckInMapViewport()
    @State private var projectedCell: HeatCell?
    @State private var signalTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    @State private var cameraTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    @State private var appliedToken: UUID?
    @State private var selectedCell: HeatCell?
    @State private var cellTap = CGRect.zero
    @StateObject private var privacy = PrivacyMapModel()
    @State private var showRoutes = false
    @State private var showSettings = false
    @StateObject private var guidance = DriveNavigation()
    @StateObject private var roadMonitor = DriveRoadMonitor()
    @StateObject private var cameraAlerts = DriveCameraAlerts()
    @AppStorage("drive.cameraSounds.v1") private var cameraSounds = true
    @AppStorage("map.rain") private var showRain = false
    @AppStorage("drive.weatherEstimates") private var useWeather = true
    @State private var rainScan: RainScan?
    @State private var radarUnavailable = false
    @State private var driveHeading = 0.0
    @State private var driveMapTop: CGFloat = 0
    @State private var destinationTop: CGFloat?
    @ObservedObject private var speedProfile = DriveSpeedProfile.shared

    private var currentDrivePoint: DrivePoint? {
        guard let fix = liveLocation.fix else { return nil }
        let point = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        return point.valid ? point : nil
    }

    private var checkInCount: Int { entries.count }

    var body: some View {
        weatherMap
            .toolbarVisibility(navigation.driveMode ? .hidden : .visible, for: .tabBar)
            .sheet(isPresented: $showRoutes, onDismiss: fitActiveRoute) {
                PrivacyRoutePanel(model: privacy, current: currentDrivePoint, go: startNavigation, focusDestination: true)
            }
            .sheet(isPresented: $showSettings) {
                MapSettingsView(model: privacy, guidance: guidance, roadMonitor: roadMonitor,
                    driveMode: Binding(get: { navigation.driveMode }, set: { navigation.driveMode = $0 }), current: currentDrivePoint)
            }
            .onChange(of: privacy.activeRoute?.id) { _, _ in
                if guidance.active { stopNavigation() }
                if !privacy.preserveRouteViewport { fitActiveRoute() }
            }
            .onAppear(perform: appeared)
            .onDisappear {
                guidance.stop(); cameraAlerts.stop(); roadMonitor.suspend(); privacy.monitorCameras = false
                rainScan = nil
                speedProfile.weather = DriveWeather()
                projectedCell = nil
                selectedCell = nil
                camera.stop()
                navigation.driveMode = false; tracker.setMapVisible(false)
            }
            .onChange(of: navigation.driveMode) { _, enabled in
                privacy.monitorCameras = enabled
                if enabled {
                    selectedCell = nil
                    follow = true; privacy.nearby(currentDrivePoint)
                    roadMonitor.setLookAheadSeconds(guidance.active ? nil : DriveFollowCamera.lookAheadSeconds)
                    followLatestLocation()
                    updateRoadSpeed()
                } else {
                    projectedCell = nil
                    roadMonitor.setLookAheadSeconds(nil)
                    cameraAlerts.stop(); roadMonitor.suspend(); stopNavigation(); follow = true; followLatestLocation()
                }
                updateDrivingLocation()
            }
            .onChange(of: cameraSounds) { _, enabled in if !enabled { cameraAlerts.mute() } }
            .onChange(of: follow) { _, enabled in
                if !enabled { camera.stop() }
            }
            .onChange(of: scenePhase) { _, phase in
                tracker.setMapVisible(phase == .active && navigation.screen == .map)
                updateDrivingLocation()
                if phase != .active { camera.stop(); guidance.suspend(); cameraAlerts.suspend(); roadMonitor.suspend() }
                if phase == .active, navigation.screen == .map { privacy.nearby(currentDrivePoint) }
                if phase == .active, navigation.screen == .map, follow {
                    if navigation.driveMode, !guidance.active {
                        roadMonitor.setLookAheadSeconds(DriveFollowCamera.lookAheadSeconds)
                    }
                    followLatestLocation()
                    tracker.refreshMapLocation()
                }
            }
            .onChange(of: liveLocation.fix?.timestamp) { _, _ in
                if guidance.active, scenePhase == .active, let fix = liveLocation.fix {
                    guidance.update(fix)
                    if guidance.arrived { updateDrivingLocation() }
                }
                updateDriveCameraAlerts()
                updateRoadSpeed()
                if navigation.screen == .map { privacy.nearby(currentDrivePoint) }
                if follow, navigation.screen == .map { followLatestLocation() }
            }
            .onChange(of: navigation.mapFocus?.token) { _, _ in applyFocusIfNeeded() }
            .onReceive(signalTimer) { now in
                if !navigation.driveMode, scenePhase == .active, navigation.screen == .map {
                    tracker.refreshMapLocation(onlyIfDue: true)
                }
                if guidance.active, scenePhase == .active { guidance.checkSignal(now: now) }
                if navigation.driveMode, scenePhase == .active {
                    roadMonitor.checkSignal(now: now)
                    if now.timeIntervalSince(liveLocation.fix?.timestamp ?? .distantPast) > 10 { camera.stop() }
                }
            }
            .onReceive(cameraTimer) { _ in
                guard scenePhase == .active, navigation.screen == .map else { return }
                privacy.nearby(currentDrivePoint)
                if let region = viewport.region { privacy.updateCameraAim(in: region) }
            }
            .onChange(of: privacy.cameras.count) { _, _ in updateDriveCameraAlerts() }
            .onChange(of: roadMonitor.currentReading?.timestamp) { _, _ in
                if let reading = roadMonitor.currentReading { guidance.acceptLiveRoadLimit(reading) }
            }
            .onReceive(roadMonitor.$roadAhead) { _ in
                if follow, navigation.driveMode, !guidance.active, let fix = liveLocation.fix {
                    followDrive(fix)
                }
            }
    }

    private struct TileRequest: Equatable {
        let scan: RainScan
        let key: RainTile.Key
    }

    // SwiftUI cancels the work on tab changes, backgrounding and reroutes.
    // Neither the camera display link nor individual GPS fixes poll a server.
    private var weatherMap: some View {
        let visible = scenePhase == .active && navigation.screen == .map
        let routes = guidance.route.map { [$0] } ?? privacy.routes
        let drivingWeather = visible && useWeather && (navigation.driveMode || !routes.isEmpty)
        let polling = visible && (showRain || drivingWeather)
        let tile: TileRequest? = {
            guard drivingWeather, let rainScan, let point = currentDrivePoint ?? routes.first?.shape.first,
                  let key = RainTile.Key(point) else { return nil }
            return TileRequest(scan: rainScan, key: key)
        }()
        let forecastRoutes = drivingWeather ? routes : []
        return mapLayout
            .task(id: polling) {
                guard polling else { rainScan = nil; radarUnavailable = false; return }
                if rainScan?.fresh(at: Date()) == false { rainScan = nil }
                while !Task.isCancelled {
                    let latest = try? await RainScan.latest()
                    guard !Task.isCancelled else { return }
                    if let latest, latest.date >= (rainScan?.date ?? .distantPast) {
                        if latest != rainScan { rainScan = latest }
                    } else if rainScan?.fresh(at: Date()) != true { rainScan = nil }
                    radarUnavailable = rainScan == nil
                    try? await Task.sleep(for: .seconds(90))
                }
            }
            .task(id: tile) {
                guard let tile else {
                    if !speedProfile.weather.tiles.isEmpty {
                        speedProfile.weather.tiles = []
                        guidance.refreshEstimate()
                    }
                    return
                }
                for delay in [0, 20, 45] {
                    if delay != 0 { try? await Task.sleep(for: .seconds(delay)) }
                    guard !Task.isCancelled else { return }
                    if let result = try? await RainTile.load(key: tile.key, scan: tile.scan) {
                        guard !Task.isCancelled else { return }
                        speedProfile.weather.tiles = [result]
                        guidance.refreshEstimate()
                        return
                    }
                }
            }
            .task(id: forecastRoutes.map(\.id)) {
                repeat {
                    let progress = guidance.active ? guidance.progress : 0
                    let points = DriveForecast.samples(for: forecastRoutes, after: progress)
                    var forecasts = speedProfile.weather.forecasts.filter {
                        points.contains($0.point) && Date().timeIntervalSince($0.fetched) < 1800
                    }
                    for point in points where !forecasts.contains(where: { $0.point == point }) {
                        guard !Task.isCancelled else { return }
                        if let forecast = try? await DriveForecast.fetch(point) { forecasts.append(forecast) }
                    }
                    guard !Task.isCancelled else { return }
                    speedProfile.weather.forecasts = forecasts
                    guidance.refreshEstimate()
                    if points.isEmpty { return }
                    try? await Task.sleep(for: .seconds(forecasts.count == points.count ? 1800 : 300))
                } while !Task.isCancelled
            }
    }

    @ViewBuilder
    private var mapLayout: some View {
        if navigation.driveMode { driveLayout }
        else { standardLayout }
    }

    private var standardLayout: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .top) {
                mapCanvas
                    .popover(item: $selectedCell, attachmentAnchor: .rect(.rect(cellTap))) { cell in
                        CheckInCellPopup(checkIns: cell.checkIns(in: entries))
                            .presentationCompactAdaptation(.popover)
                            .presentationBackground(Theme.surface)
                    }
                HStack(alignment: .top, spacing: 6) {
                    checkInRing
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 8) {
                        HStack(spacing: 8) {
                            Button { navigation.driveMode = true } label: {
                                Label("Drive", systemImage: "car.fill")
                                    .font(Theme.font(15, weight: .medium))
                                    .padding(.horizontal, 14).frame(height: 48)
                                    .foregroundStyle(Theme.background)
                                    .background(Theme.accent, in: Capsule())
                            }
                            settingsButton
                        }
                        Button(action: toggleFollow) {
                            Image(systemName: follow ? "location.fill" : "location")
                                .font(.system(size: 20)).frame(width: 48, height: 48)
                                .foregroundStyle(follow ? Theme.accent : Theme.ink)
                                .background(Theme.surface, in: Circle())
                        }
                        .accessibilityLabel(follow ? "Stop following location" : "Follow my location")
                        rainButton
                    }
                }
                .padding(12)
            }
            if privacy.activeRoute != nil { routeSummary.padding(.horizontal, 12) }
        }
        .padding(8)
        .foregroundStyle(Theme.ink)
        .background(Theme.background)
    }

    private var mapCanvas: some View {
        CheckInMapCanvas(camera: camera, viewport: viewport, follow: $follow,
            grid: grid, projectedCell: projectedCell, privacy: privacy, navigationRoute: guidance.route,
            driveMode: navigation.driveMode,
            rainScan: showRain ? rainScan : nil,
            driveBarTop: destinationTop.map { $0 - driveMapTop },
            location: liveLocation.fix?.isRecordable() == true ? currentDrivePoint : nil,
            accessibilityLabel: mapAccessLabel) { cell, point in
                cellTap = CGRect(origin: point, size: CGSize(width: 1, height: 1))
                selectedCell = cell
            }
    }

    private var driveLayout: some View {
        ZStack {
            // The map extends under the safe areas, while the controls do not.
            mapCanvas
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named("drive")).minY }) {
                    driveMapTop = $0
                }
                .ignoresSafeArea()
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 6) {
                    checkInRing
                    Spacer(minLength: 0)
                    DriveSpeedHUD(speed: roadMonitor.speed, limit: roadMonitor.limit,
                                  source: roadMonitor.currentReading?.source)
                    Spacer(minLength: 0)
                    VStack(spacing: 4) {
                        settingsButton
                        Button { navigation.driveMode = false } label: {
                            Text("Exit").font(Theme.font(13, weight: .medium))
                                .frame(width: 48, height: 30).background(Theme.surface, in: Capsule())
                        }
                        .accessibilityLabel("Exit drive mode")
                    }
                }
                Spacer(minLength: 20)
                if !cameraAlerts.message.isEmpty {
                    Label(cameraAlerts.message, systemImage: "camera.fill")
                        .font(Theme.font(16, weight: .medium))
                        .padding(14).frame(maxWidth: .infinity)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityAddTraits(.updatesFrequently)
                }
                HStack {
                    rainButton
                    Spacer()
                    Button { follow = true; followLatestLocation(); tracker.refreshMapLocation() } label: {
                        Label("Recenter", systemImage: "location.fill")
                            .font(Theme.font(15, weight: .medium)).padding(14)
                            .background(Theme.surface, in: Capsule())
                    }
                }
                driveDestinationBar
                    .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named("drive")).minY }) {
                        destinationTop = $0
                    }
                MapDataCredit()
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
            .foregroundStyle(Theme.ink)
        }
        .coordinateSpace(name: "drive")
    }

    private var driveDestinationBar: some View {
        VStack(alignment: .leading, spacing: guidance.active ? 8 : 12) {
            if guidance.active {
                navigationDetails
            } else {
                Button { showRoutes = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                        Text(privacy.to.isEmpty ? "Where to?" : privacy.to).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up")
                    }
                    .font(Theme.font(18, weight: .medium))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Search destinations and navigation")
                if privacy.activeRoute != nil { routeSummary }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, guidance.active ? 12 : 16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20))
    }

    private var checkInRing: some View {
        TimelineView(.periodic(from: tracker.checkInCadenceAnchor ?? .now, by: 1)) { _ in
            // A new fix can arrive between ticks. Use the same instant for both
            // the ring and projection, and only update the map on cell changes.
            let now = Date()
            let anchor = tracker.checkInCadenceAnchor
            let interval = tracker.intervalMinutes
            let timer = CheckInTimerState(anchor: anchor, intervalMinutes: interval, now: now)
            let countdown = navigation.driveMode ? timer.countdown :
                timer.mapCountdown(trackingEnabled: tracker.trackingEnabled, locationAuthorized: tracker.locationAuthorized)
            let preview = projectedCheckIn(timer: timer, now: now)
            Button { tracker.checkInNow() } label: {
                ZStack {
                    Circle().stroke(Theme.line, lineWidth: 5)
                    Circle().trim(from: 0, to: timer.progress)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(countdown.text)
                        .font(Theme.font(20, weight: .medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.55)
                        .padding(.horizontal, 6)
                    if tracker.checkingIn {
                        ProgressView().controlSize(.mini).tint(Theme.ink).offset(y: 20)
                    }
                }
                .frame(width: 66, height: 66).padding(8)
                .background(Theme.surface, in: Circle())
            }
            .disabled(tracker.checkingIn)
            .onChange(of: preview, initial: true) { _, cell in projectedCell = cell }
            .accessibilityLabel("\(checkInCount) saved check-ins. \(countdown.accessibility). Tap to check in now.")
        }
    }

    private func projectedCheckIn(timer: CheckInTimerState, now: Date) -> HeatCell? {
        guard tracker.trackingEnabled, navigation.driveMode, scenePhase == .active,
              let point = guidance.checkInProjection(fix: liveLocation.fix, timer: timer, now: now,
                                                     roadAhead: roadMonitor.roadAhead) else { return nil }
        return HeatCell(latitude: point.lat, longitude: point.lon)
    }

    private var settingsButton: some View {
        Button { showSettings = true } label: {
            Image(systemName: "gearshape.fill").font(.system(size: 20))
                .frame(width: 48, height: 48).background(Theme.surface, in: Circle())
        }
        .accessibilityLabel("Map settings")
    }

    private var rainButton: some View {
        Button { showRain.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: showRain ? "cloud.rain.fill" : "cloud.rain")
                    .font(.system(size: 21))
                if showRain {
                    if let rainScan {
                        Text(rainScan.date, style: .time).monospacedDigit()
                    } else if radarUnavailable {
                        Text("Unavailable")
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .font(Theme.font(12, weight: .medium))
            .padding(.horizontal, showRain ? 12 : 0)
            .frame(minWidth: 48, minHeight: 48)
            .foregroundStyle(showRain ? Theme.background : Theme.ink)
            .background(showRain ? Theme.accent : Theme.surface, in: Capsule())
        }
        .accessibilityLabel(showRain ? "Hide rain radar" : "Show rain radar")
        .accessibilityValue(showRain ? (rainScan?.date.formatted(date: .omitted, time: .shortened)
                                       ?? (radarUnavailable ? "Unavailable" : "Loading")) : "Off")
    }

    @ViewBuilder
    private var routeSummary: some View {
        if guidance.active {
            navigationDetails
        } else if let route = privacy.activeRoute {
            HStack {
                Button("\(route.miles, specifier: "%.1f") mi · \(Int(ceil(speedProfile.estimatedSeconds(for: route) / 60))) min · Directions") {
                    showRoutes = true
                }
                Spacer()
                CapsuleButton(title: "Go", filled: true, action: startNavigation)
            }
            .font(Theme.font(14))
            if !guidance.status.isEmpty { Text(guidance.status).font(Theme.font(12)) }
            if route.isFallback {
                Text(route.fallbackSummary).font(Theme.font(12)).foregroundStyle(Theme.danger)
            }
        }
    }

    private func toggleFollow() {
        if guidance.active { follow = true; followLatestLocation(); return }
        if follow {
            follow = false
            if let region = viewport.region { camera.position = .region(region) }
        } else {
            follow = true
            followLatestLocation()
            tracker.refreshMapLocation()
        }
    }

    private func appeared() {
        privacy.monitorCameras = navigation.driveMode
        privacy.nearby(currentDrivePoint)
        tracker.setMapVisible(true)
        if navigation.driveMode, !guidance.active {
            roadMonitor.setLookAheadSeconds(DriveFollowCamera.lookAheadSeconds)
        }
        updateDrivingLocation()
        applyFocusIfNeeded()
        if follow {
            followLatestLocation()
            tracker.refreshMapLocation()
        }
    }

    private func fitActiveRoute() {
        if guidance.active { if follow { followLatestLocation() }; return }
        guard let route = privacy.activeRoute else { return }
        camera.stop()
        follow = false
        let rect = route.shape.reduce(MKMapRect.null) { rect, point in
            let projected = MKMapPoint(point.coordinate)
            return rect.union(MKMapRect(x: projected.x, y: projected.y, width: 1, height: 1))
        }
        camera.position = .rect(rect.insetBy(dx: -rect.width * 0.15, dy: -rect.height * 0.15))
    }

    private var mapAccessLabel: String {
        checkInCount == 1 ? "1 location check-in" : "\(checkInCount) location check-ins"
    }

    // A straight-down region fit hides the sides of nearby buildings.
    // Keep route overviews separate so the entire route still fits.
    private func showNeighborhood(at center: CLLocationCoordinate2D) {
        camera.position = .camera(MapCamera(centerCoordinate: center, distance: 800, heading: 0, pitch: 44))
    }

    private func followLatestLocation() {
        if navigation.driveMode || guidance.active {
            if let fix = liveLocation.fix { followDrive(fix) }
            return
        }
        camera.stop()
        if let fix = liveLocation.fix,
           fix.latitude >= -90, fix.latitude <= 90,
           fix.longitude >= -180, fix.longitude <= 180 {
            showNeighborhood(at: CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude))
        } else {
            camera.position = .automatic
        }
    }

    private func followDrive(_ fix: LocationFix) {
        let now = Date()
        let age = now.timeIntervalSince(fix.timestamp)
        let preview = guidance.active ? guidance.cameraPreview(fix: fix, roadAhead: nil)
            : roadMonitor.cameraPreview(for: fix)
        guard scenePhase == .active, navigation.screen == .map,
              (-2...10).contains(age),
              preview?.trackedSpeed != nil || (fix.isRecordable(now: now) && fix.accuracy <= 35) else {
            camera.stop()
            return
        }
        let user = DrivePoint(lat: fix.latitude, lon: fix.longitude)
        let heading = guidance.active && !guidance.arrived ? guidance.heading : driveHeading
        let target = DriveFollowCamera.pose(user: preview?.point(0) ?? user, ahead: preview?.target,
                                            fallbackHeading: heading, speed: preview?.trackedSpeed ?? fix.speed)
        camera.follow(target, preview: preview, fix: fix, age: age, current: viewport.camera)
    }

    private var navigationDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if guidance.arrived {
                    Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(Theme.accent)
                } else {
                    Text(nextTurnDistance)
                        .font(Theme.font(18, weight: .bold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .frame(width: 76, height: 44)
                        .foregroundStyle(Theme.background)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12))
                }
                Text(guidance.instruction)
                    .font(Theme.font(20, weight: .medium))
                    .lineLimit(3).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 10) {
                Button { showRoutes = true } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "flag.checkered").foregroundStyle(Theme.accent)
                            Text(privacy.to).font(Theme.font(16, weight: .medium)).lineLimit(1)
                            Image(systemName: "chevron.up").font(.caption2).foregroundStyle(Theme.muted)
                        }
                        if !guidance.arrived { tripEstimate }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open destination and route details")
                Button(action: stopNavigation) {
                    Text("End").font(Theme.font(16, weight: .medium))
                        .frame(width: 60, height: 44)
                        .foregroundStyle(Theme.danger)
                        .background(Theme.danger.opacity(0.12), in: Capsule())
                }
                .accessibilityLabel("End navigation")
            }
            if !guidance.status.isEmpty {
                Text(guidance.status).font(Theme.font(12)).foregroundStyle(Theme.accent)
            }
        }
    }

    private var nextTurnDistance: String {
        let meters = guidance.turnMeters
        if meters < 160 { return "\(Int((meters * 3.28084 / 10).rounded()) * 10) ft" }
        return String(format: "%.1f mi", meters / 1609.344)
    }

    private var tripEstimate: some View {
        let arrival = Date().addingTimeInterval(guidance.remainingSeconds)
        return HStack(spacing: 6) {
            Text("ETA \(arrival, style: .time)").foregroundStyle(Theme.accent)
                .layoutPriority(1)
            Text("· \(Int(ceil(guidance.remainingSeconds / 60))) min · \(guidance.remainingMeters / 1609.344, specifier: "%.1f") mi")
                .foregroundStyle(Theme.ink)
        }
        .font(Theme.font(14, weight: .medium)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.8)
    }

    private func startNavigation() {
        guard let route = privacy.activeRoute else { return }
        guard guidance.start(route: route, points: privacy.points, options: privacy.activeOptions, fix: liveLocation.fix) else {
            privacy.routeStatus = guidance.status
            tracker.refreshMapLocation(); return
        }
        showRoutes = false; navigation.driveMode = true; follow = true
        roadMonitor.setLookAheadSeconds(nil)
        roadMonitor.suspend(); updateRoadSpeed()
        updateDrivingLocation()
        followLatestLocation()
    }

    private func stopNavigation() {
        guidance.stop(); updateDrivingLocation()
        if navigation.driveMode {
            roadMonitor.setLookAheadSeconds(DriveFollowCamera.lookAheadSeconds)
            follow = true; followLatestLocation()
        }
        else { fitActiveRoute() }
    }

    private func updateDrivingLocation() {
        tracker.setNavigationActive(scenePhase == .active && navigation.screen == .map
            && (navigation.driveMode || (guidance.active && !guidance.arrived)))
    }

    private func updateRoadSpeed() {
        guard (navigation.driveMode || guidance.active), navigation.screen == .map, scenePhase == .active,
              let fix = liveLocation.fix else { return }
        roadMonitor.update(fix, plannedRoad: guidance.currentRoad, allowCruise: guidance.allowsCruiseLearning)
    }

    private func updateDriveCameraAlerts() {
        guard navigation.driveMode, navigation.screen == .map, scenePhase == .active, let fix = liveLocation.fix else { return }
        if let course = fix.course, course.isFinite, course >= 0, course < 360, (fix.speed ?? 0) >= 2 {
            let change = (course - driveHeading + 540).truncatingRemainder(dividingBy: 360) - 180
            driveHeading = (driveHeading + change * 0.6 + 360).truncatingRemainder(dividingBy: 360)
        }
        cameraAlerts.update(fix, cameras: privacy.cameras,
            pathAhead: guidance.cameraLookAhead(meters: DriveCameraEncounterDetector.warningDistance(speed: fix.speed)), soundEnabled: cameraSounds)
    }

    private func applyFocusIfNeeded() {
        guard let focus = navigation.mapFocus, focus.token != appliedToken else { return }
        appliedToken = focus.token
        camera.stop()
        follow = false
        showNeighborhood(at: CLLocationCoordinate2D(latitude: focus.latitude, longitude: focus.longitude))
    }
}

private struct CheckInCellPopup: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var tracker: LocationTracker
    @State private var confirmClear = false
    @State private var clearFailed = false
    let checkIns: [JournalEntry]

    private var title: String {
        checkIns.count == 1 ? "1 check-in" : "\(checkIns.count) check-ins"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(Theme.font(17, weight: .medium))
                Spacer()
                Button("Done") { dismiss() }.foregroundStyle(Theme.accent)
            }
            Divider().overlay(Theme.line)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(checkIns, id: \.id) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.occurredAt, format: .dateTime.weekday(.wide).month(.abbreviated).day().year())
                            Text(entry.occurredAt, style: .time).foregroundStyle(Theme.accent)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(height: CGFloat(min(4, checkIns.count)) * 52)
            .scrollBounceBehavior(.basedOnSize)
            Divider().overlay(Theme.line)
            Button("Clear this cell", role: .destructive) { confirmClear = true }
                .foregroundStyle(Theme.danger)
                .confirmationDialog("Clear \(title) in this cell?", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear this cell", role: .destructive, action: clear)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("These check-ins are removed from the journal.")
                }
        }
        .font(Theme.font(16))
        .foregroundStyle(Theme.ink)
        .padding(16)
        .frame(width: 280)
        .alert("Unable to clear check-ins", isPresented: $clearFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func clear() {
        for entry in checkIns { context.delete(entry) }
        do {
            try context.save()
            tracker.reloadSavedCheckIn()
            dismiss()
        } catch {
            clearFailed = true
        }
    }
}

struct CheckInGrid {
    let id = UUID()
    let cells: [HeatCell]
    let points: [DrivePoint]

    init(cells: [HeatCell], points: [DrivePoint] = []) {
        self.cells = cells
        self.points = points
    }

    static func make(from entries: [JournalEntry]) -> CheckInGrid {
        var buckets: [HeatCell.ID: HeatCell] = [:]
        var points: [DrivePoint] = []
        points.reserveCapacity(entries.count)
        for entry in entries {
            guard let latitude = entry.latitude, let longitude = entry.longitude else { continue }
            let cell = HeatCell(latitude: latitude, longitude: longitude)
            buckets[cell.id, default: cell].count += 1
            // Keep the original coordinates for points on opposite sides of a border.
            points.append(DrivePoint(lat: latitude, lon: longitude))
        }
        return CheckInGrid(cells: Array(buckets.values), points: points)
    }
}

struct HeatCell: Identifiable, Equatable {
    /// Half the save-policy cell on each side, so one policy cell is four map cells.
    static let degrees = LocationGridCell.degrees / 2
    static let maximumShadeCount = 100

    struct ID: Hashable {
        let row: Int
        let column: Int

        init(latitude: Double, longitude: Double) {
            row = Int((latitude / HeatCell.degrees).rounded(.down))
            column = Int((longitude / HeatCell.degrees).rounded(.down))
        }
    }

    let id: ID
    var south: Double { Double(id.row) * Self.degrees }
    var west: Double { Double(id.column) * Self.degrees }
    var north: Double { Double(id.row + 1) * Self.degrees }
    var east: Double { Double(id.column + 1) * Self.degrees }
    var count = 0

    init(latitude: Double, longitude: Double) {
        id = ID(latitude: latitude, longitude: longitude)
    }

    var coordinates: [CLLocationCoordinate2D] {
        [
            CLLocationCoordinate2D(latitude: south, longitude: west),
            CLLocationCoordinate2D(latitude: south, longitude: east),
            CLLocationCoordinate2D(latitude: north, longitude: east),
            CLLocationCoordinate2D(latitude: north, longitude: west),
        ]
    }

    func contains(latitude: Double, longitude: Double) -> Bool {
        guard latitude >= -90, latitude <= 90, longitude >= -180, longitude <= 180 else { return false }
        return id == ID(latitude: latitude, longitude: longitude)
    }

    func checkIns(in entries: [JournalEntry]) -> [JournalEntry] {
        entries.filter { entry in
            guard entry.isLocationCheckIn,
                  let latitude = entry.latitude, let longitude = entry.longitude else { return false }
            return contains(latitude: latitude, longitude: longitude)
        }.sorted { $0.occurredAt > $1.occurredAt }
    }

    static func make(from entries: [JournalEntry]) -> [HeatCell] {
        CheckInGrid.make(from: entries).cells
    }

    private static func mix(count: Int) -> Double {
        min(1, max(0, Double(count - 1) / Double(maximumShadeCount - 1)))
    }

    static func rgb(count: Int) -> MapRGB {
        let mix = mix(count: count)
        return MapRGB(
            red: 214 + (192 - 214) * mix,
            green: 236 + (48 - 236) * mix,
            blue: 196 + (42 - 196) * mix
        )
    }

    /// Visits darken the cell color, and denser cells are also more opaque.
    static func opacity(count: Int) -> Double {
        0.35 + 0.55 * min(1, Double(max(count, 1)) / 12)
    }
}
