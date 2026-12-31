import CoreGraphics
import CoreLocation
import Foundation
import ImageIO
import WeatherKit

/// Iowa Environmental Mesonet's two-minute NOAA MRMS precipitation product.
/// Use the observation time in tile URLs so cached images never change meaning.
struct RainScan: Equatable, Sendable {
    let date: Date
    let template: String

    init(date: Date) {
        self.date = date
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMddHHmm"
        template = "https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/mrms::a2m-\(format.string(from: date))/{z}/{x}/{y}.png"
    }

    func fresh(at time: Date) -> Bool { (-120...900).contains(time.timeIntervalSince(date)) }

    static func decode(_ data: Data, now: Date) throws -> Self {
        struct Response: Decodable {
            struct Meta: Decodable { let product: String; let end_valid: Date }
            let meta: Meta
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let meta = try decoder.decode(Response.self, from: data).meta
        let scan = Self(date: meta.end_valid)
        guard meta.product == "a2m", scan.fresh(at: now) else { throw URLError(.badServerResponse) }
        return scan
    }

    static func latest() async throws -> Self {
        let url = URL(string: "https://mesonet.agron.iastate.edu/data/gis/images/4326/mrms/a2m.json")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try decode(data, now: Date())
    }
}

/// The learning path reads the same timestamped tiles as the map, without
/// asking a web service to locate the driver. A z7 tile spans hundreds of km.
struct RainTile: Sendable {
    struct Key: Hashable, Sendable {
        let x: Int
        let y: Int

        static func pixel(_ point: DrivePoint) -> (Int, Int)? {
            guard point.valid, (20...55).contains(point.lat), (-130 ... -60).contains(point.lon) else { return nil }
            let x = (point.lon + 180) / 360
            let y = (1 - asinh(tan(point.lat * .pi / 180)) / .pi) / 2
            return (Int(x * 32768), Int(y * 32768))
        }

        init?(_ point: DrivePoint) {
            guard let (column, row) = Self.pixel(point) else { return nil }
            x = column / 256
            y = row / 256
        }
    }

    let key: Key
    let scan: RainScan
    let pixels: [UInt8]

    func wet(at point: DrivePoint) -> Bool? {
        guard let (x, y) = Key.pixel(point), x / 256 == key.x, y / 256 == key.y else { return nil }
        let i = ((y % 256) * 256 + x % 256) * 4
        guard i + 3 < pixels.count else { return nil }
        // IEM's transparent pixels are dry. Gray denotes missing coverage.
        if pixels[i + 3] == 0 { return false }
        if pixels[i] == pixels[i + 1], pixels[i] == pixels[i + 2] { return nil }
        return true
    }

    static func load(key: Key, scan: RainScan) async throws -> Self {
        let path = scan.template.replacingOccurrences(of: "{z}", with: "7")
            .replacingOccurrences(of: "{x}", with: String(key.x))
            .replacingOccurrences(of: "{y}", with: String(key.y))
        guard let url = URL(string: path) else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == 256, image.height == 256 else { throw URLError(.cannotDecodeContentData) }
        var pixels = [UInt8](repeating: 0, count: 256 * 256 * 4)
        try pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let context = CGContext(data: bytes.baseAddress, width: 256, height: 256,
                                          bitsPerComponent: 8, bytesPerRow: 1024,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                              CGBitmapInfo.byteOrder32Big.rawValue) else {
                throw URLError(.cannotDecodeContentData)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        }
        return Self(key: key, scan: scan, pixels: pixels)
    }
}

struct DriveForecast: Sendable {
    struct Hour: Sendable {
        let start: Date
        let wetChance: Double
    }
    let point: DrivePoint
    let fetched: Date
    let hours: [Hour]

