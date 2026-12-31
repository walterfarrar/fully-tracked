import Foundation

enum LimitSource: String, Codable, Sendable {
    case fhwa, overture, local, urban, saved, osm, roadEstimate

    var isEstimate: Bool { self == .urban || self == .roadEstimate }

    var label: String {
        switch self {
        case .fhwa: "FHWA"
        case .overture: "Overture"
        case .local: "Local"
        case .urban: "Urban"
        case .roadEstimate: "Estimated"
        case .saved: "Saved"
        case .osm: "OSM"
        }
    }

    var description: String {
        switch self {
        case .fhwa: "FHWA daytime limit for this road section."
        case .overture: "Mapped road limit from Overture."
        case .local: "Local road authority speed limit."
        case .urban: "Estimated urban default based on mapped buildings. Local limits may differ."
        case .roadEstimate: "Alabama estimate based on mapped road details. The posted limit may differ."
        case .saved: "Your saved limit for this direction of travel."
        case .osm: "Mapped speed limit from OpenStreetMap."
        }
    }
}

struct SpeedPack: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let region: String
    let kind: LimitSource
    let format: Int
    let bytes: Int64
    let sha256: String
    let builtAt: String
    let attribution: String
    let url: URL?

    func improves(_ installed: SpeedPack?) -> Bool {
        guard let installed else { return true }
        guard sha256 != installed.sha256 else { return false }
        // Downloads and the app bundle are built independently. Avoid
        // replacing a newer included pack with last week's catalog entry.
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let candidate = format.date(from: builtAt), let current = format.date(from: installed.builtAt) else {
            return builtAt >= installed.builtAt
        }
        return candidate >= current
    }

    var valid: Bool {
        format == 1 && kind != .saved && kind != .osm && kind != .roadEstimate && id == "\(region)-\(kind.rawValue)" && !region.isEmpty &&
        region.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 } &&
        bytes > 8 && bytes <= 100_000_000 && (bytes - 8) % 16 == 0 &&
        sha256.count == 64 && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func file(in root: URL) -> URL {
        root.appendingPathComponent("\(id)-\(sha256).bin")
    }

    func load(_ file: URL) -> HighwaySpeedLimits? {
        guard valid, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              data.count == bytes else { return nil }
        return HighwaySpeedLimits(data: data)
    }

    // Publish metadata last. A failed write leaves the previous mapped file usable.
    func install(_ temporary: URL, in root: URL) throws {
        guard load(temporary) != nil else { throw RoutingFailure("Invalid speed-limit data.") }
        let fm = FileManager.default
        let target = file(in: root)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: target)
        }
        try JSONEncoder().encode(self).write(to: root.appendingPathComponent(id + ".speed"), options: .atomic)
    }
}

/// Immutable indexes shared by the map matcher and the download manager.
/// The legacy FHWA graph remains the camera's reference for section IDs.
final class SpeedPacks: @unchecked Sendable {
    static let shared = SpeedPacks()
    typealias Entry = (pack: SpeedPack, index: HighwaySpeedLimits)
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var graph: String?
    private static let savedKey = "drive.savedSectionLimits.v1"

    init() {
        _ = reload()
    }

    @discardableResult
    func reload() -> [SpeedPack] {
        var loaded: [String: Entry] = [:]
        let bundle = Bundle.main
        if let url = bundle.url(forResource: "included-speeds", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let packs = try? JSONDecoder().decode([SpeedPack].self, from: data) {
            for pack in packs where pack.valid {
                if let file = bundle.url(forResource: pack.id, withExtension: "bin"),
                   let index = pack.load(file) { loaded[pack.id] = (pack, index) }
            }
        }
        if let root = try? OfflineRoadFiles.directory(),
           let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "speed" {
                guard let data = try? Data(contentsOf: file),
                      let pack = try? JSONDecoder().decode(SpeedPack.self, from: data), pack.valid,
                      pack.id == file.deletingPathExtension().lastPathComponent, pack.improves(loaded[pack.id]?.pack),
                      let index = pack.load(pack.file(in: root)) else { continue }
                loaded[pack.id] = (pack, index)
            }
        }
        let active = try? OfflineRoadFiles.active().0.sha256
        let list = loaded.values.sorted { $0.pack.id < $1.pack.id }
        lock.withLock { entries = list; graph = active }
        return list.map { $0.pack }
    }

