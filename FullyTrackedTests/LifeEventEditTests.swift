import SwiftData
import XCTest
@testable import FullyTracked

final class LifeEventEditTests: XCTestCase {
    @MainActor
    func testRenamingATypeUpdatesEveryLifeEventWithThatName() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let birthday = EventType(name: "Birthday", sortIndex: 0)
        let trip = EventType(name: "Family trip", sortIndex: 1)
        context.insert(birthday)
        context.insert(trip)

        let first = JournalEntry(type: .lifeEvent, occurredAt: Date())
        first.title = "Birthday"
        first.descriptionText = "Cake"
        let second = JournalEntry(type: .lifeEvent, occurredAt: Date())
        second.title = "birthday"
        let other = JournalEntry(type: .lifeEvent, occurredAt: Date())
        other.title = "Family trip"
        let meal = JournalEntry(type: .meal, occurredAt: Date())
        meal.title = "Birthday"
        meal.descriptionText = "Lunch"
        context.insert(first)
        context.insert(second)
        context.insert(other)
        context.insert(meal)
        try context.save()

        let events = try context.fetch(FetchDescriptor<EventType>())
        let renamed = try CatalogStore.renameEventTag(from: "Birthday", to: "Anniversary", existing: events, context: context)
        XCTAssertEqual(renamed, "Anniversary")
        XCTAssertEqual(birthday.name, "Anniversary")
        XCTAssertEqual(first.title, "Anniversary")
        XCTAssertEqual(first.descriptionText, "Cake")
        XCTAssertEqual(second.title, "Anniversary")
        XCTAssertEqual(other.title, "Family trip")
        XCTAssertEqual(meal.title, "Birthday")
        XCTAssertEqual(meal.descriptionText, "Lunch")

        let again = try context.fetch(FetchDescriptor<EventType>())
        XCTAssertThrowsError(try CatalogStore.renameEventTag(from: "Anniversary", to: "Family trip", existing: again, context: context)) { error in
            XCTAssertEqual((error as? CatalogEditError)?.message, "That type already exists.")
        }
        XCTAssertEqual(birthday.name, "Anniversary")
        XCTAssertEqual(first.title, "Anniversary")
    }

    @MainActor
    func testEditingALifeEventKeepsItsIdentity() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let when = Date(timeIntervalSince1970: 1_000_000)
        let entry = JournalEntry(type: .lifeEvent, occurredAt: when)
        entry.title = "Birthday"
        entry.descriptionText = "Cake"
        let id = entry.id
        context.insert(entry)
        try context.save()

        let stored = try XCTUnwrap(JournalQueries.entry(id: id, in: context))
        stored.occurredAt = when.addingTimeInterval(3600)
        stored.title = "Family trip"
        stored.descriptionText = "Airport"
        stored.savedAt = when.addingTimeInterval(7200)
        try context.save()

        let edited = try XCTUnwrap(JournalQueries.entry(id: id, in: context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<JournalEntry>()), 1)
        XCTAssertEqual(edited.occurredAt, when.addingTimeInterval(3600))
        XCTAssertEqual(edited.title, "Family trip")
        XCTAssertEqual(edited.descriptionText, "Airport")
        XCTAssertEqual(edited.entryType, .lifeEvent)
    }

    @MainActor
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([JournalEntry.self, EventType.self])
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }
}
