import SwiftUI

enum RouteAddressField: Hashable { case from, to }

struct RoutePlaceField: View {
    var title: String
    @Binding var text: String
    var field: RouteAddressField
    var focus: FocusState<RouteAddressField?>.Binding
    var near: DrivePoint?
    var place: RoutePlace?
    var selected: (RoutePlace) -> Void
    @ObservedObject var search: RoutePlaceSearchModel
    @ObservedObject var recents: RouteRecentPlaces

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: $text, prompt: Text("Place name or address"))
                .focused(focus, equals: field)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { update() }
        }
        if let place, text == place.title, !place.subtitle.isEmpty {
            Text(place.subtitle).font(.caption).foregroundStyle(.secondary)
        }
        if focus.wrappedValue == field {
            if showRecents, !recents.places.isEmpty {
                HStack {
                    Text("Recent places").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear recents") { recents.clear() }.font(.caption).buttonStyle(.borderless)
                }
                ForEach(recents.places) { place in
                    Button {
                        selected(place)
                        if focus.wrappedValue == field { focus.wrappedValue = nil }
                    } label: {
                        RoutePlaceLabel(title: place.title, subtitle: place.subtitle, symbol: "clock")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Recent place: \(place.title), \(place.subtitle)")
                }
            }
            if search.searching || search.selecting {
                HStack {
                    ProgressView()
                    Text(search.selecting ? "Looking up place…" : "Searching places…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(search.suggestions) { suggestion in
                Button {
                    search.choose(suggestion) { place in
                        selected(place)
                        if focus.wrappedValue == field { focus.wrappedValue = nil }
                    }
                } label: {
                    RoutePlaceLabel(title: suggestion.title, subtitle: suggestion.subtitle, symbol: "mappin.and.ellipse")
                }
                .buttonStyle(.plain)
                .disabled(search.selecting)
                .accessibilityLabel([suggestion.title, suggestion.subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
            }
        }
        if !search.message.isEmpty { Text(search.message).font(.footnote).foregroundStyle(.secondary) }
    }

    private var showRecents: Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !search.selecting && (query.isEmpty || query.lowercased() == "current location" || place?.title == text)
    }

    private func update() {
        search.update(text, active: focus.wrappedValue == field && place?.title != text, near: near)
    }
}

private struct RoutePlaceLabel: View {
    var title: String
    var subtitle: String
    var symbol: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(Theme.ink)
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
