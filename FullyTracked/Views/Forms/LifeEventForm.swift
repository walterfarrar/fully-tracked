import SwiftData
import SwiftUI

struct LifeEventForm: View {
    var entryID: UUID?

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: [SortDescriptor(\EventType.sortIndex), SortDescriptor(\EventType.createdAt)])
    private var events: [EventType]
    @State private var when: Date
    @State private var selected: String?
    @State private var newName = ""
    @State private var details: String
    @State private var renaming = false
    @State private var typeName = ""
    @State private var error = ""

    init(entryID: UUID? = nil, occurredAt: Date = Date(), title: String? = nil, details: String = "") {
        self.entryID = entryID
        _when = State(initialValue: occurredAt)
        _selected = State(initialValue: title)
        _details = State(initialValue: details)
    }

    var body: some View {
        CheckInChrome(
            title: entryID == nil ? "Life event" : "Edit life event",
            when: $when,
            error: $error,
            saveTitle: entryID == nil ? "Save life event" : "Save changes",
            save: save
        ) {
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel(text: "Type")
                ChipRow(
                    titles: events.map(\.name),
                    isSelected: { name in
                        guard let selected else { return false }
                        return name.caseInsensitiveCompare(selected) == .orderedSame
                    },
                    onTap: { name in
                        selected = name
                        renaming = false
                    }
                )
                if let selected, !selected.isEmpty {
                    if renaming {
                        AddRow(placeholder: "Type name", text: $typeName, buttonTitle: "Save type", action: renameSelected)
                        Text("This name is changed on every life event that uses it.")
                            .font(Theme.font(14))
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Button("Edit type", action: beginRename)
                            .font(Theme.font(17))
                            .foregroundStyle(Theme.accent)
                            .buttonStyle(.plain)
                            .accessibilityHint("Renames this type on every life event that uses it")
                    }
                }
                AddRow(placeholder: "Add a type", text: $newName, action: addEvent)
            }
            .padding(.top, 16)
            VStack(alignment: .leading, spacing: 6) {
                FieldLabel(text: "Description (optional)")
                TextField("Description", text: $details, axis: .vertical)
                    .lineLimit(3...6)
                    .textFieldStyle(.plain)
                    .underlineField()
            }
            .padding(.top, 8)
        }
    }

    private func beginRename() {
        typeName = selected ?? ""
        renaming = true
        error = ""
    }

    private func addEvent() {
        guard let event = CatalogStore.addEvent(named: newName, existing: events, context: context) else { return }
        selected = event.name
        newName = ""
        renaming = false
    }

    private func renameSelected() {
        guard let selected else {
            error = "Choose a type."
            return
        }
        do {
            let name = try CatalogStore.renameEventTag(from: selected, to: typeName, existing: events, context: context)
            self.selected = name
            renaming = false
            error = ""
        } catch let edit as CatalogEditError {
            error = edit.message
        } catch {
            self.error = "The type could not be saved."
        }
    }

    private func save() {
        error = ""
        var title = selected ?? ""
        if !FormValues.clean(newName).isEmpty {
            if let event = CatalogStore.addEvent(named: newName, existing: events, context: context) {
                title = event.name
                newName = ""
            }
        }
        guard !title.isEmpty else {
            error = "Choose a type."
            return
        }
        let description = FormValues.clean(details, limit: 4000)
        if let entryID {
            guard let entry = try? JournalQueries.entry(id: entryID, in: context), entry.entryType == .lifeEvent else {
                error = "The entry could not be saved."
                return
            }
            entry.occurredAt = when
            entry.title = title
            entry.descriptionText = description.isEmpty ? nil : description
            entry.savedAt = Date()
            do {
                try context.save()
                dismiss()
            } catch {
                self.error = "The entry could not be saved."
            }
            return
        }
        let entry = JournalEntry(type: .lifeEvent, occurredAt: when)
        entry.title = title
        entry.descriptionText = description.isEmpty ? nil : description
        do {
            try JournalSave.commit(entry, in: context)
            dismiss()
        } catch {
            self.error = "The entry could not be saved."
        }
    }
}
