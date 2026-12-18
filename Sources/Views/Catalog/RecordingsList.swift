import SwiftUI
import AppKit

// MARK: - Recordings hub
//
// Every retained meeting recording under `<notes>/Audio/` (across the dated subfolders), with the
// controls a growing archive needs: a summary strip, search, filters (link status, age, account /
// project), grouping, sorting, saved views, and multi-select bulk actions (reveal, re-transcribe,
// copy paths, move to Trash). A recording is matched to its note by the note's `gw_audio`
// front-matter, falling back to the filename stem — a live meeting writes `<note-stem>.m4a`
// beside its note.

// MARK: View options

/// Which recordings the link filter keeps.
enum RecordingLinkFilter: String, CaseIterable, Identifiable {
    case all = "All", linked = "Linked", unlinked = "No note"
    var id: String { rawValue }
}

enum RecordingGrouping: String, CaseIterable, Identifiable {
    case none = "None", month = "Month", account = "Account", link = "Link status", format = "Format"
    var id: String { rawValue }
}

enum RecordingSort: String, CaseIterable, Identifiable {
    case newest = "Newest", oldest = "Oldest", largest = "Largest", name = "Name"
    var id: String { rawValue }
}

// MARK: - List

struct RecordingsList: View {
    @ObservedObject var store: CatalogStore
    @State private var recordings: [Rec] = []
    @State private var busyIDs: Set<URL> = []
    @State private var status = ""

    @State private var query = ""
    @State private var linkFilter: RecordingLinkFilter = .all
    @State private var range: DateRange = .all
    @State private var scopeKind = ""
    @State private var scopeID = ""
    @State private var grouping: RecordingGrouping = .month
    @State private var sort: RecordingSort = .newest
    @State private var selection: Set<URL> = []
    @State private var confirmTrash = false
    @State private var confirmRetranscribe = false
    @State private var workbench: Rec?

    struct Rec: Identifiable {
        let url: URL
        let date: Date
        let size: Int64
        let note: CatalogNote?
        let account: String?
        var id: URL { url }
        var title: String { note?.title ?? url.deletingPathExtension().lastPathComponent }
        var format: String { url.pathExtension.uppercased() }
    }

    // MARK: Derived

