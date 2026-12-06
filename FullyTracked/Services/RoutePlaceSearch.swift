import Combine
import CoreLocation
import Foundation
import MapKit

struct RoutePlace: Equatable, Codable, Identifiable {
    var title: String
    var subtitle: String
    private var lat: Double
    private var lon: Double
    var point: DrivePoint { DrivePoint(lat: lat, lon: lon) }
    var id: String { "\(title.lowercased())|\(lat)|\(lon)" }

    init(title: String, subtitle: String, point: DrivePoint) {
        self.title = title; self.subtitle = subtitle
        lat = point.lat; lon = point.lon
    }

    init(item: MKMapItem, fallbackTitle: String, subtitle: String? = nil) {
        let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let address = item.placemark
        let street = [address.subThoroughfare, address.thoroughfare].compactMap { $0 }.joined(separator: " ")
        let details = [street, address.locality ?? "", address.administrativeArea ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
        self.init(title: name.isEmpty ? fallbackTitle : name, subtitle: subtitle ?? details,
            point: DrivePoint(lat: address.coordinate.latitude, lon: address.coordinate.longitude))
    }
}

@MainActor
final class RouteRecentPlaces: ObservableObject {
    static let shared = RouteRecentPlaces()
    @Published private(set) var places: [RoutePlace] = []
    private let defaults: UserDefaults
    private let key = "route.recentPlaces.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode([RoutePlace].self, from: data) {
            for place in saved where Self.valid(place) {
                if !places.contains(where: { Self.samePlace($0, place) }) { places.append(place) }
                if places.count == 5 { break }
            }
        }
    }

    func record(_ place: RoutePlace) {
        guard Self.valid(place) else { return }
        places.removeAll { Self.samePlace($0, place) }
        places.insert(place, at: 0)
        places = Array(places.prefix(5))
        if let data = try? JSONEncoder().encode(places) { defaults.set(data, forKey: key) }
    }

    func clear() { places = []; defaults.removeObject(forKey: key) }

    private static func valid(_ place: RoutePlace) -> Bool {
        place.point.valid && !place.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func samePlace(_ a: RoutePlace, _ b: RoutePlace) -> Bool {
        a.title.caseInsensitiveCompare(b.title) == .orderedSame &&
        CLLocation(latitude: a.point.lat, longitude: a.point.lon).distance(from: CLLocation(latitude: b.point.lat, longitude: b.point.lon)) < 5
    }
}

struct RoutePlaceSuggestion: Identifiable, Equatable {
    var id: UUID
    var title: String
    var subtitle: String
}

@MainActor
protocol RoutePlaceProvider: AnyObject {
    func suggest(_ query: String, near: DrivePoint?, completion: @escaping (Result<[RoutePlaceSuggestion], Error>) -> Void)
    func resolve(_ suggestion: RoutePlaceSuggestion) async throws -> RoutePlace
    func cancel()
}

/// Each field owns a provider. Replacing a query cancels its work, and tokens
/// prevent late suggestions or selections from replacing the current text.
@MainActor
final class RoutePlaceSearchModel: ObservableObject {
    @Published private(set) var suggestions: [RoutePlaceSuggestion] = []
    @Published private(set) var searching = false
    @Published private(set) var selecting = false
    @Published private(set) var message = ""
    private let provider: RoutePlaceProvider
    private var task: Task<Void, Never>?
    private var token = UUID()
    private var queryText = ""

    init(provider: RoutePlaceProvider? = nil) { self.provider = provider ?? AppleRoutePlaceProvider() }

    static func shouldSuggest(_ text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, query.lowercased() != "current location" else { return false }
        let pieces = query.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if pieces.count == 2, Double(pieces[0]) != nil, Double(pieces[1]) != nil { return false }
        return true
    }

