import CoreLocation
import MapKit
import SwiftUI

struct PrivacyRoutePanel: View {
    @ObservedObject var model: PrivacyMapModel
    @ObservedObject private var roadMaps = OfflineRoadMaps.shared
    var current: DrivePoint?
    var go: () -> Void = {}
    @ObservedObject private var speedProfile = DriveSpeedProfile.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedAddress: RouteAddressField?
    @StateObject private var fromSearch = RoutePlaceSearchModel()
    @StateObject private var toSearch = RoutePlaceSearchModel()
    @ObservedObject private var recentPlaces = RouteRecentPlaces.shared

    var body: some View {
        NavigationStack {
            Form {
                Section("On-device routing") {
                    NavigationLink("Road maps") { OfflineRoadMapsView() }
                    Text(roadMaps.activeName.map { "Selected region: \($0)" } ?? "Download a road region to plan routes on this iPhone.")
                        .font(.footnote)
                }
                Section("Nearby cameras") {
                    Toggle("Show mapped ALPR cameras", isOn: $model.showCameras)
                        .onChange(of: model.showCameras) { _, _ in model.nearby(current, force: true) }
                    Toggle("Show camera aim cones", isOn: $model.showCameraAim)
                    Picker("Radius", selection: $model.radiusMiles) {
                        Text("2 miles").tag(2)
                        Text("5 miles").tag(5)
                        Text("10 miles").tag(10)
                    }
                    .onChange(of: model.radiusMiles) { _, _ in model.nearby(current, force: true) }
                    Text(model.cameraStatus).font(.footnote)
                    Button("Refresh cameras") { model.nearby(current, force: true) }
                    Text("Cones show the same approximate 80 m reach and 70° spread used for routing. Unknown headings keep a camera marker and use a full circular avoidance zone. Actual visibility varies. Direction details load for the viewed area and are saved on this phone.")
                        .font(.footnote)
                }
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
                    Toggle("Avoid known cameras", isOn: optionBinding(\.avoidCameras))
                    if model.options.avoidCameras {
                        Toggle("Be reasonable", isOn: optionBinding(\.reasonableCameraAvoidance))
                        if model.options.reasonableCameraAvoidance {
                            Stepper("Camera penalty: \(model.options.cameraPenaltyMinutes) min each", value: penaltyBinding, in: 0...60)
                            Text("Choose the lowest score: driving time + this penalty for each mapped camera. The ETA remains the actual driving time. Toll and dirt-road preferences still apply.").font(.footnote)
                        }
                    }
                    Toggle("Avoid toll roads", isOn: optionBinding(\.avoidTolls))
                    Toggle("Avoid dirt roads", isOn: optionBinding(\.avoidDirt))
                    Button(model.busy ? "Finding route…" : "Find route") {
                        focusedAddress = nil
                        model.find(current: current)
                    }
                        .disabled(model.busy || fromSearch.selecting || toSearch.selecting || roadMaps.activeName == nil || model.to.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Reverse / return route") {
                        focusedAddress = nil
                        model.reverse(current: current)
                    }
                        .disabled(model.busy || fromSearch.selecting || toSearch.selecting || roadMaps.activeName == nil || model.to.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Clear route") { model.invalidate(clearPoints: true); model.routeStatus = "Route cleared." }
                    if !model.routeStatus.isEmpty { Text(model.routeStatus).font(.footnote) }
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
                                        Text("\(route.miles, specifier: "%.1f") mi · \(Int(ceil(speedProfile.estimatedSeconds(for: route) / 60))) min")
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
                Section("Learned driving speeds") {
                    Text("Arrival estimates learn your average difference from posted limits by road type while navigating. Until learned, known limits are used. Roads without a mapped limit keep the router estimate. Only averages are saved on this phone.").font(.footnote)
                    ForEach(DriveRoadKind.allCases, id: \.self) { kind in
                        HStack {
                            Text(kind.title)
                            Spacer()
                            if let average = speedProfile.averages[kind.rawValue] {
                                Text(String(format: "%+.1f mph", average.delta * 2.23694))
                            } else { Text("Posted limit").foregroundStyle(Theme.muted) }
                        }
                    }
                    Button("Reset learned speeds", role: .destructive) { speedProfile.reset() }
                }
                Section {
                    Text("Camera coverage is crowdsourced and may be missing or outdated. Markers include Flock and other ALPR brands. Camera encounters use the displayed 80 m, 70° cones for mapped directions, and full circular zones when direction is unknown. Be reasonable can choose a route through cameras based on your time penalty. Cones illustrate approximate aim, not measured visibility. Toll and unpaved exclusions can allow access at route endpoints.")
                    Text("US/Canada camera data is downloaded from FlockHopper and saved on this phone. Place and address suggestions use Apple and need internet. The last five places are saved on this phone for quick selection. Route calculation uses downloaded roads on this iPhone. Planned routes are not saved in your journal.")
                    Link("OpenStreetMap contributors · ODbL", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Link("DeFlock camera mapping", destination: URL(string: "https://deflock.org")!)
                    Link("On-device engine: Valhalla Mobile", destination: URL(string: "https://github.com/Rallista/valhalla-mobile")!)
                }
                .font(.footnote)
            }
            .navigationTitle("Cameras & routes")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Map") { dismiss() } } }
            .onChange(of: model.activeRoute?.id) { _, routeID in
                guard routeID != nil else { return }
                focusedAddress = nil
                dismiss()
            }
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

    private func optionBinding(_ keyPath: WritableKeyPath<DriveOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { model.options[keyPath: keyPath] },
            set: { value in
                var options = model.options
                options[keyPath: keyPath] = value
                model.editOptions(options)
            }
        )
    }

    private var penaltyBinding: Binding<Int> {
        Binding(get: { model.options.cameraPenaltyMinutes }, set: { value in
            var options = model.options
            options.cameraPenaltyMinutes = value
            model.editOptions(options)
        })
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
