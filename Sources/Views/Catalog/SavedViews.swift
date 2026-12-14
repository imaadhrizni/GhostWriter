import SwiftUI

// MARK: - Saved Views
//
// Named snapshots of a Catalog list's filter / grouping / sort ("My overdue", "Acme POCs at risk"),
// one menu shared by every surface that offers them. A surface supplies how to capture its state as
// string pairs and how to restore it; this file owns naming, storage and the menu. Everything lives
// in one AppSettings JSON value, so views survive relaunch and are cleared from Settings → General.

/// One saved snapshot: a name and the surface's state as string pairs.
struct SavedView: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var values: [String: String]
}

/// Which list a saved view belongs to (its storage key).
enum SavedViewSurface: String {
    case actions, pocs, recordings
}

enum SavedViewStore {

    private static func decode(_ json: String) -> [String: [SavedView]] {
        guard let data = json.data(using: .utf8),
              let all = try? JSONDecoder().decode([String: [SavedView]].self, from: data) else { return [:] }
        return all
    }

    static func views(for surface: SavedViewSurface, in json: String) -> [SavedView] {
        decode(json)[surface.rawValue] ?? []
    }

    /// The JSON after replacing `surface`'s views with `views`.
    static func updated(_ json: String, surface: SavedViewSurface, views: [SavedView]) -> String {
        var all = decode(json)
        all[surface.rawValue] = views.isEmpty ? nil : views
        guard !all.isEmpty, let data = try? JSONEncoder().encode(all) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The toolbar menu: apply a saved view, save the current one, or delete one.
struct SavedViewsMenu: View {
    let surface: SavedViewSurface
    let capture: () -> [String: String]
    let apply: ([String: String]) -> Void

    @ObservedObject private var settings = AppSettings.shared
    @State private var naming = false
    @State private var name = ""

    private var views: [SavedView] { SavedViewStore.views(for: surface, in: settings.catalogSavedViews) }

    var body: some View {
        Menu {
            ForEach(views) { v in
                Button(v.name) { apply(v.values) }
            }
            if !views.isEmpty { Divider() }
            Button("Save Current View…") { name = ""; naming = true }
            if !views.isEmpty {
                Menu("Delete View") {
                    ForEach(views) { v in
                        Button(v.name, role: .destructive) { store(views.filter { $0.id != v.id }) }
                    }
                }
            }
        } label: {
            Image(systemName: "bookmark")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Saved views")
        .accessibilityLabel("Saved views")
        .alert("Save View", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the current filters, grouping and sort so you can return to them in one click.")
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = views.filter { $0.name.caseInsensitiveCompare(trimmed) != .orderedSame }   // same name replaces
        list.append(SavedView(name: trimmed, values: capture()))
        store(list)
    }

    private func store(_ list: [SavedView]) {
        settings.catalogSavedViews = SavedViewStore.updated(settings.catalogSavedViews, surface: surface, views: list)
    }
}