    static func save(_ mph: Int?, for key: String, defaults: UserDefaults = .standard) {
        guard !key.isEmpty, mph.map({ (5...85).contains($0) }) != false else { return }
        var saved = defaults.dictionary(forKey: savedKey) as? [String: Int] ?? [:]
        saved[key] = mph
        defaults.set(saved, forKey: savedKey)
    }

    static func discardCorrections(for checksum: String, defaults: UserDefaults = .standard) {
        guard let saved = defaults.dictionary(forKey: savedKey) else { return }
        defaults.set(saved.filter { !$0.key.hasPrefix(checksum + ":") }, forKey: savedKey)
    }

    func reading(fixes: [LocationFix], road: DriveRoadReading? = nil, missing: Bool = true) -> DriveRoadReading? {
        let (indexes, checksum) = lock.withLock { (entries, graph) }
        let legacy = HighwaySpeedLimits.bundled?.reading(fixes: fixes, road: road, allowSectionLimit: missing)
        guard missing, road?.learnable != false, road?.limit == nil else { return legacy ?? road }
        var base = legacy ?? road
        if let road, let checksum, !road.id.hasPrefix("osm-") {
            // Directed edge IDs can be reused by another graph. Never carry a
            // correction across graph revisions or to the opposite direction.
            let key = "\(checksum):\(road.id)"
            base?.correctionKey = key
            if let mph = UserDefaults.standard.dictionary(forKey: Self.savedKey)?[key] as? Int, (5...85).contains(mph) {
                base?.useSupplement(Double(mph) * 0.44704, source: .saved)
                return base
            }
        }
        // The bundled matcher already checks its own tags and estimate.
        var confirmed: DriveRoadIndex.Edge?
        if let road, !road.id.hasPrefix("osm-"), let way = road.wayID {
            confirmed = DriveRoadIndex.bundled?.confirmedSpeedEdge(fixes: fixes, way: way)
        }
        if let mph = confirmed?.postedMPH {
            base?.useSupplement(Double(mph) * 0.44704, source: .osm)
            return base
        }
        // No adjacent paved-road section limits on dirt or service roads.
        if road?.kind == .dirt {
            base?.useRoadEstimate(from: confirmed)
            return base
        }
        for source in [LimitSource.local, .overture, .fhwa, .urban] {
            if road?.kind == .service && source != .overture { continue }
            if source == .urban && (base?.limit != nil || !(road?.kind == .neighborhood || road?.kind == .local)) { continue }
            if source == .local, let road, road.kind != .local && road.kind != .neighborhood { continue }
            for entry in indexes where entry.pack.kind == source {
                guard let match = entry.index.reading(fixes: fixes, road: road, overture: source == .overture) else { continue }
                // A change of zone within the trace is a reason to withhold
                // the old limit, even when the older bundled file agrees.
                if base == nil {
                    base = match
                    base?.sectionRoute = nil
                    base?.id = "hpms-\(entry.pack.id)-\(match.id)"
                }
                base?.useSupplement(match.limit, source: source)
                return base
            }
        }
        base?.useRoadEstimate(from: confirmed)
        return base
    }
}

extension DriveRoadReading {
    mutating func useRoadEstimate(from edge: DriveRoadIndex.Edge?) {
        // A withheld sign at a zone boundary is different from missing data.
        guard limit == nil, learnable, sectionRoute == nil, !isRamp, kind != .service,
              let edge, edge.way == wayID, !edge.ramp, !edge.circle, edge.mph == 0,
              edge.kind == kind || (kind == .local && edge.kind == .highway),
              [25, 35, 45, 55, 65, 70].contains(edge.estimate) else { return }
        useSupplement(Double(edge.estimate) * 0.44704, source: .roadEstimate)
    }

    mutating func useSupplement(_ speed: Double?, source: LimitSource) {
        limit = speed
        isSectionLimit = speed != nil
        supplement = speed == nil ? nil : source
        learnable = false
    }
}
