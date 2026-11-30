import AppKit
import SwiftUI
import VibeBarCore

/// The heading over one source's skills: where they came from, how many,
/// and one circle per agent that says whether it sees all, some or none of
/// them — a click turns the whole group on or off for that agent, through
/// the same confirmation as the toolbar's bulk change.
struct SkillGroupHeader: View {
    let density: Theme.Density
    let group: SkillListGroup
    let isFolded: Bool
    let isBulkRunning: Bool
    let toggleFold: () -> Void
    let requestBulk: (SkillAppTarget, SkillBulkDirection) -> Void

    @State private var hoveredApp: SkillAppTarget?
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: toggleFold) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isFolded ? 0 : 90))
                        .frame(width: 12)
                    WorkbenchListMark(systemImage: symbol, tint: .accentColor, size: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: max(12, density.bucketTitleFontSize), weight: .semibold,
                                          design: isRepository ? .monospaced : .default))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(countLine)
                            .font(.system(size: max(10, density.resetCountdownFontSize - 1)).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.vibeBar)
            .accessibilityAddTraits(isFolded ? [] : [.isSelected])
            if let url = group.webURL {
                Link(destination: url) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .help(url.absoluteString)
            }
            Spacer(minLength: 8)
            if group.actionableCount > 0 {
                HStack(spacing: 4) {
                    ForEach(SkillAppTarget.managedHarnesses, id: \.self) { app in
                        circle(for: app)
                    }
                }
                .disabled(isBulkRunning)
                // Lines the circles up with the rows' circles: a hidden copy
                // of the rows' overflow button takes the same width.
                Menu {} label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .hidden()
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, density.cardSpacing + 6)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(isFolded ? 0.06 : 0.10))
                .frame(height: 0.5)
                .padding(.horizontal, 2)
        }
    }

    private var isRepository: Bool {
        if case .repository = group.kind { return true }
        return false
    }

    private var title: String {
        switch group.kind {
        case let .repository(slug): slug
        case .linked: L10n.Workbench.Library.linkedSource
        case .local: L10n.Workbench.Skills.sourceInstalledLocally
        }
    }

    private var symbol: String {
        switch group.kind {
        case .repository: "shippingbox"
        case .linked: "link"
        case .local: "desktopcomputer"
        }
    }

    private var countLine: String {
        group.skills.count == group.totalCount
            ? L10n.Workbench.Skills.countTotal(count: group.totalCount)
            : L10n.Workbench.Skills.countFiltered(shown: group.skills.count, total: group.totalCount)
    }

    private func circle(for app: SkillAppTarget) -> some View {
        let seen = group.visibleCounts[app] ?? 0
        let all = seen == group.actionableCount
        let some = seen > 0 && !all
        return Button {
            requestBulk(app, all ? .disable : .enable)
        } label: {
            HarnessToggleCircle(app: app, isOn: all, isHovered: hoveredApp == app) {
                if some {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(app.accent)
                        .background(Circle().fill(.background))
                }
            }
        }
        .buttonStyle(.vibeBar)
        .opacity(all ? 1 : some ? 0.85 : 0.6)
        .saturation(all ? 1 : some ? 0.8 : 0.45)
        .onHover { hovering in hoveredApp = hovering ? app : (hoveredApp == app ? nil : hoveredApp) }
        .help([
            L10n.Workbench.Skills.appSeesCount(app: app.displayName, count: seen),
            all
                ? L10n.Workbench.Skills.Bulk.disableForShown(app: app.displayName)
                : L10n.Workbench.Skills.Bulk.enableForShown(app: app.displayName),
        ].joined(separator: "\n"))
        .accessibilityLabel(app.displayName)
        .accessibilityValue(L10n.Workbench.Skills.appSeesCount(app: app.displayName, count: seen))
    }
}

/// Skills an agent loads from its own plugins, at the foot of the Skills
/// list: read-only, so no circles and no menu, and drawn quieter than the
/// rows Vibe Bar manages.
struct ProvidedSkillRows: View {
    let density: Theme.Density
    /// Already narrowed by the page's filter (`matching`).
    let items: [AgentProvidedItem]

    var body: some View {
        if !items.isEmpty {
            WorkbenchListSectionHeader(
                title: L10n.Workbench.Library.Provided.section,
                detail: AppLocale.number(items.count),
                density: density
            )
            Text(L10n.Workbench.Library.Provided.intro)
                .font(.system(size: max(10, density.resetCountdownFontSize - 1)))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 4)
            ForEach(items) { item in
                ProvidedItemRow(density: density, item: item)
            }
        }
    }

    /// A handful of rows at most; filtered by name like the rest of the
    /// list. Shared by both pages so their empty states count the same rows
    /// they draw.
    static func matching(_ items: [AgentProvidedItem], query: String) -> [AgentProvidedItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return items }
        return items.filter { $0.name.lowercased().contains(needle) }
    }
}

/// Hands its content the Library's agent-provided inventory, observed, so
/// a page that does not itself observe the Library still redraws when that
/// inventory arrives after the page's own data.
struct LibraryProvidedReader<Content: View>: View {
    @ObservedObject var library: AgentLibraryManagerModel
    @ViewBuilder let content: (_ skills: [AgentProvidedItem]) -> Content

    var body: some View { content(library.providedSkills) }
}

/// One read-only skill or MCP server an agent brings itself.
struct ProvidedItemRow: View {
    let density: Theme.Density
    let item: AgentProvidedItem

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SkillAppGlyph(app: item.target.skillApp, size: 14)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8.4, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
                .opacity(0.8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: max(12, density.bucketTitleFontSize), weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    WorkbenchTag(title: LibraryProvidedLabels.origin(item.origin), density: density)
                    if let transport = item.transport {
                        WorkbenchTag(title: transport.rawValue, density: density)
                    }
                    if item.enabled == false {
                        WorkbenchTag(title: L10n.Workbench.Library.Provided.off, tint: .orange, density: density)
                    }
                }
                if let description = item.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: max(10, density.subtitleFontSize)))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 5) {
                    Text(item.target.libraryDisplayName).foregroundStyle(.tertiary)
                    Button(WorkbenchPath.abbreviated(item.path)) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.path)
                }
                .font(.system(size: max(10, density.resetCountdownFontSize - 1)))
            }
            Spacer(minLength: 8)
        }
        .workbenchListRow(isHovering: isHovering, verticalPadding: 8)
        .onHover { isHovering = $0 }
    }
}
