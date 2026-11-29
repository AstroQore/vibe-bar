import SwiftUI
import VibeBarCore

/// Workbench → Library → Memory: the bound vault, search, recent and pinned
/// notes, the review queue, and a preview of one note.
///
/// The page only draws values `MemoryController` already computed off the
/// main actor; nothing in `body` reads a file, parses a note or queries the
/// index. Lists are lazy, and the search field hands the query to the
/// controller, which debounces it.
struct MemoryPage: View {
    let density: Theme.Density
    @ObservedObject var controller: MemoryController
    @EnvironmentObject private var settingsStore: SettingsStore

    @State private var query = ""
    @State private var selectedID: String?
    @State private var chosenVaultID: String?
    @State private var confirmTakeOver = false

    var body: some View {
        HStack(alignment: .top, spacing: density.interSectionSpacing) {
            VStack(alignment: .leading, spacing: density.interSectionSpacing) {
                bindingCard
                if controller.state.isReady {
                    searchField
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: density.interSectionSpacing) {
                            lists
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Spacer(minLength: 0)
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if controller.state.isReady {
                previewColumn
                    .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(.horizontal, density.popoverPaddingH)
        .padding(.vertical, density.popoverPaddingV)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { controller.evaluate() }
        .onChange(of: query) { _, newValue in controller.search(newValue) }
        .confirmationDialog(MemoryStrings.takeOverConfirm, isPresented: $confirmTakeOver) {
            Button(MemoryStrings.takeOver) { controller.takeOverGenerator() }
        }
    }

    // MARK: Binding

    private var bindingCard: some View {
        SettingsSectionCard(title: MemoryStrings.bindingTitle, density: density) {
            Text(MemoryStrings.bindingIntro).font(.caption).foregroundStyle(.secondary)
            switch controller.state {
            case .unbound:
                vaultPicker
            case let .ready(candidate, _):
                HStack(spacing: 8) {
                    Label(candidate.name, systemImage: "books.vertical").font(.system(size: 12.5, weight: .semibold))
                    Text(MemoryStrings.ready).font(.caption).foregroundStyle(.green)
                    if controller.isIndexing {
                        ProgressView().controlSize(.small)
                        Text(MemoryStrings.indexing).font(.caption).foregroundStyle(.secondary)
                    } else if let overview = controller.overview {
                        Text(MemoryStrings.noteCount(overview.noteCount)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(MemoryStrings.rebuild) { controller.reindex(rebuild: true) }
                        .buttonStyle(WorkbenchPillButtonStyle())
                        .disabled(controller.isIndexing)
                    Button(MemoryStrings.unbind) { controller.unbind() }
                        .buttonStyle(WorkbenchPillButtonStyle())
                }
                if let overview = controller.overview {
                    HStack(spacing: 8) {
                        Text(overview.isGenerator ? MemoryStrings.generatorThis : MemoryStrings.generatorOther)
                            .font(.caption).foregroundStyle(.secondary)
                        if !overview.isGenerator {
                            Button(MemoryStrings.takeOver) { confirmTakeOver = true }
                                .buttonStyle(WorkbenchPillButtonStyle())
                        }
                    }
                }
            case let .initialisable(candidate):
                Label(candidate.name, systemImage: "books.vertical").font(.system(size: 12.5, weight: .semibold))
                Text(MemoryStrings.initialiseDetail).font(.caption)
                HStack {
                    Button(MemoryStrings.initialise) { controller.initialise() }
                        .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                    Button(MemoryStrings.unbind) { controller.unbind() }
                        .buttonStyle(WorkbenchPillButtonStyle())
                }
            case let .needsMigration(candidate, reason):
                Label(candidate.name, systemImage: "books.vertical").font(.system(size: 12.5, weight: .semibold))
                Text(MemoryStrings.needsMigration(reason)).font(.caption).foregroundStyle(.orange)
                Button(MemoryStrings.unbind) { controller.unbind() }.buttonStyle(WorkbenchPillButtonStyle())
            case let .missing(_, _, reason):
                Text(missingText(reason)).font(.caption).foregroundStyle(.orange)
                HStack {
                    vaultPicker
                    Button(MemoryStrings.unbind) { controller.unbind() }.buttonStyle(WorkbenchPillButtonStyle())
                }
            }
            if let message = controller.message {
                Text(message).font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var vaultPicker: some View {
        if controller.candidates.isEmpty {
            Text(MemoryStrings.noVaults).font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 8) {
                Picker(MemoryStrings.choose, selection: $chosenVaultID) {
                    Text(MemoryStrings.choose).tag(String?.none)
                    ForEach(controller.candidates) { candidate in
                        Text(candidate.name).tag(Optional(candidate.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 260)
                Button(MemoryStrings.bind) {
                    if let candidate = controller.candidates.first(where: { $0.id == chosenVaultID }) {
                        controller.bind(candidate)
                    }
                }
                .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                .disabled(chosenVaultID == nil)
            }
        }
    }

    private func missingText(_ reason: MemoryBindingState.MissingReason) -> String {
        switch reason {
        case .notInRegistry: MemoryStrings.missingRegistry
        case .pathMissing: MemoryStrings.missingPath
        case .pathChanged: MemoryStrings.missingMoved
        case .outsideDemoHome: MemoryStrings.missingDemo
        }
    }

    // MARK: Lists

    private var searchField: some View {
        TextField(MemoryStrings.searchPlaceholder, text: $query)
            .textFieldStyle(.roundedBorder)
            .vibeBarSystemControlFocus()
    }

    @ViewBuilder
    private var lists: some View {
        if let results = controller.searchResults, !query.isEmpty {
            group(MemoryStrings.results, rows: results.map(MemoryRowModel.init(item:)))
        } else if let overview = controller.overview {
            if !overview.pinned.isEmpty {
                group(MemoryStrings.pinned, rows: overview.pinned.map(MemoryRowModel.init(row:)))
            }
            group(MemoryStrings.recent, rows: overview.recent.map(MemoryRowModel.init(row:)))
            reviewGroup(overview.review)
        }
    }

    private func group(_ title: String, rows: [MemoryRowModel]) -> some View {
        SettingsSectionCard(title: title, density: density) {
            if rows.isEmpty {
                Text(MemoryStrings.empty).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    MemoryRowView(row: row, isSelected: row.id == selectedID) {
                        selectedID = row.id
                        controller.loadPreview(id: row.id)
                    }
                }
            }
        }
    }

    private func reviewGroup(_ entries: [MemoryReviewEntry]) -> some View {
        SettingsSectionCard(title: MemoryStrings.review, density: density) {
            if entries.isEmpty {
                Text(MemoryStrings.reviewEmpty).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(entries.prefix(100).enumerated()), id: \.offset) { _, entry in
                    MemoryRowView(
                        row: MemoryRowModel(entry: entry),
                        isSelected: entry.id == selectedID
                    ) {
                        selectedID = entry.id
                        controller.loadPreview(id: entry.id)
                    }
                }
            }
        }
    }

    // MARK: Preview

    private var previewColumn: some View {
        SettingsSectionCard(title: controller.preview?.title ?? MemoryStrings.title, density: density) {
            if let preview = controller.preview, controller.previewID == selectedID {
                HStack(spacing: 6) {
                    Text([preview.kind ?? "note", preview.scope, preview.status].joined(separator: " · "))
                    Text(preview.trust).foregroundStyle(.secondary)
                }
                .font(.caption)
                Button(MemoryStrings.openInObsidian) { controller.openInObsidian(preview.link) }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                ScrollView {
                    Text(preview.text)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if selectedID != nil, controller.previewID == selectedID, controller.previewMissing {
                Text(MemoryStrings.previewMissing).font(.caption).foregroundStyle(.secondary)
            } else if selectedID != nil {
                Text(MemoryStrings.loading).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(MemoryStrings.empty).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// What one list row shows, built once per published value.
private struct MemoryRowModel: Hashable {
    let id: String
    let title: String
    let detail: String
    let badge: String?

    init(row: MemoryOverview.Row) {
        id = row.id
        title = row.title
        detail = [row.kind ?? "note", row.scope, row.trust].joined(separator: " · ")
        badge = row.pinned ? "pin" : nil
    }

    init(item: MemorySearchItem) {
        id = item.id
        title = item.title
        detail = [item.kind ?? "note", item.scope, item.trust].joined(separator: " · ")
        badge = item.flags.contains("stale") ? "stale" : nil
    }

    init(entry: MemoryReviewEntry) {
        id = entry.id
        title = entry.title
        detail = entry.reason
        badge = MemoryStrings.category(entry.category)
    }
}

private struct MemoryRowView: View {
    let row: MemoryRowModel
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if let badge = row.badge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                }
                Text(row.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
