import Combine
import XCTest
@testable import FullyTracked

@MainActor
final class RoutePlaceSearchTests: XCTestCase {
    private final class Provider: RoutePlaceProvider {
        struct Query {
            var text: String
            var near: DrivePoint?
            var complete: (Result<[RoutePlaceSuggestion], Error>) -> Void
        }
        var queries: [Query] = []
        var began: (() -> Void)?
        var resolvePlace = RoutePlace(title: "Coffee", subtitle: "Main Street", point: DrivePoint(lat: 41, lon: -87))
        var resolveAction: (() async throws -> RoutePlace)?
        func suggest(_ query: String, near: DrivePoint?, completion: @escaping (Result<[RoutePlaceSuggestion], Error>) -> Void) {
            queries.append(Query(text: query, near: near, complete: completion)); began?()
        }
        func resolve(_ suggestion: RoutePlaceSuggestion) async throws -> RoutePlace {
            if let resolveAction { return try await resolveAction() }
            return resolvePlace
        }
        func cancel() { }
    }

    func testSuggestionsExcludeBlankCurrentLocationAndCoordinates() {
        for text in ["", " a ", "Current location", "41.1, -87.2"] { XCTAssertFalse(RoutePlaceSearchModel.shouldSuggest(text)) }
        for text in ["coffee", "Central Park", "123 Main St", "Coffee, Chicago"] { XCTAssertTrue(RoutePlaceSearchModel.shouldSuggest(text)) }
    }

    func testTypingDebouncesAndOldResultsCannotReplaceCurrentQuery() async {
        let provider = Provider()
        let search = RoutePlaceSearchModel(provider: provider)
        let first = expectation(description: "First query")
        provider.began = { first.fulfill() }
        let near = DrivePoint(lat: 41, lon: -87)
        search.update("co", active: true, near: near)
        search.update("cof", active: true, near: near)
        await fulfillment(of: [first], timeout: 3)
        XCTAssertEqual(provider.queries.count, 1)
        XCTAssertEqual(provider.queries[0].text, "cof")
        XCTAssertEqual(provider.queries[0].near, near)
        let second = expectation(description: "Updated query")
        provider.began = { second.fulfill() }
        search.update("coffee", active: true, near: near)
        await fulfillment(of: [second], timeout: 3)
        let old = RoutePlaceSuggestion(id: UUID(), title: "Old shop", subtitle: "Old Street")
        let current = RoutePlaceSuggestion(id: UUID(), title: "Coffee", subtitle: "Main Street")
        provider.queries[0].complete(.success([old]))
        XCTAssertTrue(search.suggestions.isEmpty)
        provider.queries[1].complete(.success([current]))
        XCTAssertEqual(search.suggestions, [current])
        search.update("coffee", active: false, near: near)
        provider.queries[1].complete(.success([current]))
        XCTAssertTrue(search.suggestions.isEmpty)
    }

    func testPickingSuggestionReturnsExactPlaceAndClearsList() async {
        let provider = Provider(), ready = expectation(description: "Suggestions ready")
        let search = RoutePlaceSearchModel(provider: provider)
        provider.began = { ready.fulfill() }
        search.update("coffee", active: true, near: nil)
        await fulfillment(of: [ready], timeout: 3)
        let suggestion = RoutePlaceSuggestion(id: UUID(), title: "Coffee", subtitle: "Main Street")
        provider.queries[0].complete(.success([suggestion]))
        let selected = expectation(description: "Selected location")
        search.choose(suggestion) { place in
            XCTAssertEqual(place, provider.resolvePlace); selected.fulfill()
        }
        await fulfillment(of: [selected], timeout: 3)
        XCTAssertTrue(search.suggestions.isEmpty)
        XCTAssertFalse(search.selecting)
    }

    func testCanceledSelectionCannotOverwriteNewText() async {
        let provider = Provider(), ready = expectation(description: "Suggestions ready")
        let search = RoutePlaceSearchModel(provider: provider)
        provider.began = { ready.fulfill() }
        search.update("coffee", active: true, near: nil)
        await fulfillment(of: [ready], timeout: 3)
        let suggestion = RoutePlaceSuggestion(id: UUID(), title: "Coffee", subtitle: "Main Street")
        provider.queries[0].complete(.success([suggestion]))
        let started = expectation(description: "Selection resolving"), finished = expectation(description: "Canceled response finished")
        let gate = AsyncStream<Void>.makeStream()
        provider.resolveAction = {
            started.fulfill()
            var iterator = gate.stream.makeAsyncIterator(); _ = await iterator.next()
            finished.fulfill(); return provider.resolvePlace
        }
        search.choose(suggestion) { _ in XCTFail("A late result must not replace the user's new text") }
        await fulfillment(of: [started], timeout: 3)
        search.update("park", active: false, near: nil)
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertFalse(search.selecting)
        XCTAssertTrue(search.suggestions.isEmpty)
    }

