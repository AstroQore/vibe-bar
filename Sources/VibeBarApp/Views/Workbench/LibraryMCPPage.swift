import AppKit
import SwiftUI
import VibeBarCore

/// The Library's MCP page, laid out like the Skills page: a toolbar with the
/// filter, the actions and a count per agent; then one list — every server
/// once, with the agents that have it as circles, then the servers agents
/// bring with their own plugins — and, folded at its foot, the agents'
/// configuration files. A file that cannot be read is raised above the list
/// instead, because it is the one thing on the page that needs the user.
struct LibraryMCPPage: View {
    let density: Theme.Density
    @ObservedObject var model: AgentLibraryManagerModel

    @State private var query = ""
    @State private var showsFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: density.interSectionSpacing) {
            toolbar
            LibraryMessage(message: model.message)
            if !problemFiles.isEmpty { problemStrip }
            list
        }
        .padding(.horizontal, density.popoverPaddingH).padding(.vertical, density.popoverPaddingV)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .libraryResourceChrome(model: model)
        .task {
            model.message = nil
            await model.reconcileOnAppear()
            await model.refresh(.mcp)
            await model.refresh(.provided)
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    WorkbenchSearchField(
                        placeholder: L10n.Workbench.Library.mcp,
                        text: $query,
                        clearLabel: L10n.Workbench.Skills.filterClear,
                        density: density
                    )
                    Button {
                        Task { await model.refresh(.mcp); await model.refresh(.provided) }
                    } label: {
                        WorkbenchToolbarLabel(systemImage: "arrow.clockwise", title: L10n.Common.refresh,
                                              busy: model.isBusy, density: density)
                            .porcelainToolbarButton()
                    }
                    .buttonStyle(.vibeBar(cornerRadius: 11))
                    Button {
                        model.beginNewMCP()
                    } label: {
                        WorkbenchToolbarLabel(systemImage: "plus", title: L10n.Workbench.Library.addMCP, density: density)
                            .porcelainToolbarButton(prominent: true)
                    }
                    .buttonStyle(.vibeBar(cornerRadius: 11))
                }
                .padding(.vertical, 1)
            }
            .scrollIndicators(.never)
            .disabled(model.isBusy)
            Divider().opacity(0.35)
            HStack(spacing: 6) {
                ForEach(AgentLibraryTarget.allCases) { target in
                    WorkbenchAgentCountPill(app: target.skillApp, count: model.mcpCounts[target] ?? 0, density: density)
                        .help(target.libraryDisplayName)
                        .accessibilityLabel(target.libraryDisplayName)
                        .accessibilityValue(AppLocale.number(model.mcpCounts[target] ?? 0))
                }
                Spacer(minLength: 8)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .workbenchToolbarSurface()
    }

    // MARK: - List

    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// At most a few dozen names, each lower-cased once per inventory by the
    /// model; a keystroke is one substring test per server.
    private var shownGroups: [AgentMCPGroup] {
        let needle = needle
        guard !needle.isEmpty else { return model.mcpGroups }
        return model.mcpGroups.filter { model.mcpSearchText[$0.id]?.contains(needle) ?? false }
    }

    private var shownProvided: [AgentProvidedItem] {
        ProvidedSkillRows.matching(model.providedServers, query: query)
    }

    private var list: some View {
        let groups = shownGroups
        let provided = shownProvided
        return LazyScrollContainer {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Only agent-provided servers to show (none managed, or
                    // none matching the filter): their own section is the
                    // content, with no empty heading or "none found" above it.
                    if model.mcp == nil || !groups.isEmpty || provided.isEmpty {
                        WorkbenchListSectionHeader(
                            title: L10n.Workbench.Library.mcp,
                            detail: model.mcp == nil ? nil : AppLocale.number(groups.count),
                            density: density
                        )
                    }
                    if model.mcp == nil {
                        ProgressView().controlSize(.small)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else if model.mcpGroups.isEmpty, model.providedServers.isEmpty {
                        emptyState
                    } else if groups.isEmpty, provided.isEmpty {
                        Text(L10n.Workbench.Library.emptyMCP)
                            .font(.system(size: density.subtitleFontSize))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                    }
                    ForEach(groups) { group in
                        MCPServerRow(density: density, group: group, model: model)
                    }
                    if !provided.isEmpty {
                        WorkbenchListSectionHeader(
                            title: L10n.Workbench.Library.Provided.section,
                            detail: AppLocale.number(provided.count),
                            density: density
                        )
                        Text(L10n.Workbench.Library.Provided.intro)
                            .font(.system(size: max(10, density.resetCountdownFontSize - 1)))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 4)
                        ForEach(provided) { item in
                            ProvidedItemRow(density: density, item: item)
                        }
                    }
                    filesSection
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
            .scrollIndicators(.automatic)
        }
        .cardSurface(density: density)
        .frame(maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "server.rack")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text(L10n.Workbench.Library.emptyMCP)
                .font(.system(size: density.titleFontSize, weight: .semibold))
            Button(L10n.Workbench.Library.addMCP) { model.beginNewMCP() }
                .buttonStyle(WorkbenchPillButtonStyle(prominent: true))
                .disabled(model.isBusy)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    // MARK: - Configuration files

    private var problemFiles: [AgentLibraryFileSummary] {
        (model.mcp?.files ?? []).filter { $0.status != .ready && $0.status != .missing }
    }

    /// The files Vibe Bar could not read, above the list: each server card
    /// of that agent is unreliable until it is fixed.
    private var problemStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L10n.Status.Overview.needsAttention, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: density.subtitleFontSize, weight: .semibold))
                .foregroundStyle(.orange)
            ForEach(problemFiles) { file in
                MCPConfigFileLine(density: density, file: file)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(Color.orange.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(Color.orange.opacity(0.25), lineWidth: 0.7)
        )
    }

    /// Every agent's file, one line each, folded by default: where a server
    /// would be written, and whether that file is there and readable.
    @ViewBuilder
    private var filesSection: some View {
        let files = model.mcp?.files ?? []
        if !files.isEmpty {
            Button {
                showsFiles.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(showsFiles ? 90 : 0))
                        .frame(width: 12)
                    Text(L10n.Workbench.Skills.Wiring.source)
                        .font(.system(size: density.subtitleFontSize, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(AppLocale.number(files.count))
                        .font(.system(size: max(10, density.resetCountdownFontSize - 1)).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    if !problemFiles.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.vibeBar)
            .padding(.top, density.cardSpacing + 6)
            .padding(.bottom, 4)
            if showsFiles {
                ForEach(files) { file in
                    MCPConfigFileLine(density: density, file: file)
                        .padding(.vertical, 3)
                }
            }
        }
    }
}

/// One server name across every agent: what it is, who has it, and the
/// circles that share it.
private struct MCPServerRow: View {
    let density: Theme.Density
    let group: AgentMCPGroup
    @ObservedObject var model: AgentLibraryManagerModel

    @State private var isHovering = false

    var body: some View {
        let primary = group.primary
        let managed = group.rows.values.first { $0.projectionOwned }
        HStack(alignment: .center, spacing: 10) {
            WorkbenchListMark(
                systemImage: primary.transport == .stdio ? "terminal" : "globe",
                tint: primary.status == .ready ? .secondary : .orange
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(group.name)
                        .font(.system(size: max(12, density.bucketTitleFontSize), weight: .semibold))
                        .lineLimit(1)
                    WorkbenchTag(title: primary.transport.rawValue, density: density)
                        .help(L10n.Workbench.Library.transport)
                    if let managed {
                        WorkbenchTag(title: L10n.Workbench.Library.managed, tint: .accentColor, density: density)
                            .help(managed.sharedSourceTarget.map {
                                L10n.Workbench.Skills.Wiring.source + ": " + $0.libraryDisplayName
                            } ?? L10n.Workbench.Library.managed)
                    }
                    if primary.status != .ready {
                        LibraryStatusTag(status: primary.status, errorCode: primary.errorCode, density: density)
                    }
                }
                Text(availableLine)
                    .font(.system(size: max(10, density.subtitleFontSize)))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(L10n.Workbench.Skills.Wiring.source).foregroundStyle(.tertiary)
                    Button(WorkbenchPath.abbreviated(primary.path)) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: primary.path)])
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(primary.path)
                }
                .font(.system(size: max(10, density.resetCountdownFontSize - 1)))
            }
            Spacer(minLength: 8)
            LibraryHarnessToggleRow(
                targets: AgentLibraryTarget.allCases,
                resource: group.id,
                state: { group.states[$0] ?? .off },
                activeToggle: model.activeToggle,
                failedToggle: model.failedToggle,
                isBusy: model.isBusy,
                action: { model.toggleMCP(group, target: $0) },
                menu: { target in
                    if let row = group.rows[target] {
                        Button(L10n.Workbench.Library.edit) { model.editMCP(row) }
                        Button(L10n.Common.delete, role: .destructive) { model.pendingDelete = row }
                    }
                }
            )
            overflowMenu(primary: primary)
        }
        .workbenchListRow(isHovering: isHovering)
        .onHover { isHovering = $0 }
    }

    /// The agents whose circle is lit, in the circles' order.
    private var availableLine: String {
        let names = AgentLibraryTarget.allCases
            .filter { group.states[$0]?.isOn == true }
            .map(\.libraryDisplayName)
        return L10n.Workbench.Library.availableTo(agents: names.joined(separator: ", "))
    }

    private func overflowMenu(primary: AgentMCPDefinitionSummary) -> some View {
        Menu {
            Button(L10n.Workbench.Library.edit, systemImage: "pencil") { model.editMCP(primary) }
            Button(L10n.Workbench.Skills.menuRevealInFinder, systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: primary.path)])
            }
            Divider()
            // One entry per agent that has it: deleting takes it out of that
            // agent's file only, exactly as the circle's own menu does.
            Menu(L10n.Common.delete) {
                ForEach(AgentLibraryTarget.allCases.filter { group.rows[$0] != nil }) { target in
                    Button(target.libraryDisplayName, role: .destructive) {
                        if let row = group.rows[target] { model.pendingDelete = row }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.isBusy)
        .accessibilityLabel(L10n.Workbench.Skills.menuMoreActions(skill: group.name))
    }
}

