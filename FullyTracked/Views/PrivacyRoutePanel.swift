import CoreLocation
import MapKit
import SwiftUI

struct PrivacyRoutePanel: View {
    @ObservedObject var model: PrivacyMapModel
    @ObservedObject private var roadMaps = OfflineRoadMaps.shared
    var current: DrivePoint?
    var go: () -> Void = {}
    var focusDestination = false
    @ObservedObject private var speedProfile = DriveSpeedProfile.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedAddress: RouteAddressField?
    @StateObject private var fromSearch = RoutePlaceSearchModel()
    @StateObject private var toSearch = RoutePlaceSearchModel()
    @ObservedObject private var recentPlaces = RouteRecentPlaces.shared

    var body: some View {
        NavigationStack {
            Form {
                Section("Plan a drive") {
                    RoutePlaceField(title: "From", text: Binding(get: { model.from }, set: model.editFrom),
                        field: .from, focus: $focusedAddress, near: current ?? model.toPlace?.point,
                        place: model.fromPlace, selected: model.chooseFrom, search: fromSearch, recents: recentPlaces)
                    Button("Use my location") {
                        focusedAddress = nil
                        model.editFrom("Current location")
                    }
                    RoutePlaceField(title: "To", text: Binding(get: { model.to }, set: model.editTo),
                        field: .to, focus: $focusedAddress, near: model.fromPlace?.point ?? current,
                        place: model.toPlace, selected: model.chooseTo, search: toSearch, recents: recentPlaces)
                    Button(model.busy ? "Comparing routes…" : "Compare three routes") {
                        focusedAddress = nil
                        model.find(current: current, compareCameraModes: true)
                    }
                        .disabled(model.busy || fromSearch.selecting || toSearch.selecting || roadMaps.activeName == nil || model.to.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Reverse / return route") {
                        focusedAddress = nil
                        model.reverse(current: current, compareCameraModes: true)
                    }
                        .disabled(model.busy || fromSearch.selecting || toSearch.selecting || roadMaps.activeName == nil || model.to.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Clear route") { model.invalidate(clearPoints: true); model.routeStatus = "Route cleared." }
                    if !model.routeStatus.isEmpty { Text(model.routeStatus).font(.footnote) }
                    if roadMaps.activeName == nil {
                        Text("Open Map settings → Road maps to download roads for your trip.").font(.footnote)
                    }
                    ForEach(DriveCameraStrategy.allCases) { strategy in
                        if let error = model.routeChoiceErrors[strategy] {
                            Text("\(strategy.title): \(error)").font(.footnote).foregroundStyle(Theme.danger)
                        }
                    }
                }
                if !model.routes.isEmpty {
                    Section("Routes") {
                        ForEach(Array(model.routes.enumerated()), id: \.element.id) { index, route in
                            Button {
                                model.selectRoute(index)
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        if let strategy = route.cameraStrategy { Text(strategy.title).font(.headline) }
                                        Text("\(route.miles, specifier: "%.1f") mi · \(Int(ceil(speedProfile.estimatedSeconds(for: route) / 60))) min")
                                        if route.cameraStrategy != .unrestricted {
                                            Text(route.cameraCoverageUnknown ? "Camera coverage unverified" : "\(route.cameraEncounters) mapped cameras")
                                                .font(.caption).foregroundStyle(Theme.muted)
                                        }
                                        if route.usesReasonableAvoidance { Text(route.cameraTradeoffSummary).font(.caption).foregroundStyle(Theme.muted) }
                                        if route.isFallback { Text(route.fallbackSummary).font(.caption).foregroundStyle(Theme.danger) }
                                    }
                                    Spacer()
                                    if index == model.selected { Image(systemName: "checkmark") }
                                }
                            }
                        }
                        Text("Choose a route to see it on the map. Drag a + handle to add a via point; drag A, B, or a numbered point to move it.").font(.footnote)
                    }
                }
                if let route = model.activeRoute {
                    Section("Directions") {
                        Button("Go — start navigation") { go() }.disabled(current == nil)
                        if route.usesReasonableAvoidance { Text(route.cameraTradeoffSummary).font(.footnote) }
                        if route.isFallback { Text(route.fallbackSummary).foregroundStyle(Theme.danger) }
                        else if route.roadWarning {
                            Text("The provider reports a toll or unpaved road on this route; review directions.").foregroundStyle(Theme.danger)
                        }
                        ForEach(Array(route.instructions.enumerated()), id: \.offset) { index, instruction in
                            Text("\(index + 1). \(instruction)")
                        }
                    }
                }
                Section {
                    Text("Camera coverage is crowdsourced and may be missing or outdated. Markers include Flock and other ALPR brands. Camera encounters use the displayed 80 m, 70° cones for mapped directions, and full circular zones when direction is unknown. Be reasonable balances route distance against your miles-per-camera penalty. Cones illustrate approximate aim, not measured visibility. Toll and unpaved exclusions can allow access at route endpoints.")
                    Text("US/Canada camera data is downloaded from FlockHopper and saved on this phone. Place and address suggestions use Apple and need internet. The last five places are saved on this phone for quick selection. Route calculation uses downloaded roads on this iPhone. Planned routes are not saved in your journal.")
                    Link("OpenStreetMap contributors · ODbL", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Link("DeFlock camera mapping", destination: URL(string: "https://deflock.org")!)
                    Link("On-device engine: Valhalla Mobile", destination: URL(string: "https://github.com/Rallista/valhalla-mobile")!)
                }
                .font(.footnote)
            }
            .navigationTitle("Destinations & routes")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Map") { dismiss() } } }
            .onAppear { if focusDestination && model.to.isEmpty { focusedAddress = .to } }
            .onChange(of: roadMaps.activeID) { _, _ in model.invalidate(clearPoints: true) }
            .onChange(of: model.from) { _, _ in updatePlaceSearches() }
            .onChange(of: model.to) { _, _ in updatePlaceSearches() }
            .onChange(of: model.fromPlace) { _, _ in updatePlaceSearches() }
            .onChange(of: focusedAddress) { _, _ in updatePlaceSearches() }
            .onDisappear { fromSearch.cancel(); toSearch.cancel() }
        }
    }

    private func updatePlaceSearches() {
        fromSearch.update(model.from, active: focusedAddress == .from && model.fromPlace?.title != model.from,
            near: current ?? model.toPlace?.point)
        toSearch.update(model.to, active: focusedAddress == .to && model.toPlace?.title != model.to,
            near: model.fromPlace?.point ?? current)
    }

}

struct RouteDragHandle: View {
    var label: String
    var begin: () -> Void
    var end: () -> Void
    var preview: (CGPoint) -> Void
    var remove: (() -> Void)?
    var move: (CGPoint) -> Void
    @State private var offset = CGSize.zero
    @State private var dragging = false

    var body: some View {
        Text(label)
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(.blue, in: Circle())
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .shadow(radius: 2)
            .contentShape(Circle())
            .offset(offset)
            .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("privacyRouteMap"))
                .onChanged { value in
                    if !dragging { dragging = true; begin() }
                    offset = value.translation
                    preview(CGPoint(x: value.translation.width, y: value.translation.height))
                }
                .onEnded { value in
                    move(CGPoint(x: value.translation.width, y: value.translation.height))
                    offset = .zero; dragging = false; end()
                })
            .onDisappear { if dragging { end() } }
            .contextMenu {
                if let remove { Button("Remove via point", role: .destructive, action: remove) }
            }
            .accessibilityLabel(label == "+" ? "Drag to add route via point" : "Drag route point \(label)")
    }
}
