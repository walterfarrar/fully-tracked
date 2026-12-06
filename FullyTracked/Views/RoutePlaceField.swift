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
    @Binding var resolving: Bool
    @StateObject private var search = RoutePlaceSearchModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: $text, prompt: Text("Place name or address"))
                .focused(focus, equals: field)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onChange(of: text) { _, _ in update() }
                .onChange(of: focus.wrappedValue) { _, _ in update() }
                .onChange(of: search.selecting) { _, value in resolving = value }
                .onSubmit { update() }
                .onDisappear { search.cancel(); resolving = false }
        }
        if let place, text == place.title, !place.subtitle.isEmpty {
            Text(place.subtitle).font(.caption).foregroundStyle(.secondary)
        }
        if focus.wrappedValue == field {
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
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "mappin.and.ellipse").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(suggestion.title).foregroundStyle(Theme.ink)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(search.selecting)
                .accessibilityLabel([suggestion.title, suggestion.subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
            }
        }
        if !search.message.isEmpty { Text(search.message).font(.footnote).foregroundStyle(.secondary) }
    }

    private func update() {
        search.update(text, active: focus.wrappedValue == field && place?.title != text, near: near)
    }
}