    private var filtered: [Rec] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return recordings.filter { r in
            (q.isEmpty || r.title.lowercased().contains(q) || r.url.lastPathComponent.lowercased().contains(q)
                || (r.account ?? "").lowercased().contains(q))
            && (linkFilter == .all || (linkFilter == .linked) == (r.note != nil))
            && range.includes(r.date)
            && matchesScope(r)
        }
    }

    private func matchesScope(_ r: Rec) -> Bool {
        guard !scopeKind.isEmpty, let note = r.note else { return scopeKind.isEmpty }
        if scopeKind == "project" { return note.projectIDs.contains(scopeID) }
        let org = note.projectIDs.first.flatMap { store.org(forProject: $0)?.id } ?? note.orgIDs.first
        return org == scopeID
    }

    private var sorted: [Rec] {
        switch sort {
        case .newest:  return filtered.sorted { $0.date > $1.date }
        case .oldest:  return filtered.sorted { $0.date < $1.date }
        case .largest: return filtered.sorted { $0.size > $1.size }
        case .name:    return filtered.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }
    }

    private var groups: [(title: String, recs: [Rec])] {
        guard grouping != .none else { return [("", sorted)] }
        func key(_ r: Rec) -> String {
            switch grouping {
            case .month:   return r.date.formatted(.dateTime.year().month(.wide))
            case .account: return r.account ?? "No account"
            case .link:    return r.note == nil ? "No linked note" : "Linked to a note"
            case .format:  return r.format
            case .none:    return ""
            }
        }
        var order: [String] = []
        var by: [String: [Rec]] = [:]
        for r in sorted {
            let k = key(r)
            if by[k] == nil { order.append(k) }
            by[k, default: []].append(r)
        }
        return order.map { ($0, by[$0] ?? []) }
    }

    private var selected: [Rec] { recordings.filter { selection.contains($0.url) } }
    private var totalSize: Int64 { recordings.reduce(0) { $0 + $1.size } }
    private var unlinked: [Rec] { recordings.filter { $0.note == nil } }
    private var isFiltered: Bool {
        !query.isEmpty || linkFilter != .all || range != .all || !scopeKind.isEmpty
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if recordings.isEmpty {
                ContentUnavailableView {
                    Label("No recordings", systemImage: "waveform")
                } description: {
                    Text("Meeting audio is saved here when “Retain meeting audio” is on (Settings → Meetings → Recording).")
                }
            } else if filtered.isEmpty {
                ContentUnavailableView("No recordings match", systemImage: "line.3.horizontal.decrease.circle",
                                       description: Text("Adjust the search or filters to see more."))
            } else {
                list
                if !selection.isEmpty { bulkBar }
            }
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .sheet(item: $workbench) { RecordingWorkbench(rec: $0, store: store) }
        .confirmationDialog("Move \(selection.count) recording\(selection.count == 1 ? "" : "s") to the Trash?",
                            isPresented: $confirmTrash, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { trash(selected) }
        } message: {
            Text("Their notes stay; only the audio files go, and the notes' recording links are cleared.")
        }
        .confirmationDialog("Re-transcribe \(selection.count) recording\(selection.count == 1 ? "" : "s")?",
                            isPresented: $confirmRetranscribe, titleVisibility: .visible) {
            Button("Re-transcribe") { retranscribe(selected) }
        } message: {
            Text("Each one is transcribed again into a new note, one after another. Existing notes are not changed.")
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            CatalogHeader(title: "Recordings",
                          subtitle: "\(recordings.count) retained · \(byteString(totalSize)) on disk · \(sorted.count) shown")
            SummaryStrip(tiles: [
                SummaryTile(id: "all", label: "Recordings", value: recordings.count, tint: .brown,
                            systemImage: "waveform", isSelected: linkFilter == .all,
                            action: { linkFilter = .all }),
                SummaryTile(id: "linked", label: "Linked", value: recordings.count - unlinked.count, tint: .green,
                            systemImage: "link", isSelected: linkFilter == .linked,
                            action: { linkFilter = linkFilter == .linked ? .all : .linked }),
                SummaryTile(id: "unlinked", label: "No note", value: unlinked.count, tint: .orange,
                            systemImage: "link.badge.plus", isSelected: linkFilter == .unlinked,
                            action: { linkFilter = linkFilter == .unlinked ? .all : .unlinked }),
            ])
            HStack(spacing: 6) {
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                EntitySearchBar(text: $query, placeholder: "Search recordings").frame(width: 190)
                SavedViewsMenu(surface: .recordings, capture: captureView, apply: applyView)
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Rescan the Audio folder")
            }
            FlowLayout(spacing: 8) {
                RangePicker(range: $range, compact: true)
                OrgProjectTreePicker(store: store, kind: $scopeKind, id: $scopeID, allLabel: "All accounts")
                picker("Group by", $grouping, RecordingGrouping.allCases)
                picker("Sort by", $sort, RecordingSort.allCases)
                if isFiltered {
                    Button("Clear filters") { query = ""; linkFilter = .all; range = .all; scopeKind = ""; scopeID = "" }
                        .buttonStyle(.link).font(.caption)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func picker<T: Hashable & Identifiable & RawRepresentable>(
        _ label: String, _ binding: Binding<T>, _ all: [T]) -> some View where T.RawValue == String {
        HStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Picker(label, selection: binding) { ForEach(all) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.menu).labelsHidden().fixedSize()
        }
    }

    // MARK: List

    private var list: some View {
        List(selection: $selection) {
            ForEach(groups, id: \.title) { group in
                if grouping == .none {
                    ForEach(group.recs) { row($0) }
                } else {
                    Section {
                        ForEach(group.recs) { row($0) }
                    } header: {
                        HStack {
                            Text(group.title)
                            Spacer()
                            Text("\(group.recs.count) · \(byteString(group.recs.reduce(0) { $0 + $1.size }))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func row(_ rec: Rec) -> some View {
        HStack(spacing: 10) {
            Monogram(text: rec.title, tint: .brown, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(rec.title).lineLimit(1)
                HStack(spacing: 6) {
                    if let account = rec.account { Text(account) }
                    Text(rec.date.formatted(date: .abbreviated, time: .shortened))
                    Text(byteString(rec.size))
                    Text(rec.format)
                    if rec.note == nil { Text("No linked note").foregroundStyle(.orange) }
                }
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if busyIDs.contains(rec.url) {
                ProgressView().controlSize(.small)
            } else {
                Button { workbench = rec } label: { Image(systemName: "play.circle") }
                    .buttonStyle(.borderless).help("Play — waveform, select a stretch and transcribe it")
                    .accessibilityLabel("Play \(rec.title)")
                if let note = rec.note {
                    Button { NotesViewerWindowController.present(fileURL: store.url(of: note)) } label: {
                        Image(systemName: "doc.text")
                    }.buttonStyle(.borderless).help("Open the linked note")
                }
            }
        }
        .padding(.vertical, 3)
        .tag(rec.url)
        .contextMenu { contextMenu(for: rec) }
    }

    /// Acts on the whole selection when the right-clicked row is part of it, else on that row.
    @ViewBuilder private func contextMenu(for rec: Rec) -> some View {
        let targets = selection.contains(rec.url) ? selected : [rec]
        if targets.count == 1 {
            Button { workbench = rec } label: { Label("Play", systemImage: "play.circle") }
        }
        Button { targets.forEach { NSWorkspace.shared.open($0.url) } } label: { Label("Open in Default Player", systemImage: "arrow.up.forward.app") }
        Button { NSWorkspace.shared.activateFileViewerSelecting(targets.map(\.url)) } label: {
            Label("Reveal in Finder", systemImage: "folder")
        }
        if targets.count == 1, let note = rec.note {
            Button { NotesViewerWindowController.present(fileURL: store.url(of: note)) } label: {
                Label("Open linked note", systemImage: "doc.text")
            }
        }
        if targets.count == 1 {
            RetranscribeMenu { retranscribe([rec], engine: $0) }
        } else {
            Button { selection = Set(targets.map(\.url)); confirmRetranscribe = true } label: {
                Label("Re-transcribe \(targets.count)…", systemImage: "arrow.triangle.2.circlepath")
            }
        }
        Button { copyPaths(targets) } label: { Label("Copy path\(targets.count == 1 ? "" : "s")", systemImage: "doc.on.doc") }
        Divider()
        Button(role: .destructive) { selection = Set(targets.map(\.url)); confirmTrash = true } label: {
            Label("Move \(targets.count == 1 ? "to Trash" : "\(targets.count) to Trash")…", systemImage: "trash")
        }
    }

    // MARK: Bulk bar

    private var bulkBar: some View {
        HStack(spacing: 10) {
            Text("\(selection.count) selected · \(byteString(selected.reduce(0) { $0 + $1.size }))")
                .font(.callout.weight(.medium))
            Button("Select All") { selection = Set(sorted.map(\.url)) }.buttonStyle(.link)
            if !unlinked.isEmpty {
                Button("Select No-Note (\(unlinked.count))") { selection = Set(unlinked.map(\.url)) }.buttonStyle(.link)
            }
            Spacer()
            Button { NSWorkspace.shared.activateFileViewerSelecting(selected.map(\.url)) } label: {
                Label("Reveal", systemImage: "folder")
            }
            Button { copyPaths(selected) } label: { Label("Copy Paths", systemImage: "doc.on.doc") }
            Button { confirmRetranscribe = true } label: { Label("Re-transcribe", systemImage: "arrow.triangle.2.circlepath") }
            Button(role: .destructive) { confirmTrash = true } label: { Label("Trash", systemImage: "trash") }
            Button { selection = [] } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).help("Clear selection")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: Saved views

    private func captureView() -> [String: String] {
        ["link": linkFilter.rawValue, "range": range.rawValue, "scopeKind": scopeKind, "scopeID": scopeID,
         "grouping": grouping.rawValue, "sort": sort.rawValue, "query": query]
    }

    private func applyView(_ v: [String: String]) {
        linkFilter = v["link"].flatMap(RecordingLinkFilter.init(rawValue:)) ?? .all
        range = v["range"].flatMap(DateRange.init(rawValue:)) ?? .all
        scopeKind = v["scopeKind"] ?? ""
        scopeID = v["scopeID"] ?? ""
        grouping = v["grouping"].flatMap(RecordingGrouping.init(rawValue:)) ?? .month
        sort = v["sort"].flatMap(RecordingSort.init(rawValue:)) ?? .newest
        query = v["query"] ?? ""
    }

    // MARK: Loading

    /// Enumerate `<notes>/Audio/` (recursively) for audio files, each resolved to its note: by the
    /// note's `gw_audio` front-matter first (the real link — it survives a renamed note or an
    /// imported file), then by matching filename stem.
    private func reload() {
        let byAudio = notesByLinkedAudio()
        recordings = store.audioRecordings().map { url in
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let note = byAudio[url.standardizedFileURL.path] ?? linkedNote(forStem: url)
            return Rec(url: url, date: vals?.contentModificationDate ?? .distantPast,
                       size: Int64(vals?.fileSize ?? 0), note: note, account: account(of: note))
        }
        selection = selection.filter { sel in recordings.contains { $0.url == sel } }
    }

    private func account(of note: CatalogNote?) -> String? {
        guard let note else { return nil }
        if let p = note.projectIDs.first, let org = store.org(forProject: p) { return org.name }
        return note.orgIDs.first.flatMap { store.org($0)?.name }
    }

    /// Notes keyed by the (standardised) path of the recording their `gw_audio` field names.
    private func notesByLinkedAudio() -> [String: CatalogNote] {
        var map: [String: CatalogNote] = [:]
        for note in store.doc.notes {
            if let audio = store.audioURL(of: note) { map[audio.standardizedFileURL.path] = note }
        }
        return map
    }

    /// Fallback link: a note file with the same filename stem (how a live meeting names its recording).
    private func linkedNote(forStem audioURL: URL) -> CatalogNote? {
        let stem = audioURL.deletingPathExtension().lastPathComponent
        return store.doc.notes.first {
            URL(fileURLWithPath: $0.filePath).deletingPathExtension().lastPathComponent == stem
        }
    }

    // MARK: Actions

    /// Re-transcribe each recording into a new note, one after another. A single recording opens
    /// its new note; a batch only reports the count (no window per file).
    private func retranscribe(_ recs: [Rec], engine: EngineTier? = nil) {
        guard !recs.isEmpty else { return }
        busyIDs.formUnion(recs.map(\.url))
        Task { @MainActor in
            var made = 0
            for rec in recs {
                status = "Re-transcribing \(made + 1) of \(recs.count)…"
                let source = rec.note ?? CatalogNote(filePath: "", title: "")
                if let newURL = await AudioImportService.shared.regenerate(fromAudio: rec.url, like: source, engine: engine) {
                    made += 1
                    if recs.count == 1 { NotesViewerWindowController.present(fileURL: newURL) }
                }
                busyIDs.remove(rec.url)
            }
            status = made == recs.count ? "\(made) new note\(made == 1 ? "" : "s") created."
                                        : "\(made) of \(recs.count) re-transcribed."
            reload()
        }
    }

    /// Safe delete — move the files to the Trash and drop each note's `gw_audio` link.
    private func trash(_ recs: [Rec]) {
        recs.forEach { store.trashRecording(at: $0.url, unlinkFrom: $0.note) }
        status = "Moved \(recs.count) recording\(recs.count == 1 ? "" : "s") to Trash."
        selection = []
        reload()
    }

    private func copyPaths(_ recs: [Rec]) {
        Clipboard.plain(recs.map(\.url.path).joined(separator: "\n"))
        status = "Copied \(recs.count) path\(recs.count == 1 ? "" : "s")."
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
