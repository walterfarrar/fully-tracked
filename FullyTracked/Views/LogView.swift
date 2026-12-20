import SwiftData
import SwiftUI

struct LogView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppNavigation.self) private var navigation
    @Query private var entries: [JournalEntry]
    @State private var filter: EntryType?
    @State private var query = ""
    @State private var lifeEventEdit: EditableLifeEvent?

    private var filtered: [JournalEntry] {
        let typed: [JournalEntry]
        if let filter {
            typed = entries.filter { $0.entryType == filter }
        } else {
            typed = entries
        }
        return JournalMath.search(typed, query: query)
    }

    private func groups(for filtered: [JournalEntry]) -> [DayGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filtered) { calendar.startOfDay(for: $0.occurredAt) }
        return grouped.keys.sorted(by: >).map { day in
            DayGroup(day: day, entries: grouped[day] ?? [])
        }
    }

    var body: some View {
        let results = filtered
        VStack(alignment: .leading, spacing: 12) {
            Text("Log")
                .font(Theme.font(28, weight: .medium))
                .foregroundStyle(Theme.ink)
            ChipFlow {
                Chip(title: "All", selected: filter == nil) { filter = nil }
                ForEach(logTypes) { type in
                    Chip(title: type.title, selected: filter == type) { filter = type }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Entry type")
            HStack(alignment: .lastTextBaseline) {
                Text("Recent")
                    .font(Theme.font(18, weight: .medium))
                    .foregroundStyle(Theme.ink)
                Spacer()
                if !results.isEmpty {
                    Text(countText(results.count))
                        .font(Theme.font(12))
                        .tracking(1)
                        .textCase(.uppercase)
                        .foregroundStyle(Theme.muted)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                FieldLabel(text: "Search")
                TextField("Type, meal, note, mood…", text: $query)
                    .textFieldStyle(.plain)
                    .underlineField()
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if results.isEmpty {
                Text(emptyText)
                    .font(Theme.font(16))
                    .foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            } else {
                List {
                    ForEach(groups(for: results)) { group in
                        Section {
                            ForEach(group.entries, id: \.id) { entry in
                                row(entry)
                                    .listRowBackground(Theme.background)
                                    .listRowSeparatorTint(Theme.line)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button("Delete", role: .destructive) {
                                            delete(entry)
                                        }
                                    }
                            }
                        } header: {
                            Text(dayTitle(group.day))
                                .font(Theme.font(13))
                                .foregroundStyle(Theme.muted)
                                .textCase(nil)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.background)
        .sheet(item: $lifeEventEdit) { edit in
            LifeEventForm(
                entryID: edit.id,
                occurredAt: edit.occurredAt,
                title: edit.title,
                details: edit.details
            )
        }
    }

    private var logTypes: [EntryType] {
        [.location, .visit, .activity, .meal, .hydration, .bathroom, .mood, .lifeEvent, .dose, .sleep, .steps]
    }

    private func countText(_ count: Int) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return count == 1 ? "1 entry" : "\(count) entries"
        }
        return count == 1 ? "1 match" : "\(count) matches"
    }

    private var emptyText: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return "No entries match “\(trimmed)”."
        }
        if let filter {
            return "No \(filter.title) entries yet."
        }
        return "Nothing here yet. Location check-ins and activity appear when automatic check-ins are on. Meals, hydration, bathroom, life events, mood, and sleep can be added by hand."
    }

    private func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    @ViewBuilder
    private func row(_ entry: JournalEntry) -> some View {
        if entry.entryType == .lifeEvent {
            Button {
                lifeEventEdit = EditableLifeEvent(
                    id: entry.id,
                    occurredAt: entry.occurredAt,
                    title: entry.title,
                    details: entry.descriptionText ?? ""
                )
            } label: {
                rowLabel(entry)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edits this life event")
        } else if showsOnMap(entry), let latitude = entry.latitude, let longitude = entry.longitude {
            Button {
                navigation.showOnMap(latitude: latitude, longitude: longitude)
            } label: {
                rowLabel(entry)
            }
            .buttonStyle(.plain)
            .accessibilityHint(entry.entryType == .visit ? "Shows this visit on the map" : "Shows this check-in on the map")
        } else {
            rowLabel(entry)
        }
    }

    private func rowLabel(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.entryType.title.uppercased())
                    .font(Theme.font(12))
                    .tracking(1.1)
                    .foregroundStyle(Theme.accent)
                Spacer(minLength: 8)
                Text(JournalMath.stamp(entry.occurredAt))
                    .font(Theme.font(14))
                    .foregroundStyle(Theme.muted)
            }
            Text(JournalMath.summary(entry))
                .font(Theme.font(17))
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
        }
        .padding(.vertical, 6)
    }

    private func showsOnMap(_ entry: JournalEntry) -> Bool {
        switch entry.entryType {
        case .location, .visit:
            return entry.latitude != nil && entry.longitude != nil
        default:
            return false
        }
    }

    private func delete(_ entry: JournalEntry) {
        context.delete(entry)
        try? context.save()
    }
}

private struct EditableLifeEvent: Identifiable {
    let id: UUID
    let occurredAt: Date
    let title: String?
    let details: String
}

private struct DayGroup: Identifiable {
    var day: Date
    var entries: [JournalEntry]
    var id: Date { day }
}
