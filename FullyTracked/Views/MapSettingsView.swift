import SwiftUI

struct MapSettingsView: View {
    @ObservedObject var model: PrivacyMapModel
    @ObservedObject var guidance: DriveNavigation
    @ObservedObject var roadMonitor: DriveRoadMonitor
    @Binding var driveMode: Bool
    var current: DrivePoint?
    @AppStorage("drive.cameraSounds.v1") private var cameraSounds = true
    @ObservedObject private var speedProfile = DriveSpeedProfile.shared
    @ObservedObject private var roadMaps = OfflineRoadMaps.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Driving") {
                    Toggle("Drive mode", isOn: $driveMode)
                    Text("The teal 30 and violet 60 spheres show up to 30 and 60 seconds ahead. A pause symbol appears when both reach the next turn or the end of the known road.")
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
                    Button("Refresh cameras now") { model.nearby(current, force: true) }
                    Text("Nearby cameras refresh as you move and every ten minutes while the map is open. US and Canadian camera data refreshes hourly online. The download time shows when this phone saved the data. Crowdsourced maps can miss new cameras. Camera zones estimate 80 m reach and 70° spread. Unknown headings use a circular zone.")
                        .font(.footnote)
                    Link("Check camera coverage on DeFlock", destination: URL(string: "https://deflock.org")!)
                }
                Section("Speed limits") {
                    Text(roadMonitor.status).font(.footnote)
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
                    Text("Your speed and posted limits are read during route navigation and free drive. Accurate moving readings teach your average difference from the limit for each road type, and these averages adjust arrival estimates. Only aggregate averages are saved on this phone.").font(.footnote)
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
                    Link("OpenStreetMap contributors · ODbL", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Text("Place search uses Apple and requires internet. Routes run on this iPhone using downloaded roads and are not saved to the journal.").font(.footnote)
                }
            }
            .navigationTitle("Map settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: roadMaps.activeID) { _, _ in model.invalidate(clearPoints: true); roadMonitor.suspend() }
        }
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