    func testPlaceChoicesWithSameNameRouteToTheirSelectedBranches() async {
        let a = RoutePlace(title: "Coffee", subtitle: "North branch", point: DrivePoint(lat: 41, lon: -87))
        let b = RoutePlace(title: "Coffee", subtitle: "South branch", point: DrivePoint(lat: 41.01, lon: -87.01))
        var requests: [[DrivePoint]] = []
        let model = PrivacyMapModel(planRoute: { points, _ in
            requests.append(points)
            return (routes: [DriveRoute(shape: points, legs: [points], instructions: [], miles: 1, seconds: 60, roadWarning: false)], cameras: [], source: "Test")
        })
        model.chooseFrom(a); model.chooseTo(b)
        let ready = expectation(description: "Named places routed without geocoding labels")
        let observation = model.$routes.filter { !$0.isEmpty }.prefix(1).sink { _ in ready.fulfill() }
        model.find(current: nil)
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(requests, [[a.point, b.point]])
        XCTAssertEqual(model.fromPlace, a); XCTAssertEqual(model.toPlace, b)
        observation.cancel()
        let reversed = expectation(description: "Return trip retains exact places")
        let reverseObservation = model.$routes.dropFirst().filter { !$0.isEmpty }.prefix(1).sink { _ in reversed.fulfill() }
        model.reverse(current: nil)
        await fulfillment(of: [reversed], timeout: 3)
        XCTAssertEqual(requests.last, [b.point, a.point])
        XCTAssertEqual(model.fromPlace, b); XCTAssertEqual(model.toPlace, a)
        reverseObservation.cancel()
        model.editTo("A different place")
        XCTAssertNil(model.toPlace)
    }

    func testSwitchingFieldsKeepsAnExplicitSelectionInProgress() async {
        let provider = Provider(), ready = expectation(description: "Suggestions ready")
        let search = RoutePlaceSearchModel(provider: provider)
        provider.began = { ready.fulfill() }
        search.update("coffee", active: true, near: nil)
        await fulfillment(of: [ready], timeout: 3)
        let suggestion = RoutePlaceSuggestion(id: UUID(), title: "Coffee", subtitle: "Main Street")
        provider.queries[0].complete(.success([suggestion]))
        let started = expectation(description: "Selection loading"), selected = expectation(description: "Selection survives focus change")
        let gate = AsyncStream<Void>.makeStream()
        provider.resolveAction = {
            started.fulfill()
            var iterator = gate.stream.makeAsyncIterator(); _ = await iterator.next()
            return provider.resolvePlace
        }
        search.choose(suggestion) { place in
            XCTAssertEqual(place, provider.resolvePlace); selected.fulfill()
        }
        await fulfillment(of: [started], timeout: 3)
        search.update("coffee", active: false, near: nil)
        XCTAssertTrue(search.selecting)
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [selected], timeout: 3)
        XCTAssertFalse(search.selecting)
        provider.resolveAction = nil
    }

    func testFiveRecentsPersistDeduplicateAndCanBeCleared() throws {
        let suite = "RoutePlaceRecentsTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RouteRecentPlaces(defaults: defaults)
        for index in 0..<7 {
            recents.record(RoutePlace(title: "Coffee", subtitle: "Branch \(index)", point: DrivePoint(lat: 41 + Double(index) * 0.01, lon: -87)))
        }
        XCTAssertEqual(recents.places.count, 5)
        XCTAssertEqual(recents.places.first?.subtitle, "Branch 6")
        let revisited = RoutePlace(title: "COFFEE", subtitle: "Branch 4 updated", point: DrivePoint(lat: 41.04001, lon: -87))
        recents.record(revisited)
        XCTAssertEqual(recents.places.count, 5)
        XCTAssertEqual(recents.places.first, revisited)
        XCTAssertEqual(RouteRecentPlaces(defaults: defaults).places, recents.places, "Coordinates and labels must survive reopening")
        recents.clear()
        XCTAssertTrue(RouteRecentPlaces(defaults: defaults).places.isEmpty)
    }

    func testRecentsRejectInvalidLocations() throws {
        let suite = "RoutePlaceInvalidTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RouteRecentPlaces(defaults: defaults)
        recents.record(RoutePlace(title: "", subtitle: "", point: DrivePoint(lat: 41, lon: -87)))
        recents.record(RoutePlace(title: "Invalid", subtitle: "", point: DrivePoint(lat: 200, lon: -87)))
        XCTAssertTrue(recents.places.isEmpty)
    }

    func testRecentDestinationRoutesOfflineWithoutSavingAutomaticCurrentLocation() async throws {
        let suite = "RoutePlaceOfflineTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RouteRecentPlaces(defaults: defaults)
        let destination = RoutePlace(title: "Coffee", subtitle: "Saved branch", point: DrivePoint(lat: 41.01, lon: -87.01))
        store.record(destination)
        let reopened = RouteRecentPlaces(defaults: defaults)
        let ready = expectation(description: "Recent destination used without place lookup")
        let here = DrivePoint(lat: 41, lon: -87)
        let model = PrivacyMapModel(recentPlaces: reopened, planRoute: { points, _ in
            XCTAssertEqual(points, [here, destination.point])
            return (routes: [DriveRoute(shape: points, legs: [points], instructions: [], miles: 1, seconds: 60, roadWarning: false)], cameras: [], source: "Test")
        })
        model.chooseTo(try XCTUnwrap(reopened.places.first))
        let observation = model.$routes.filter { !$0.isEmpty }.prefix(1).sink { _ in ready.fulfill() }
        model.find(current: here)
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(reopened.places, [destination], "Automatic GPS starts must not fill the recent-places list")
        observation.cancel()
    }
}