    // Coarse weather cells, independent of addresses, stops and GPS traces.
    static func samples(for routes: [DriveRoute], after progress: Double = 0) -> [DrivePoint] {
        var candidates: [[DrivePoint]] = []
        for route in routes where !route.roads.isEmpty {
            let distances = DriveGeometry.distances(route.shape)
            guard let total = distances.last, total > progress else { continue }
            let length = total - progress
            let count = min(16, max(1, Int(ceil(length / 25_000))))
            var cells: [DrivePoint] = []
            for i in 0..<count {
                let meters = progress + length * (Double(i) + 0.5) / Double(count)
                guard let p = DriveGeometry.point(at: meters, shape: route.shape, distances: distances) else { continue }
                let cell = DrivePoint(lat: (p.lat * 10).rounded() / 10, lon: (p.lon * 10).rounded() / 10)
                if !cells.contains(cell) { cells.append(cell) }
            }
            candidates.append(cells)
        }
        // Share the request budget across alternatives, starting near the driver.
        var points: [DrivePoint] = []
        for index in 0..<16 {
            for cells in candidates where index < cells.count && !points.contains(cells[index]) {
                points.append(cells[index])
                if points.count == 16 { return points }
            }
        }
        return points
    }

    static func fetch(_ point: DrivePoint) async throws -> Self {
        let location = CLLocation(latitude: point.lat, longitude: point.lon)
        let hourly = try await WeatherService.shared.weather(for: location, including: .hourly)
        let hours = hourly.prefix(36).compactMap { hour -> Hour? in
            guard (0...1).contains(hour.precipitationChance) else { return nil }
            return Hour(start: hour.date, wetChance: hour.precipitationChance)
        }
        return Self(point: point, fetched: Date(), hours: hours)
    }
}

struct DriveWeather {
    var tiles: [RainTile] = []
    var forecasts: [DriveForecast] = []

    func observation(at point: DrivePoint, time: Date) -> Bool? {
        for tile in tiles where tile.scan.fresh(at: time) {
            if let wet = tile.wet(at: point) { return wet }
        }
        return nil
    }

    func wetChance(at point: DrivePoint, arrival: Date, departure: Date) -> Double? {
        if arrival.timeIntervalSince(departure) <= 600, let wet = observation(at: point, time: departure) {
            return wet ? 1 : 0
        }
        var nearest = 30_000.0
        var chance: Double?
        for forecast in forecasts where abs(departure.timeIntervalSince(forecast.fetched)) < 3600 {
            let distance = LocalRouteRefinement.distance(point, forecast.point)
            guard distance < nearest, let hour = forecast.hours.first(where: {
                (0..<3600).contains(arrival.timeIntervalSince($0.start))
            }) else { continue }
            nearest = distance
            chance = hour.wetChance
        }
        return chance
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// NOAA solar equations in UTC. Longitude supplies local solar time,
    /// including on a trip across time zones. Works without a network.
    static func daylight(at point: DrivePoint, time: Date) -> Bool {
        let day = calendar.ordinality(of: .day, in: .year, for: time) ?? 1
        let days = calendar.range(of: .day, in: .year, for: time)?.count ?? 365
        let minutes = time.timeIntervalSince(calendar.startOfDay(for: time)) / 60
        let g = 2 * Double.pi / Double(days) * (Double(day) - 1.5 + minutes / 1440)
        let first = 0.000075 + 0.001868 * cos(g) - 0.032077 * sin(g)
        let correction = 229.18 * (first - 0.014615 * cos(2 * g) - 0.040849 * sin(2 * g))
        var declination = 0.006918 - 0.399912 * cos(g) + 0.070257 * sin(g)
        declination += -0.006758 * cos(2 * g) + 0.000907 * sin(2 * g)
        declination += -0.002697 * cos(3 * g) + 0.00148 * sin(3 * g)
        let angle = ((minutes + correction) / 4 + point.lon - 180) * .pi / 180
        let latitude = point.lat * .pi / 180
        let elevation = sin(latitude) * sin(declination) + cos(latitude) * cos(declination) * cos(angle)
        return elevation > cos(90.833 * Double.pi / 180)
    }
}
