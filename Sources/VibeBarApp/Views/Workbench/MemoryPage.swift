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
    /// Overview (the vault, search, pinned, recent and the review queue) or
    /// Browse (every note, grouped by hub). Per window, never persisted.
    @State private var mode: Mode = .overview

    enum Mode: Hashable, CaseIterable {
        case overview, browse

        var title: String {
            switch self {
            case .overview: L10n.Popover.Tab.overview
            case .browse: L10n.Common.all
            }
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: density.interSectionSpacing) {
            VStack(alignment: .leading, spacing: density.interSectionSpacing) {
                if controller.state.isReady {
                    modePicker
                }
                if !controller.state.isReady || mode == .overview {
                    bindingCard
                }
                if controller.state.isReady {
                    switch mode {
                    case .overview:
                        searchField
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: density.interSectionSpacing) {
                                lists
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    case .browse:
                        MemoryBrowseView(density: density, controller: controller, selectedID: $selectedID)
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
        .onAppear {
            controller.evaluate()
            if controller.demoBrowseRequested { mode = .browse }
        }
        .onChange(of: controller.demoBrowseRequested) { _, requested in
            if requested { mode = .browse }
        }
        .onChange(of: controller.demoSelection) { _, id in
            if let id { selectedID = id }
        }
        .onChange(of: query) { _, newValue in controller.search(newValue) }
        .confirmationDialog(L10n.Workbench.Memory.Binding.Generator.confirm, isPresented: $confirmTakeOver) {
            Button(L10n.Workbench.Memory.Binding.Generator.takeOver) { controller.takeOverGenerator() }
        }
    }

    // MARK: Mode

    private var modePicker: some View {
        HStack(spacing: 8) {
            Picker(L10n.Workbench.Memory.title, selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 8)
            // Browse hides the vault card; its name stays in view.
            if mode == .browse, case let .ready(candidate, _) = controller.state {
                Label(candidate.name, systemImage: "books.vertical")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: Binding

    private var bindingCard: some View {
        SettingsSectionCard(title: L10n.Workbench.Memory.Binding.title, density: density) {
            Text(L10n.Workbench.Memory.Binding.intro).font(.caption).foregroundStyle(.secondary)
            switch controller.state {
            case .unbound:
                vaultPicker
            case let .ready(candidate, _):
                HStack(spacing: 8) {
                    Label(candidate.name, systemImage: "books.vertical").font(.system(size: 12.5, weight: .semibold))
                    Text(L10n.Settings.ready).font(.caption).foregroundStyle(.green)
                    if controller.isIndexing {
                        ProgressView().controlSize(.small)
                        Text(L10n.Workbench.Memory.Binding.indexing).font(.caption).foregroundStyle(.secondary)
                    } else if let overview = controller.overview {
                        Text(L10n.Workbench.Memory.Status.notes(count: overview.noteCount)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.Workbench.Memory.Binding.rebuild) { controller.reindex(rebuild: true) }
                        .buttonStyle(WorkbenchPillButtonStyle())
                        .disabled(controller.isIndexing)
                    Button(L10n.Workbench.Memory.Binding.unbind) { controller.unbind() }
                        .buttonStyle(WorkbenchPillButtonStyle())
                }
                if let overview = controller.overview {
                    HStack(spacing: 8) {
                        Text(overview.isGenerator ? L10n.Workbench.Memory.Binding.Generator.this : L10n.Workbench.Memory.Binding.Generator.other)
                            .font(.caption).foregroundStyle(.secondary)
                        if !overview.isGenerator {
                            Button(L10n.Workbench.Memory.Binding.Generator.takeOver) { confirmTakeOver = true }
                                .buttonStyle(WorkbenchPillButtonStyle())
                        }
                    }
                }
            case let .initialisable(candidate):
                Label(candidate.name, systemImage: "books.vertical").font(.system(size: 12.5, weight: .semibold))
                Text(L10n.Workbench.Memory.Binding.initialiseDetail).font(.caption)
                HStack {
                    Button(L10n.Workbench.Memory.Binding.initialise) { controller.initialise() }
                        .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                    Button(L10n.Workbench.Memory.Binding.unbind) { controller.unbind() }
                        .buttonStyle(WorkbenchPillButtonStyle())
                }
            case let .needsMigration(candidate, reason):
                Label(candidate.name, systemImage: "books.vertical").font(.system(size: 12.5, weight: .semibold))
                Text(L10n.Workbench.Memory.Binding.migration(reason: reason)).font(.caption).foregroundStyle(.orange)
                Button(L10n.Workbench.Memory.Binding.unbind) { controller.unbind() }.buttonStyle(WorkbenchPillButtonStyle())
            case let .missing(_, _, reason):
                Text(missingText(reason)).font(.caption).foregroundStyle(.orange)
                HStack {
                    vaultPicker
                    Button(L10n.Workbench.Memory.Binding.unbind) { controller.unbind() }.buttonStyle(WorkbenchPillButtonStyle())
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
            Text(L10n.Workbench.Memory.Binding.`none`).font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 8) {
                Picker(L10n.Workbench.Memory.Binding.choose, selection: $chosenVaultID) {
                    Text(L10n.Workbench.Memory.Binding.choose).tag(String?.none)
                    ForEach(controller.candidates) { candidate in
                        Text(candidate.name).tag(Optional(candidate.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 260)
                Button(L10n.Workbench.Memory.Binding.bind) {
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
        case .notInRegistry: L10n.Workbench.Memory.Binding.Missing.registry
        case .pathMissing: L10n.Workbench.Memory.Binding.Missing.path
        case .pathChanged: L10n.Workbench.Memory.Binding.Missing.moved
        case .outsideDemoHome: L10n.Workbench.Memory.Binding.Missing.demo
        }
    }

    // MARK: Lists

    private var searchField: some View {
        TextField(L10n.Workbench.Memory.Search.placeholder, text: $query)
            .textFieldStyle(.roundedBorder)
            .vibeBarSystemControlFocus()
    }

    @ViewBuilder
    private var lists: some View {
        if let results = controller.searchResults, !query.isEmpty {
            group(L10n.Workbench.Memory.results, rows: results.map(MemoryRowModel.init(item:)))
        } else if let overview = controller.overview {
            if !overview.pinned.isEmpty {
                group(L10n.Workbench.Memory.pinned, rows: overview.pinned.map(MemoryRowModel.init(row:)))
            }
            group(L10n.Workbench.Memory.recent, rows: overview.recent.map(MemoryRowModel.init(row:)))
            reviewGroup(overview.review)
        }
    }

    private func group(_ title: String, rows: [MemoryRowModel]) -> some View {
        SettingsSectionCard(title: title, density: density) {
            if rows.isEmpty {
                Text(L10n.Workbench.Memory.empty).font(.caption).foregroundStyle(.secondary)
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
        SettingsSectionCard(title: L10n.Workbench.Memory.review, density: density) {
            if entries.isEmpty {
                Text(L10n.Workbench.Memory.reviewEmpty).font(.caption).foregroundStyle(.secondary)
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
        SettingsSectionCard(title: controller.preview?.title ?? L10n.Workbench.Memory.title, density: density) {
            if let preview = controller.preview, controller.previewID == selectedID {
                HStack(spacing: 6) {
                    Text([preview.kind ?? "note", preview.scope, preview.status].joined(separator: " · "))
                    Text(preview.trust).foregroundStyle(.secondary)
                }
                .font(.caption)
                Button(L10n.Workbench.Memory.openInObsidian) { controller.openInObsidian(preview.link) }
                    .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                ScrollView {
                    Text(preview.text)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if selectedID != nil, controller.previewID == selectedID, controller.previewMissing {
                Text(L10n.Workbench.Memory.Preview.missing).font(.caption).foregroundStyle(.secondary)
            } else if selectedID != nil {
                Text(L10n.Status.Indicator.loading).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L10n.Workbench.Memory.empty).font(.caption).foregroundStyle(.secondary)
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
        badge = MemoryLabels.category(entry.category)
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
