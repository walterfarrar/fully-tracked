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

    var versionedFile: Bool?

    var filename: String { versionedFile == true ? "\(id)-\(sha256).tar" : "\(id).tar" }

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
                      let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(region.filename).path),
                      (attributes[.size] as? NSNumber)?.int64Value == region.bytes else { return nil }
                return region
            }.sorted { $0.name < $1.name }
    }

    static func active() throws -> (OfflineRoadRegion, URL) {
        let selected = UserDefaults.standard.string(forKey: activeKey)
        guard let region = try installed().first(where: { $0.id == selected }) else {
            throw RoutingFailure("Download and select a road region in Drive → Road maps before planning a route.")
        }
        return (region, try directory().appendingPathComponent(region.filename))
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
    @Published private(set) var speedPacks: [SpeedPack] = []
    @Published private(set) var installedSpeeds: [SpeedPack] = []
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var lastCheck = UserDefaults.standard.object(forKey: "roads.lastCheck") as? Date
    private var automatic = false
    private var downloadTask: Task<Void, Never>?

    private struct Catalog: Decodable {
        var format: Int
        var regions: [OfflineRoadRegion]
        var speedPacks: [SpeedPack]?

        static func decode(_ data: Data) throws -> Self {
            let value = try JSONDecoder().decode(Self.self, from: data)
            let packs = value.speedPacks ?? []
            guard value.format == 1, value.regions.allSatisfy(\.valid),
                  Set(value.regions.map(\.id)).count == value.regions.count,
                  Set(packs.map(\.id)).count == packs.count,
                  packs.allSatisfy({ $0.valid && $0.url?.scheme == "https" }) else {
                throw RoutingFailure("The road-map catalog is incompatible. Installed maps still work.")
            }
            return value
        }
    }

    init() {
        reloadInstalled()
        if let data = UserDefaults.standard.data(forKey: "roads.catalog"),
           let catalog = try? Catalog.decode(data) {
            available = catalog.regions
            speedPacks = catalog.speedPacks ?? []
        } else { lastCheck = nil }
    }

    var activeName: String? { installed.first { $0.id == activeID }?.name }

    func reloadInstalled() {
        installedSpeeds = SpeedPacks.shared.reload()
        installed = (try? OfflineRoadFiles.installed()) ?? []
        activeID = UserDefaults.standard.string(forKey: OfflineRoadFiles.activeKey)
    }

    @discardableResult
    func refreshCatalog() async -> Bool {
        guard !loadingCatalog else { return false }
        loadingCatalog = true
        defer { loadingCatalog = false }
        do {
            var request = URLRequest(url: OfflineRoadFiles.catalogURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 30
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RoutingFailure("Road-map downloads are unavailable right now. Installed maps still work.") }
            let catalog = try Catalog.decode(data)
            try Task.checkCancellation()
            available = catalog.regions
            speedPacks = catalog.speedPacks ?? []
            lastCheck = Date()
            UserDefaults.standard.set(data, forKey: "roads.catalog")
            UserDefaults.standard.set(lastCheck, forKey: "roads.lastCheck")
            status = available.isEmpty ? "No road regions are available to download yet." : ""
            return true
        } catch { status = error.localizedDescription; return false }
    }

    var speedUpdates: [SpeedPack] {
        speedPacks.filter { pack in
            let current = installedSpeeds.first { $0.id == pack.id }
            return current?.sha256 != pack.sha256 && (installedSpeeds.contains { $0.region == pack.region }
                || installed.contains { $0.id == pack.region })
        }
    }

    func checkForUpdates() async {
        guard downloadTask == nil, !loadingCatalog else { return }
        if Date().timeIntervalSince(lastCheck ?? .distantPast) >= 86400 {
            guard await refreshCatalog() else { return }
        }
        guard !Task.isCancelled, UserDefaults.standard.object(forKey: "roads.autoUpdate") as? Bool != false else { return }
        let changed = available.filter { candidate in
            installed.contains { $0.id == candidate.id && $0.sha256 != candidate.sha256 }
        }
        start(regions: changed, speeds: speedUpdates, automatic: true)
    }

    func download(_ region: OfflineRoadRegion) {
        let packs = speedPacks.filter { pack in
            pack.region == region.id && !installedSpeeds.contains { $0.sha256 == pack.sha256 && $0.id == pack.id }
        }
        start(regions: [region], speeds: packs, automatic: false)
    }

    func updateSpeeds() { start(regions: [], speeds: speedUpdates, automatic: false) }

    private func start(regions: [OfflineRoadRegion], speeds: [SpeedPack], automatic: Bool) {
        guard downloadTask == nil, !regions.isEmpty || !speeds.isEmpty else { return }
        self.automatic = automatic
        downloadingID = speeds.first?.id ?? regions.first?.id
        downloadTask = Task {
            defer { downloadingID = nil; downloadTask = nil; self.automatic = false }
            var failures: [String] = []
            for pack in speeds {
                guard pack.valid, let url = pack.url, !Task.isCancelled else { break }
                do {
                    let root = try OfflineRoadFiles.directory()
                    let old = installedSpeeds.first { $0.id == pack.id }
                    let file = try await verified(url, id: pack.id, bytes: pack.bytes, hash: pack.sha256)
                    defer { try? FileManager.default.removeItem(at: file) }
                    try Task.checkCancellation()
                    try pack.install(file, in: root)
                    installedSpeeds = SpeedPacks.shared.reload()
                    if let old, old.sha256 != pack.sha256 {
                        try? FileManager.default.removeItem(at: old.file(in: root))
                    }
                } catch { failures.append("\(pack.id) · \(error.localizedDescription)") }
            }
            for region in regions where region.valid {
                guard !Task.isCancelled else { break }
                do {
                    let file = try await verified(region.url, id: region.id, bytes: region.bytes, hash: region.sha256)
                    defer { try? FileManager.default.removeItem(at: file) }
                    await OnDeviceRouter.shared.close()
                    try Task.checkCancellation()
                    try install(region, file: file, select: !automatic)
                    if !automatic { try await PrivacyRouting.prepareOfflineCameras() }
                } catch { failures.append("\(region.name) · \(error.localizedDescription)") }
            }
            if Task.isCancelled { status = "Download cancelled." }
            else { status = failures.isEmpty ? "Road data is up to date." : failures.joined(separator: "\n") }
        }
    }

    private func verified(_ url: URL, id: String, bytes: Int64, hash: String) async throws -> URL {
        downloadingID = id; receivedBytes = 0; totalBytes = bytes
        status = "Downloading \(id)…"
        let root = try OfflineRoadFiles.directory()
        let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let capacity, capacity < bytes + 100_000_000 { throw RoutingFailure("Free up storage before downloading this update.") }
        let configuration = URLSessionConfiguration.default
        configuration.allowsCellularAccess = !automatic
        configuration.allowsExpensiveNetworkAccess = !automatic
        configuration.allowsConstrainedNetworkAccess = !automatic
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url); request.timeoutInterval = 3600
        let (temporary, response) = try await session.download(for: request, delegate: RoadDownloadProgress { count in
            Task { @MainActor [weak self] in
                guard self?.downloadingID == id else { return }
                self?.receivedBytes = count
            }
        })
        do {
            try Task.checkCancellation()
            let size = try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber
            guard (response as? HTTPURLResponse)?.statusCode == 200, size?.int64Value == bytes else {
                throw RoutingFailure("Incomplete download. Please retry.")
            }
            status = "Verifying \(id)…"
            let checksum = try await Task.detached(priority: .utility) { try OfflineRoadFiles.hash(temporary) }.value
            guard checksum == hash else { throw RoutingFailure("Checksum mismatch. Please retry.") }
            return temporary
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func install(_ region: OfflineRoadRegion, file: URL, select: Bool) throws {
        let root = try OfflineRoadFiles.directory()
        var next = region
        next.versionedFile = true
        let target = root.appendingPathComponent(next.filename)
        let old = installed.first { $0.id == region.id }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: file)
        } else { try FileManager.default.moveItem(at: file, to: target) }
        try JSONEncoder().encode(next).write(to: root.appendingPathComponent("\(region.id).json"), options: .atomic)
        if let old, old.filename != next.filename {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(old.filename))
            if old.sha256 != next.sha256 { SpeedPacks.discardCorrections(for: old.sha256) }
        }
        if select { UserDefaults.standard.set(region.id, forKey: OfflineRoadFiles.activeKey) }
        reloadInstalled()
    }

    func cancelDownload() { downloadTask?.cancel() }
    func stopAutomaticUpdate() { if automatic { cancelDownload() } }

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
                try FileManager.default.removeItem(at: root.appendingPathComponent(region.filename))
                try FileManager.default.removeItem(at: root.appendingPathComponent("\(region.id).json"))
                SpeedPacks.discardCorrections(for: region.sha256)
                for pack in installedSpeeds where pack.region == region.id {
                    try? FileManager.default.removeItem(at: root.appendingPathComponent(pack.id + ".speed"))
                    try? FileManager.default.removeItem(at: pack.file(in: root))
                }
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
