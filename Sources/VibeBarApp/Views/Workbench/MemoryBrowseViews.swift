import SwiftUI
import VibeBarCore

/// Workbench → Memory → Browse: every note, grouped by the hub it is filed
/// under, in the Skills page's grammar — a toolbar over one lazily drawn
/// list, foldable group headings, one-line rows with tags.
///
/// Everything drawn here is a value `MemoryController` already computed off
/// the main actor: the summary of group headings, and rows only for the
/// groups that are open. Nothing in `body` filters, sorts or reads a note.
struct MemoryBrowseView: View {
    let density: Theme.Density
    @ObservedObject var controller: MemoryController
    @Binding var selectedID: String?

    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            toolbar
            list
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            text = controller.browseFilter.text
            controller.setBrowsing(true)
        }
        .onDisappear { controller.setBrowsing(false) }
        .onChange(of: text) { _, newValue in
            var filter = controller.browseFilter
            filter.text = newValue
            controller.setBrowseFilter(filter)
        }
    }

    // MARK: Toolbar

    /// One row: the filter field and the three menus scroll sideways when
    /// the column is narrow; the count and the indexing state stay put.
    private var toolbar: some View {
        HStack(spacing: 8) {
            WorkbenchSearchField(
                placeholder: L10n.Workbench.Memory.Search.placeholder,
                text: $text,
                clearLabel: L10n.Common.clear,
                density: density,
                width: 180
            )
            // Titled menus when they fit, glyphs alone in a narrow column.
            ViewThatFits(in: .horizontal) {
                menus(compact: false)
                menus(compact: true)
            }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                if controller.isIndexing {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 12, height: 12)
                        .help(L10n.Workbench.Memory.Binding.indexing)
                }
                if let summary = controller.browseSummary {
                    Text(MemoryBrowseLabels.count(shown: summary.shown, total: summary.total, narrowing: summary.filter.isNarrowing))
                }
            }
            .font(.system(size: max(10, density.resetCountdownFontSize), design: .rounded).monospacedDigit())
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .workbenchToolbarSurface()
    }

    private func menus(compact: Bool) -> some View {
        HStack(spacing: 7) {
            kindMenu(compact: compact)
            statusMenu(compact: compact)
            sortMenu(compact: compact)
        }
        .fixedSize()
    }

    private func kindMenu(compact: Bool) -> some View {
        Menu {
            Picker(selection: filterBinding(\.kind)) {
                Text(L10n.Common.all).tag(MemoryNoteKind?.none)
                ForEach(MemoryNoteKind.allCases, id: \.self) { kind in
                    Label(kind.rawValue, systemImage: MemoryBrowseLabels.symbol(kind: kind.rawValue))
                        .tag(Optional(kind))
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            menuLabel(
                systemImage: "square.stack.3d.up",
                title: controller.browseFilter.kind?.rawValue ?? L10n.Common.all,
                active: controller.browseFilter.kind != nil,
                compact: compact
            )
        }
        .menuStyle(.button)
        .buttonStyle(.vibeBar(cornerRadius: 11))
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func statusMenu(compact: Bool) -> some View {
        Menu {
            Picker(selection: filterBinding(\.status)) {
                Text(L10n.Common.all).tag(MemoryNoteStatus?.none)
                ForEach(MemoryNoteStatus.allCases, id: \.self) { status in
                    Text(status.rawValue).tag(Optional(status))
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            menuLabel(
                systemImage: "circle.dashed",
                title: controller.browseFilter.status?.rawValue ?? L10n.Workbench.Sessions.Insights.Status.filter,
                active: controller.browseFilter.status != nil,
                compact: compact
            )
        }
        .menuStyle(.button)
        .buttonStyle(.vibeBar(cornerRadius: 11))
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func sortMenu(compact: Bool) -> some View {
        Menu {
            Picker(selection: filterBinding(\.sort)) {
                ForEach(MemoryBrowseSort.allCases, id: \.self) { sort in
                    Text(MemoryBrowseLabels.sort(sort)).tag(sort)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            menuLabel(
                systemImage: "arrow.up.arrow.down",
                title: MemoryBrowseLabels.sort(controller.browseFilter.sort),
                active: false,
                compact: compact
            )
        }
        .menuStyle(.button)
        .buttonStyle(.vibeBar(cornerRadius: 11))
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.Workbench.Sessions.Filter.sort)
    }

    @ViewBuilder
    private func menuLabel(systemImage: String, title: String, active: Bool, compact: Bool) -> some View {
        if compact {
            Image(systemName: systemImage)
                .font(.system(size: max(10, density.segmentedFontSize - 1), weight: .semibold))
                .frame(minHeight: 28)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .porcelainToolbarButton()
                .help(title)
        } else {
            WorkbenchToolbarLabel(systemImage: systemImage, title: title, density: density)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .porcelainToolbarButton()
        }
    }

    /// Writes a menu pick straight into the controller's filter (no debounce).
    private func filterBinding<Value>(_ path: WritableKeyPath<MemoryBrowseFilter, Value>) -> Binding<Value> {
        let controller = controller
        return Binding(
            get: { controller.browseFilter[keyPath: path] },
            set: { value in
                var filter = controller.browseFilter
                filter[keyPath: path] = value
                controller.setBrowseFilter(filter)
            }
        )
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if let summary = controller.browseSummary {
            LazyScrollContainer {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if summary.shown == 0, summary.filter.isNarrowing,
                           !summary.sections.contains(where: { !$0.isLoaded }) {
                            Text(L10n.Workbench.Filter.noMatches)
                                .font(.system(size: density.subtitleFontSize))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                        ForEach(summary.sections) { section in
                            sectionView(section)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
                .scrollIndicators(.automatic)
            }
            .cardSurface(density: density)
            .frame(maxHeight: .infinity)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.Status.Indicator.loading).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: MemoryBrowseSectionSummary) -> some View {
        let isOpen = controller.browseOpenSections.contains(section.section)
        MemoryBrowseSectionHeader(
            density: density,
            section: section,
            isOpen: isOpen,
            toggle: { controller.toggleBrowseSection(section.section) }
        )
        if isOpen {
            if section.isLoaded {
                ForEach(section.groups) { group in
                    groupView(group)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                    Text(L10n.Status.Indicator.loading)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
                .padding(.leading, 26)
            }
        }
    }

    @ViewBuilder
    private func groupView(_ group: MemoryBrowseGroup) -> some View {
        let isOpen = controller.isBrowseGroupExpanded(group.id)
        MemoryBrowseGroupHeader(
            density: density,
            group: group,
            isOpen: isOpen,
            toggle: { controller.toggleBrowseGroup(group.id) }
        )
        .equatable()
        if isOpen {
            if let page = controller.browsePages[group.id] {
                ForEach(page.rows) { row in
                    MemoryBrowseRowView(
                        density: density,
                        row: row,
                        isSelected: row.handle == selectedID,
                        select: {
                            selectedID = row.handle
                            controller.loadPreview(id: row.handle)
                        }
                    )
                    .equatable()
                }
                if page.hasMore {
                    Button {
                        controller.showMoreBrowseRows(group.id)
                    } label: {
                        Text(L10n.Usage.Table.loadMore(remaining: page.total - page.rows.count))
                            .font(.system(size: max(10, density.resetCountdownFontSize)))
                            .foregroundStyle(Color.accentColor)
                            .padding(.vertical, 8)
                            .padding(.leading, MemoryBrowseRowView.indent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.vibeBar)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .padding(.vertical, 6)
                    .padding(.leading, MemoryBrowseRowView.indent)
            }
        }
    }
}

/// A section's heading: the hub-filed notes, a segregated domain, or the
/// cold folders. A click folds it.
private struct MemoryBrowseSectionHeader: View {
    let density: Theme.Density
    let section: MemoryBrowseSectionSummary
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 12)
                Image(systemName: MemoryBrowseLabels.symbol(section: section.section))
                    .font(.system(size: max(10, density.subtitleFontSize - 1), weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(MemoryBrowseLabels.title(section: section.section))
                    .font(.system(size: density.subtitleFontSize, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(MemoryBrowseLabels.sectionCount(section))
                    .font(.system(size: max(10, density.resetCountdownFontSize - 1)).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, density.cardSpacing + 6)
            .padding(.bottom, density.cardSpacing / 2 + 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.vibeBar)
        .accessibilityAddTraits(isOpen ? [.isSelected] : [])
    }
}

/// One group's heading, in the Skills page's style: chevron, mark, the hub
/// title over a count line, the hub's kind as a tag.
private struct MemoryBrowseGroupHeader: View, Equatable {
    let density: Theme.Density
    let group: MemoryBrowseGroup
    let isOpen: Bool
    let toggle: () -> Void

    /// The count line and "Other" are localized in `body`, so a language
    /// change with no data change must still fail the comparison.
    private let language = LanguageStamp.current

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.group == rhs.group && lhs.isOpen == rhs.isOpen && lhs.density == rhs.density
            && lhs.language == rhs.language
    }

    @State private var isHovering = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 12)
                WorkbenchListMark(
                    systemImage: MemoryBrowseLabels.symbol(group: group),
                    tint: group.kind == .hub ? .accentColor : .secondary,
                    size: 22
                )
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(MemoryBrowseLabels.title(group: group))
                            .font(.system(size: max(12, density.bucketTitleFontSize - 0.5), weight: .semibold,
                                          design: group.kind == .folder ? .monospaced : .default))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let hubKind = group.hubKind {
                            WorkbenchTag(title: hubKind, density: density)
                        }
                    }
                    Text(MemoryBrowseLabels.countLine(group))
                        .font(.system(size: max(10, density.resetCountdownFontSize - 1)).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .workbenchListRow(isHovering: isHovering, verticalPadding: 6)
        }
        .buttonStyle(.vibeBar)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isOpen ? [.isSelected] : [])
    }
}

/// One note on one line: kind glyph, title, tags for what is not ordinary
/// (status, stale, pinned), the trust hint and the day it was updated.
private struct MemoryBrowseRowView: View, Equatable {
    static let indent: CGFloat = 46

    let density: Theme.Density
    let row: MemoryBrowseRow
    let isSelected: Bool
    let select: () -> Void

    /// The stale badge and the date are localized in `body` (`LanguageStamp`).
    private let language = LanguageStamp.current

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected && lhs.density == rhs.density
            && lhs.language == rhs.language
    }

    @State private var isHovering = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 7) {
                Image(systemName: MemoryBrowseLabels.symbol(kind: row.kind))
                    .font(.system(size: max(9, density.resetCountdownFontSize - 2), weight: .semibold))
                    .foregroundStyle(row.isHub ? Color.accentColor : Color.secondary)
                    .frame(width: 14)
                    .help(row.kind ?? "")
                Text(row.title)
                    .font(.system(size: max(12, density.subtitleFontSize), weight: row.isHub ? .semibold : .regular))
                    .foregroundStyle(row.status == .active || row.status == .candidate ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if row.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.orange)
                }
                if row.status != .active {
                    WorkbenchTag(title: row.status.rawValue, tint: MemoryBrowseLabels.tint(status: row.status), density: density)
                }
                if row.stale {
                    WorkbenchTag(title: L10n.Workbench.Memory.Review.Category.stale, tint: .orange, density: density)
                }
                Spacer(minLength: 6)
                if let symbol = MemoryBrowseLabels.trustSymbol(row) {
                    Image(systemName: symbol)
                        .font(.system(size: max(9, density.resetCountdownFontSize - 2), weight: .semibold))
                        .foregroundStyle(row.stale ? Color.orange : Color.secondary.opacity(0.7))
                }
                if let updated = row.updated {
                    Text(AppLocale.string(updated, template: "yMMMd"))
                        .font(.system(size: max(10, density.resetCountdownFontSize - 1)).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.leading, MemoryBrowseRowView.indent - 6)
            .padding(.trailing, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : .clear)
            )
            .workbenchListRow(isHovering: isHovering && !isSelected, verticalPadding: 5)
        }
        .buttonStyle(.vibeBar)
        .onHover { isHovering = $0 }
        // The full § 6 trust tag and the scope, as agents read them.
        .help(row.scope + " " + row.trust)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
