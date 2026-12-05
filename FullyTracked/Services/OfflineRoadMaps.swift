import Combine
import CryptoKit
import Foundation

struct OfflineRoadRegion: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var format: Int
    var engineVersion: String
    var version: String
    var bytes: Int64
    var sha256: String
    var url: URL
    /// west, south, east, north; coverage is ultimately checked by the road graph.
    var bounds: [Double]
    var builtAt: String
    var attribution: String

    var valid: Bool {
        let safeID = !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        return safeID && format == 1 && engineVersion == "3.9.2" && bytes > 0 && bytes < 2_000_000_000
            && sha256.count == 64 && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && url.scheme == "https" && bounds.count == 4 && bounds.allSatisfy(\.isFinite)
            && bounds[0] >= -180 && bounds[2] <= 180 && bounds[1] >= -90 && bounds[3] <= 90
            && bounds[0] < bounds[2] && bounds[1] < bounds[3]
    }

    func contains(_ point: DrivePoint) -> Bool {
        bounds.count == 4 && point.lon >= bounds[0] && point.lon <= bounds[2] && point.lat >= bounds[1] && point.lat <= bounds[3]
    }
}

enum OfflineRoadFiles {
    static let activeKey = "fully-tracked-active-road-region"
    static let catalogURL = URL(string: "https://github.com/walterfarrar/fully-tracked/releases/download/offline-road-maps/catalog.json")!

    static func directory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var folder = base.appendingPathComponent("RoadMaps", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder
    }

    static func installed() throws -> [OfflineRoadRegion] {
        let root = try directory()
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { url in
                guard let region = try? JSONDecoder().decode(OfflineRoadRegion.self, from: Data(contentsOf: url)), region.valid,
                      let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("\(region.id).tar").path),
                      (attributes[.size] as? NSNumber)?.int64Value == region.bytes else { return nil }
                return region
            }.sorted { $0.name < $1.name }
    }

    static func active() throws -> (OfflineRoadRegion, URL) {
        let selected = UserDefaults.standard.string(forKey: activeKey)
        guard let region = try installed().first(where: { $0.id == selected }) else {
            throw RoutingFailure("Download and select a road region in Drive → Road maps before planning a route.")
        }
        return (region, try directory().appendingPathComponent("\(region.id).tar"))
    }

    static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The download uses URLSession's file-backed API, never a map-sized Data buffer.
@MainActor
final class OfflineRoadMaps: ObservableObject {
    static let shared = OfflineRoadMaps()
    @Published private(set) var available: [OfflineRoadRegion] = []
    @Published private(set) var installed: [OfflineRoadRegion] = []
    @Published private(set) var activeID: String?
    @Published private(set) var downloadingID: String?
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var status = ""
    @Published private(set) var loadingCatalog = false
    private var downloadTask: Task<Void, Never>?

    init() { reloadInstalled() }

    var activeName: String? { installed.first { $0.id == activeID }?.name }

    func reloadInstalled() {
        installed = (try? OfflineRoadFiles.installed()) ?? []
        activeID = UserDefaults.standard.string(forKey: OfflineRoadFiles.activeKey)
    }

    func refreshCatalog() async {
        guard !loadingCatalog else { return }
        loadingCatalog = true
        defer { loadingCatalog = false }
        do {
            var request = URLRequest(url: OfflineRoadFiles.catalogURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 30
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingFailure("Road-map downloads are unavailable right now. Installed maps still work.") }
            struct Catalog: Decodable { var format: Int; var regions: [OfflineRoadRegion] }
            let catalog = try JSONDecoder().decode(Catalog.self, from: data)
            guard catalog.format == 1, catalog.regions.allSatisfy(\.valid), Set(catalog.regions.map(\.id)).count == catalog.regions.count else {
                throw RoutingFailure("The road-map catalog is incompatible. Installed maps still work.")
            }
            available = catalog.regions
            status = available.isEmpty ? "No road regions are available to download yet." : ""
        } catch { status = error.localizedDescription }
    }

    func download(_ region: OfflineRoadRegion) {
        guard downloadingID == nil, region.valid else { return }
        downloadingID = region.id; receivedBytes = 0; status = "Downloading \(region.name)…"
        downloadTask = Task {
            defer { downloadingID = nil; downloadTask = nil }
            do {
                let root = try OfflineRoadFiles.directory()
                let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
                if let capacity, capacity < region.bytes + 100_000_000 { throw RoutingFailure("Free up storage before downloading this road region.") }
                let session = URLSession(configuration: .default)
                defer { session.invalidateAndCancel() }
                var request = URLRequest(url: region.url); request.timeoutInterval = 3600
                let (temporary, response) = try await session.download(for: request, delegate: RoadDownloadProgress { count in
                    Task { @MainActor [weak self] in
                        guard self?.downloadingID == region.id else { return }
                        self?.receivedBytes = count
                    }
                })
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingFailure("The road-map download failed. Please retry.") }
                let size = try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber
                guard size?.int64Value == region.bytes else { throw RoutingFailure("The road-map download was incomplete. Please retry.") }
                status = "Verifying \(region.name)…"
                let checksum = try await Task.detached(priority: .utility) { try OfflineRoadFiles.hash(temporary) }.value
                try Task.checkCancellation()
                guard checksum == region.sha256 else { throw RoutingFailure("The road-map checksum did not match. Please retry.") }
                // Close any mmapped archive before replacement. The actor serializes
                // this operation with in-flight route calculations.
                await OnDeviceRouter.shared.close()
                let target = root.appendingPathComponent("\(region.id).tar")
                if FileManager.default.fileExists(atPath: target.path) {
                    _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
                } else { try FileManager.default.moveItem(at: temporary, to: target) }
                try JSONEncoder().encode(region).write(to: root.appendingPathComponent("\(region.id).json"), options: .atomic)
                UserDefaults.standard.set(region.id, forKey: OfflineRoadFiles.activeKey)
                reloadInstalled()
                status = "\(region.name) is ready. Saving camera data for offline use…"
                try await PrivacyRouting.prepareOfflineCameras()
                status = "\(region.name) and camera data are ready for on-device routing."
            } catch {
                if Task.isCancelled { status = "Download cancelled." }
                else { status = error.localizedDescription }
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func select(_ region: OfflineRoadRegion) {
        guard downloadingID == nil, installed.contains(where: { $0.id == region.id }) else { return }
        Task {
            await OnDeviceRouter.shared.close()
            UserDefaults.standard.set(region.id, forKey: OfflineRoadFiles.activeKey)
            reloadInstalled()
            status = "Using \(region.name)."
        }
    }

    func remove(_ region: OfflineRoadRegion) {
        guard downloadingID == nil, region.valid, installed.contains(where: { $0.id == region.id }) else { return }
        Task {
            do {
                await OnDeviceRouter.shared.close()
                let root = try OfflineRoadFiles.directory()
                try FileManager.default.removeItem(at: root.appendingPathComponent("\(region.id).tar"))
                try FileManager.default.removeItem(at: root.appendingPathComponent("\(region.id).json"))
                if activeID == region.id { UserDefaults.standard.removeObject(forKey: OfflineRoadFiles.activeKey) }
                reloadInstalled(); status = "Removed \(region.name) from this phone."
            } catch { status = error.localizedDescription }
        }
    }
}

private final class RoadDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let update: @Sendable (Int64) -> Void
    init(update: @escaping @Sendable (Int64) -> Void) { self.update = update }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) { update(totalBytesWritten) }
}