/// One agent's MCP configuration file on one line: the agent, where the
/// file is, and whether it can be read.
private struct MCPConfigFileLine: View {
    let density: Theme.Density
    let file: AgentLibraryFileSummary

    var body: some View {
        HStack(spacing: 8) {
            SkillAppGlyph(app: file.target.skillApp, size: 13)
                .frame(width: 18)
            Text(file.target.libraryDisplayName)
                .font(.system(size: max(11, density.subtitleFontSize), weight: .medium))
                .frame(minWidth: 96, alignment: .leading)
            Button(WorkbenchPath.abbreviated(file.path)) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
            }
            .buttonStyle(.plain)
            .font(.system(size: max(10, density.resetCountdownFontSize - 1), design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(file.path)
            Spacer(minLength: 8)
            LibraryStatusTag(status: file.status, errorCode: file.errorCode, density: density)
        }
    }
}

/// `LibraryStatusLabel`'s wording as a tag: quiet when the file is fine or
/// simply not created yet, orange when it needs the user.
struct LibraryStatusTag: View {
    let status: AgentLibraryFileStatus
    let errorCode: String?
    let density: Theme.Density

    var body: some View {
        let label = LibraryStatusLabel(status: status, errorCode: errorCode).label
        let healthy = errorCode == nil && (status == .ready || status == .missing)
        // The full sentence is the tooltip; a tag carries a short state.
        WorkbenchTag(
            title: healthy ? label : L10n.Workbench.Library.unreadable,
            tint: healthy ? .secondary : .orange,
            systemImage: healthy ? nil : "exclamationmark.triangle.fill",
            density: density
        )
        .help(label)
    }
}
