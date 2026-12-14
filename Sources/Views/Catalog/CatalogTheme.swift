import SwiftUI

// MARK: - Catalog Theme
//
// Design tokens and the small shared components of the Catalog's visual system, so every
// surface uses the same radii, spacing and chips instead of re-deriving them. Phase 1 of the
// Catalog revamp: nothing here changes behaviour, it is the vocabulary the screens are built from.

enum CatalogTheme {
    enum Space { static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24 }
    enum Radius { static let chip: CGFloat = 6, control: CGFloat = 8, card: CGFloat = 12 }

    /// A hairline that adapts to light/dark.
    static let stroke = Color.primary.opacity(0.08)
    /// Raised surface behind cards.
    static let surface = Color(nsColor: .controlBackgroundColor)
}

// MARK: Card

/// A rounded, softly outlined surface — the building block of dashboards and detail headers.
struct CatalogCard<Content: View>: View {
    var padding: CGFloat = CatalogTheme.Space.l
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: CatalogTheme.Radius.card, style: .continuous).fill(CatalogTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: CatalogTheme.Radius.card, style: .continuous).stroke(CatalogTheme.stroke))
    }
}

// MARK: Chip

/// A compact status / metadata chip, tinted by meaning.
struct StatusChip: View {
    let text: String
    var systemImage: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 9, weight: .semibold)) }
            Text(text).lineLimit(1)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 7).padding(.vertical, 2.5)
        .background(Capsule().fill(tint.opacity(0.14)))
    }
}

// MARK: Header & empty state

/// A section title with an optional subtitle and trailing accessory.
struct CatalogHeader<Accessory: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold))
                if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            accessory()
        }
    }
}

extension CatalogHeader where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle, accessory: { EmptyView() })
    }
}

/// The right-hand pane's frame: a quiet header naming what is selected, then the content.
/// One container for every detail/inspector so they share width, background and header.
struct InspectorContainer<Content: View>: View {
    let kind: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(kind.uppercased())
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, CatalogTheme.Space.l).padding(.vertical, CatalogTheme.Space.s)
            Divider()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.background)
    }
}

// MARK: Monogram & record header

/// A circular initial in a tint — the visual identity of an organisation, project or person
/// when there is no logo or photo.
struct Monogram: View {
    let text: String
    var tint: Color = .accentColor
    var size: CGFloat = 28
    var square = false

    private var initials: String {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.prefix(2).compactMap { $0.first }
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }

    var body: some View {
        let shape: AnyShape = square ? AnyShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)) : AnyShape(Circle())
        return Text(initials)
            .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: shape)
    }
}

/// One line in a list: identity, title, a quiet subtitle, and an optional trailing accessory.
struct EntityRow<Accessory: View>: View {
    let title: String
    var subtitle: String?
    var tint: Color = .accentColor
    var square = false
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 10) {
            Monogram(text: title, tint: tint, size: 28, square: square)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            accessory()
        }
        .padding(.vertical, 2)
    }
}

extension EntityRow where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, tint: Color = .accentColor, square: Bool = false) {
        self.init(title: title, subtitle: subtitle, tint: tint, square: square, accessory: { EmptyView() })
    }
}

/// One tile of a `SummaryStrip`.
struct SummaryTile: Identifiable {
    let id: String
    let label: String
    let value: Int
    var tint: Color = .secondary
    var systemImage: String?
    var isSelected = false
    var action: (() -> Void)?
}

/// A row of tappable headline numbers at the top of a list (Open / Overdue / Due soon …).
/// A tile with an action doubles as a filter shortcut; the selected tile is outlined.
struct SummaryStrip: View {
    let tiles: [SummaryTile]

    var body: some View {
        HStack(spacing: CatalogTheme.Space.s) {
            ForEach(tiles) { tile in
                let shape = RoundedRectangle(cornerRadius: CatalogTheme.Radius.card, style: .continuous)
                Button { tile.action?() } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if let icon = tile.systemImage {
                                Image(systemName: icon).font(.caption2).foregroundStyle(tile.tint)
                            }
                            Text(tile.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text("\(tile.value)").font(.title2.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(tile.value > 0 ? tile.tint : .secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, CatalogTheme.Space.m).padding(.vertical, CatalogTheme.Space.s)
                    .background(shape.fill(tile.tint.opacity(tile.isSelected ? 0.14 : 0.06)))
                    .overlay(shape.strokeBorder(tile.tint.opacity(tile.isSelected ? 0.5 : 0), lineWidth: 1))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .disabled(tile.action == nil)
                .accessibilityLabel("\(tile.label), \(tile.value)")
            }
        }
    }
}

/// A figure and its caption, for the stat strip under a record's title.
struct RecordStat: Identifiable {
    let id = UUID()
    let value: String
    let label: String
}

/// The shared top of an organisation, project, person or note page: identity, title, a line of
/// chips (relationship, stage, type) and a strip of numbers. The editable form sits beneath it.
struct RecordHeader<Chips: View>: View {
    let title: String
    var subtitle: String?
    var tint: Color = .accentColor
    var square = false
    var stats: [RecordStat] = []
    @ViewBuilder var chips: () -> Chips

    var body: some View {
        VStack(alignment: .leading, spacing: CatalogTheme.Space.m) {
            HStack(alignment: .center, spacing: CatalogTheme.Space.m) {
                Monogram(text: title, tint: tint, size: 52, square: square)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title.isEmpty ? "Untitled" : title)
                        .font(.title2.weight(.semibold)).lineLimit(2)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    HStack(spacing: 6) { chips() }
                }
                Spacer(minLength: 0)
            }
            if !stats.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(stats.enumerated()), id: \.element.id) { i, stat in
                        if i > 0 { Divider().frame(height: 26) }
                        VStack(spacing: 1) {
                            Text(stat.value).font(.title3.weight(.semibold)).monospacedDigit()
                            Text(stat.label).font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, CatalogTheme.Space.s)
                .background(RoundedRectangle(cornerRadius: CatalogTheme.Radius.card, style: .continuous)
                    .fill(Color.primary.opacity(0.04)))
            }
        }
        .padding(.horizontal, CatalogTheme.Space.l).padding(.top, CatalogTheme.Space.l).padding(.bottom, CatalogTheme.Space.s)
    }
}

extension RecordHeader where Chips == EmptyView {
    init(title: String, subtitle: String? = nil, tint: Color = .accentColor, square: Bool = false, stats: [RecordStat] = []) {
        self.init(title: title, subtitle: subtitle, tint: tint, square: square, stats: stats, chips: { EmptyView() })
    }
}

/// Short "3 Dec" / "2 weeks ago" text for a record's most recent activity.
func catalogRecency(_ date: Date?) -> String {
    guard let date else { return "—" }
    return date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
}
