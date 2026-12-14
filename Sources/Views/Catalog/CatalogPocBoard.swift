import SwiftUI

// MARK: - POC Board
//
// The POC Tracker as a Kanban board: one column per lifecycle phase, one card per POC.
// Pure presentation over the rows the tracker has already filtered and sorted; selecting a
// card selects the POC exactly as a list row does.

struct PocBoard: View {
    let rows: [PocRow]
    @Binding var selID: String?

    /// Open phases always show (so an empty "Active" column still reads as a lane); closed
    /// phases appear only when something is in them.
    private var columns: [(phase: PocPhase, rows: [PocRow])] {
        PocPhase.allCases.sorted { $0.order < $1.order }.compactMap { phase in
            let inPhase = rows.filter { $0.poc.phase == phase }
            let isClosed = phase == .passed || phase == .failed
            return (isClosed && inPhase.isEmpty) ? nil : (phase, inPhase)
        }
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: CatalogTheme.Space.m) {
                ForEach(columns, id: \.phase) { column in
                    lane(column.phase, column.rows)
                }
            }
            .padding(CatalogTheme.Space.m)
        }
    }

    private func lane(_ phase: PocPhase, _ cards: [PocRow]) -> some View {
        VStack(alignment: .leading, spacing: CatalogTheme.Space.s) {
            HStack(spacing: 6) {
                Circle().fill(phase.tint).frame(width: 8, height: 8)
                Text(phase.label).font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(cards.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            ScrollView {
                LazyVStack(spacing: CatalogTheme.Space.s) {
                    ForEach(cards) { card($0) }
                    if cards.isEmpty {
                        Text("Nothing here").font(.caption).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity).padding(.vertical, CatalogTheme.Space.l)
                    }
                }
            }
        }
        .padding(CatalogTheme.Space.s)
        .frame(width: 250)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: CatalogTheme.Radius.card, style: .continuous)
            .fill(Color.primary.opacity(0.04)))
    }

    private func card(_ r: PocRow) -> some View {
        let selected = selID == r.id
        let shape = RoundedRectangle(cornerRadius: CatalogTheme.Radius.card, style: .continuous)
        return Button { selID = r.id } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: r.state.icon).foregroundStyle(r.state.color).font(.caption)
                    Text(r.poc.name).font(.callout.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                }
                Text(r.project.name + " · " + r.accountPath)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if r.total > 0 {
                    HStack(spacing: 6) {
                        ProgressView(value: r.progress).tint(r.state.color)
                        Text("\(r.passed)/\(r.total)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if let deadline = r.deadline {
                    Label(deadline.formatted(date: .abbreviated, time: .omitted), systemImage: "calendar")
                        .font(.caption2)
                        .foregroundStyle(deadline < Date() && r.poc.phase.isOpenLane ? .red : .secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(CatalogTheme.Space.s)
            .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08),
                                        lineWidth: selected ? 2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(r.poc.name), \(r.poc.phase.label)")
    }
}

private extension PocPhase {
    /// Whether the POC is still in flight (a past deadline only matters then).
    var isOpenLane: Bool { self != .passed && self != .failed }
}
