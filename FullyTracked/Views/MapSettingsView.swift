import SwiftUI

struct MapSettingsView: View {
    @ObservedObject var model: PrivacyMapModel
    @ObservedObject var guidance: DriveNavigation
    @ObservedObject var roadMonitor: DriveRoadMonitor
    @Binding var driveMode: Bool
    var current: DrivePoint?
    @AppStorage("drive.cameraSounds.v1") private var cameraSounds = true
    @AppStorage("map.rain") private var showRain = false
    @AppStorage("drive.weatherEstimates") private var useWeather = true
    @AppStorage(LiveSpeedLimits.preference) private var onlineLimits = true
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var speedProfile = DriveSpeedProfile.shared
    @ObservedObject private var roadMaps = OfflineRoadMaps.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Check-ins") {
                    Text(tracker.statusLine).font(.footnote)
                    if !tracker.lastEvent.isEmpty { Text(tracker.lastEvent).font(.footnote) }
                    Text("Tap the countdown to check in now. On the regular map, GPS… means a check is waiting for a location. Tap a cell at street zoom to see check-in dates and times or clear the cell. Darker counties and states have more check-ins.").font(.footnote)
                }
                weatherSettings
                Section("Driving") {
                    Toggle("Drive mode", isOn: $driveMode)
                    Text("Green shows 30 seconds ahead and violet shows 60. At a turn or fork the spheres wait, shifting through the rainbow toward red as you approach.")
                        .font(.footnote)
                    Toggle("Spoken directions", isOn: $guidance.voiceEnabled)
                    Toggle("Camera warning and shutter sounds", isOn: $cameraSounds)
                    Text("A chime warns of a mapped camera ahead. A shutter sound means you entered its approximate mapped zone; actual capture cannot be detected. Alerts work even when camera markers are hidden.")
                        .font(.footnote)
                }
                Section("Routing preferences") {
                    Toggle("Avoid toll roads", isOn: optionBinding(\.avoidTolls))
                    Toggle("Avoid dirt roads", isOn: optionBinding(\.avoidDirt))
                    Stepper("Be reasonable: \(model.options.cameraPenaltyMiles, specifier: "%.1f") mi per camera", value: penaltyBinding, in: 0...20, step: 0.5)
                    Text("Destination search compares three policies: fewest cameras, Be reasonable, and ignore cameras. Road preferences apply to all three. Be reasonable minimizes route miles + mapped cameras × your miles-per-camera penalty. Arrival estimates still show driving time.")
                        .font(.footnote)
                    NavigationLink("Road maps") { OfflineRoadMapsView() }
                    Text(roadMaps.activeName.map { "Selected region: \($0)" } ?? "Download a road region to plan routes on this iPhone.")
                        .font(.footnote)
                }
                Section("Nearby cameras") {
                    Toggle("Show mapped ALPR cameras", isOn: $model.showCameras)
                        .onChange(of: model.showCameras) { _, _ in model.nearby(current) }
                    Toggle("Show camera aim cones", isOn: $model.showCameraAim)
                    Picker("Radius", selection: $model.radiusMiles) {
                        Text("2 miles").tag(2)
                        Text("5 miles").tag(5)
                        Text("10 miles").tag(10)
                    }
                    .onChange(of: model.radiusMiles) { _, _ in model.nearby(current) }
                    Text(model.cameraStatus).font(.footnote)
                    if model.showCameras && model.showCameraAim { Text(model.cameraAimStatus).font(.footnote) }
                    Button("Refresh cameras now") { model.nearby(current, force: true) }
                    Text("Nearby cameras refresh as you move and every ten minutes while the map is open. US and Canadian camera data refreshes hourly online. The download time shows when this phone saved the data. Crowdsourced maps can miss new cameras. Camera zones estimate 80 m reach and 70° spread. Unknown headings use a circular zone.")
                        .font(.footnote)
                    Link("Check camera coverage on DeFlock", destination: URL(string: "https://deflock.org")!)
                }
                Section("Speed limits") {
                    Text(roadMonitor.status).font(.footnote)
                    Toggle("Look up missing limits online", isOn: $onlineLimits)
                        .onChange(of: onlineLimits) { _, enabled in
                            if !enabled { Task { await LiveSpeedLimits.shared.cancelDownloads() } }
                        }
                    Text("When a limit is missing, Drive requests a small map area from Esri and U.S. DOT. Your approximate area is visible to those services. Matching happens on this phone. Cached roads work offline for up to 30 days.").font(.footnote)
                    Button("Clear cached speed areas") {
                        Task { await LiveSpeedLimits.shared.clear() }
                    }
                    Link("OpenStreetMap highways via Esri", destination: URL(string: "https://www.arcgis.com/home/item.html?id=7afec250e02845868db89c83949a672f")!)
                    if let reading = roadMonitor.currentReading, let key = reading.correctionKey,
                       (roadMonitor.speed ?? .infinity) < 1, abs(reading.timestamp.timeIntervalSinceNow) < 30 {
                        Menu("Save posted limit for this direction") {
                            ForEach(Array(stride(from: 5, through: 85, by: 5)), id: \.self) { mph in
                                Button("\(mph) mph") { roadMonitor.saveLimit(mph, key: key) }
                            }
                            if reading.source == .saved {
                                Button("Forget limit", role: .destructive) { roadMonitor.saveLimit(nil, key: key) }
                            }
                        }
                    }
                    Text("When stopped on a matched road without a mapped sign, you can save a posted limit for that segment and direction. It stays on this phone and expires when the road map changes.").font(.footnote)
                    Text("OSM and Overture show mapped limits. FHWA shows a daytime section limit. Gold estimates use Alabama road details or building density. They never trigger speed warnings or affect ETA. Always follow posted signs.").font(.footnote)
                }
                Section("Learned driving speeds") {
                    if let route = guidance.route, !route.roadMetadataStatus.isEmpty { Text(route.roadMetadataStatus).font(.footnote) }
                    Text("Drive learns your difference from posted limits by road type, daylight and precipitation. When the limit is missing, Drive saves your average moving speed separately for arrival estimates. Only averages and sample durations are saved on this phone.").font(.footnote)
                    ForEach(DriveRoadKind.allCases, id: \.self) { kind in
                        DisclosureGroup {
                            LabeledContent("Without a mapped limit", value: cruiseSpeed(kind) ?? "—")
                            ForEach(DriveSpeedProfile.Context.allCases, id: \.self) { context in
                                LabeledContent(context.rawValue, value: difference(context.key(kind)))
                            }
                        } label: {
                            LabeledContent(kind.title, value: speedProfile.averages[kind.rawValue] == nil
                                ? (cruiseSpeed(kind).map { "Avg \($0)" } ?? "—") : difference(kind.rawValue))
                        }
                    }
                    Button("Reset learned speeds", role: .destructive) { speedProfile.reset() }
                }
                Section {
                    Link("OpenStreetMap contributors · ODbL", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Text("Place search uses Apple and requires internet. Routes run on this iPhone using downloaded roads and are not saved to the journal.").font(.footnote)
                }
            }
            .navigationTitle("Map settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: roadMaps.activeID) { _, _ in model.invalidate(clearPoints: true); roadMonitor.suspend() }
        }
    }

    private var weatherSettings: some View {
        Section("Weather") {
            Toggle("Show rain radar", isOn: $showRain)
            Text("The cloud button shows the latest US precipitation scan in local time. Blue through red indicates increasing precipitation. Gray means coverage is missing. Radar can include snow or ice.").font(.footnote)
            Link("NOAA MRMS via Iowa Environmental Mesonet", destination: URL(string: "https://mesonet.agron.iastate.edu/ogc/")!)
            Toggle("Use weather for driving estimates", isOn: $useWeather)
            Text("Drive can use radar even when the overlay is hidden. For hourly forecasts, it requests areas along the route from Apple Weather, rounded to a tenth of a degree. Day and night work offline.").font(.footnote)
            WeatherAttributionView()
        }
    }

    private func cruiseSpeed(_ kind: DriveRoadKind) -> String? {
        guard let sample = speedProfile.cruising[kind.rawValue] else { return nil }
        return String(format: "%.1f mph", sample.speed / 0.44704)
    }

    private func difference(_ key: String) -> String {
        guard let average = speedProfile.averages[key] else { return "—" }
        return String(format: "%+.1f mph", average.delta * 2.23694)
    }

    private func optionBinding(_ keyPath: WritableKeyPath<DriveOptions, Bool>) -> Binding<Bool> {
        Binding(get: { model.options[keyPath: keyPath] }, set: { value in
            var options = model.options; options[keyPath: keyPath] = value
            model.editOptions(options)
        })
    }

    private var penaltyBinding: Binding<Double> {
        Binding(get: { model.options.cameraPenaltyMiles }, set: { value in
            var options = model.options; options.cameraPenaltyMiles = value
            model.editOptions(options)
        })
    }
}
