import SwiftUI

// MARK: - Command Palette (⌘K)
//
// One search box for the whole Catalog: jump to a section, open any organisation, project,
// person, tag or note, or run a command. Results are ranked by how the query matches (prefix
// before substring) and the arrow keys + Return work without touching the mouse.

/// Where the palette sends the Catalog when a result is chosen.
enum PaletteTarget {
    case section(CatalogSection)
    case entity(CatalogSection, id: String)
    case note(id: String)
    case quickAdd
}

struct PaletteItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let target: PaletteTarget
}

enum PaletteSearch {
    /// Higher is better; nil when `query` doesn't match `text`. Pure so it can be tested.
    static func score(_ text: String, query: String) -> Int? {
        let t = text.lowercased(), q = query.lowercased()
        if q.isEmpty { return 0 }
        if t == q { return 100 }
        if t.hasPrefix(q) { return 80 }
        if t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(q) }) { return 60 }
        if t.contains(q) { return 40 }
        return nil
    }
}

struct CatalogCommandPalette: View {
    @ObservedObject var store: CatalogStore
    var onChoose: (PaletteTarget) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    private var results: [PaletteItem] {
        var scored: [(Int, PaletteItem)] = []
        for item in allItems {
            if let s = PaletteSearch.score(item.title, query: query) { scored.append((s, item)) }
        }
        let limit = query.isEmpty ? 9 : 14
        return scored.sorted { $0.0 > $1.0 }.prefix(limit).map(\.1)
    }

    private var allItems: [PaletteItem] {
        var items: [PaletteItem] = [
            PaletteItem(id: "cmd.quickadd", title: "Quick add…", subtitle: "Organisation → project → people → tags",
                        icon: "plus.rectangle.on.rectangle", tint: .accentColor, target: .quickAdd),
        ]
        for s in CatalogSection.allCases {
            items.append(PaletteItem(id: "sec.\(s.rawValue)", title: s.rawValue, subtitle: "Go to section",
                                     icon: s.icon, tint: s.tint, target: .section(s)))
        }
        // Entities and notes only once the user types — an empty palette stays a short launcher.
        guard !query.isEmpty else { return items }
        for o in store.doc.orgs {
            items.append(PaletteItem(id: "org.\(o.id)", title: o.name, subtitle: "Organisation",
                                     icon: CatalogSection.organisations.icon, tint: CatalogSection.organisations.tint,
                                     target: .entity(.organisations, id: o.id)))
        }
        for p in store.doc.projects {
            items.append(PaletteItem(id: "prj.\(p.id)", title: p.name, subtitle: "Project",
                                     icon: CatalogSection.projects.icon, tint: CatalogSection.projects.tint,
                                     target: .entity(.projects, id: p.id)))
        }
        for p in store.doc.people {
            items.append(PaletteItem(id: "per.\(p.id)", title: p.name, subtitle: p.designation ?? "Person",
                                     icon: CatalogSection.people.icon, tint: CatalogSection.people.tint,
                                     target: .entity(.people, id: p.id)))
        }
        for t in store.doc.tags {
            items.append(PaletteItem(id: "tag.\(t.id)", title: "#\(t.name)", subtitle: "Tag",
                                     icon: CatalogSection.tags.icon, tint: CatalogSection.tags.tint,
                                     target: .entity(.tags, id: t.id)))
        }
        for n in store.doc.notes {
            let when = n.date.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "Note"
            items.append(PaletteItem(id: "note.\(n.id)", title: n.title, subtitle: "Note · \(when)",
                                     icon: CatalogSection.notes.icon, tint: CatalogSection.notes.tint,
                                     target: .note(id: n.id)))
        }
        return items
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(.secondary)
                TextField("Search notes, people, projects — or jump to a section", text: $query)
                    .textFieldStyle(.plain).font(.title3)
                    .focused($focused)
                    .onSubmit { choose(selection) }
                Text("esc").font(.caption2).foregroundStyle(.tertiary)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(CatalogTheme.stroke))
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            Divider()

            if results.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                       description: Text("Try a person, project, tag or note title."))
                    .frame(height: 220)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { i, item in
                                row(item, selected: i == selection)
                                    .id(i)
                                    .onTapGesture { choose(i) }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 360)
                    .onChange(of: selection) { _, new in proxy.scrollTo(new) }
                }
            }
        }
        .frame(width: 560)
        .background(.regularMaterial)
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in selection = 0 }
        .onKeyPress(.downArrow) { selection = min(selection + 1, max(0, results.count - 1)); return .handled }
        .onKeyPress(.upArrow) { selection = max(selection - 1, 0); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private func row(_ item: PaletteItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.icon)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(item.tint)
                .frame(width: 22)
            Text(item.title).lineLimit(1)
            Spacer(minLength: 8)
            Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: CatalogTheme.Radius.control)
            .fill(selected ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(Rectangle())
    }

    private func choose(_ index: Int) {
        guard results.indices.contains(index) else { return }
        let target = results[index].target
        dismiss()
        onChoose(target)
    }
}
