import SwiftUI

struct OfflineRoadMapsView: View {
    @ObservedObject private var maps = OfflineRoadMaps.shared

    var body: some View {
        List {
            Section {
                Text("Download and select one region covering your trip for offline routing and available speed limits. Alabama’s FHWA speed limits are included with the app.")
                Text("Street lines, labels and buildings load separately over the internet. They may disappear without service, even in a downloaded region.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !maps.installed.isEmpty {
                Section("On this iPhone") {
                    ForEach(maps.installed) { region in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(region.name)
                                Spacer()
                                if maps.activeID == region.id { Label("Selected", systemImage: "checkmark.circle.fill").font(.caption) }
                            }
                            Text("\(ByteCountFormatter.string(fromByteCount: region.bytes, countStyle: .file)) · \(String(region.builtAt.prefix(10)))")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Use this region") { maps.select(region) }
                                    .disabled(maps.activeID == region.id || maps.downloadingID != nil)
                                Spacer()
                                Button("Remove", role: .destructive) { maps.remove(region) }
                                    .disabled(maps.downloadingID != nil)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            Section("Available regions") {
                if maps.loadingCatalog { ProgressView("Checking downloads…") }
                ForEach(maps.available) { region in
                    downloadRow(region)
                }
                Button("Refresh available regions") { Task { await maps.refreshCatalog() } }
                    .disabled(maps.loadingCatalog)
            }
            if let regionID = maps.downloadingID, let region = maps.available.first(where: { $0.id == regionID }) {
                Section("Downloading \(region.name)") {
                    ProgressView(value: min(1, Double(maps.receivedBytes) / Double(region.bytes)))
                    Text("\(ByteCountFormatter.string(fromByteCount: maps.receivedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: region.bytes, countStyle: .file))")
                        .font(.caption)
                    Button("Cancel download", role: .cancel) { maps.cancelDownload() }
                }
            }
            if !maps.status.isEmpty { Section { Text(maps.status).font(.footnote) } }
            Section {
                Text("Camera data is saved with the first map download. Refresh cameras while online to update it. Routes and GPS coordinates are processed on your phone. Address searches need internet.")
                Text("Road maps can be large. Wi-Fi is recommended. Keep the app open until the download finishes. Downloaded maps are excluded from iCloud backup and can be removed here.")
                Link("Road data © OpenStreetMap contributors · ODbL", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                Link("Extracts by Geofabrik", destination: URL(string: "https://download.geofabrik.de")!)
                Link("Routing engine: Valhalla Mobile", destination: URL(string: "https://github.com/Rallista/valhalla-mobile")!)
            }.font(.footnote)
        }
        .navigationTitle("Road maps")
        .task { await maps.refreshCatalog() }
    }

    private func downloadRow(_ region: OfflineRoadRegion) -> some View {
        let local = maps.installed.first { $0.id == region.id }
        let current = local?.sha256 == region.sha256
        return VStack(alignment: .leading, spacing: 6) {
            Text(region.name)
            Text("\(ByteCountFormatter.string(fromByteCount: region.bytes, countStyle: .file)) · \(String(region.builtAt.prefix(10)))")
                .font(.caption).foregroundStyle(.secondary)
            Button(current ? "Downloaded" : local == nil ? "Download region" : "Update region") { maps.download(region) }
                .disabled(current || maps.downloadingID != nil)
        }
        .padding(.vertical, 4)
    }
}