    func update(_ text: String, active: Bool, near: DrivePoint?) {
        // A tap commits a selection even if the user moves to the other field
        // while its coordinates load. An actual text edit still cancels it.
        if selecting, text == queryText { return }
        cancel()
        queryText = text
        guard active, Self.shouldSuggest(text) else { return }
        let request = token
        searching = true
        task = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, self.token == request else { return }
            self.provider.suggest(text.trimmingCharacters(in: .whitespacesAndNewlines), near: near) { [weak self] result in
                guard let self, self.token == request else { return }
                self.searching = false
                switch result {
                case .success(let items):
                    self.suggestions = Array(items.filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.prefix(8))
                    self.message = self.suggestions.isEmpty ? "No matching places. Try adding a city or street." : ""
                case .failure:
                    self.message = "Suggestions unavailable. You can still enter a place name or address."
                }
            }
        }
    }

    func choose(_ suggestion: RoutePlaceSuggestion, selected: @escaping (RoutePlace) -> Void) {
        guard suggestions.contains(suggestion) else { return }
        task?.cancel(); token = UUID()
        let request = token
        selecting = true; searching = false; message = ""
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let place = try await self.provider.resolve(suggestion)
                try Task.checkCancellation()
                guard self.token == request else { return }
                guard place.point.valid else { throw RoutingFailure("That place has no map location.") }
                self.selecting = false; self.suggestions = []
                selected(place)
            } catch {
                guard !Task.isCancelled, self.token == request else { return }
                self.selecting = false
                self.message = "Could not look up that place. Try another result or a full address."
            }
        }
    }

    func cancel() {
        token = UUID(); task?.cancel(); task = nil; provider.cancel()
        suggestions = []; searching = false; selecting = false; message = ""
        queryText = ""
    }
}

@MainActor
final class AppleRoutePlaceProvider: NSObject, RoutePlaceProvider, MKLocalSearchCompleterDelegate {
    private var completer: MKLocalSearchCompleter?
    private var completions: [UUID: MKLocalSearchCompletion] = [:]
    private var receive: ((Result<[RoutePlaceSuggestion], Error>) -> Void)?
    private var search: MKLocalSearch?

    func suggest(_ query: String, near: DrivePoint?, completion: @escaping (Result<[RoutePlaceSuggestion], Error>) -> Void) {
        cancel()
        let completer = MKLocalSearchCompleter()
        completer.resultTypes = [.address, .pointOfInterest]
        if let near, near.valid {
            completer.region = MKCoordinateRegion(center: near.coordinate, latitudinalMeters: 80_000, longitudinalMeters: 80_000)
        }
        self.completer = completer; receive = completion
        completer.delegate = self
        completer.queryFragment = query
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        Task { @MainActor [weak self] in
            guard let self, self.completer === completer else { return }
            var seen = Set<String>(), items: [RoutePlaceSuggestion] = []
            // Retain this query's earlier rows until selection begins: another
            // results callback may arrive between a tap and its async lookup.
            for result in completer.results where !result.title.isEmpty {
                guard seen.insert(result.title + "\n" + result.subtitle).inserted else { continue }
                let item = RoutePlaceSuggestion(id: UUID(), title: result.title, subtitle: result.subtitle)
                self.completions[item.id] = result; items.append(item)
                if items.count == 8 { break }
            }
            self.receive?(.success(items))
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.completer === completer else { return }
            self.receive?(.failure(error))
        }
    }

    func resolve(_ suggestion: RoutePlaceSuggestion) async throws -> RoutePlace {
        guard let completion = completions[suggestion.id] else { throw RoutingFailure("Choose a current search result.") }
        completer?.delegate = nil; completer?.cancel(); completer = nil
        let request = MKLocalSearch.Request(completion: completion)
        request.resultTypes = [.address, .pointOfInterest]
        let search = MKLocalSearch(request: request)
        self.search = search
        let response = try await search.start()
        try Task.checkCancellation()
        guard let item = response.mapItems.first else { throw RoutingFailure("Place not found.") }
        let place = RoutePlace(item: item, fallbackTitle: suggestion.title, subtitle: suggestion.subtitle)
        guard place.point.valid else { throw RoutingFailure("That place has no map location.") }
        return place
    }

    func cancel() {
        completer?.delegate = nil; completer?.cancel(); completer = nil
        search?.cancel(); search = nil; receive = nil; completions = [:]
    }
}
