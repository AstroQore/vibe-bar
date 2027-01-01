import SwiftUI
import AppKit
import VibeBarCore

/// Top-level content for Vibe Bar's single tabbed popover workspace.
struct PopoverRoot: View {
    let width: CGFloat
    let onContentHeightChange: (CGFloat) -> Void
    @Environment(\.surfaceItemFrames) private var surfaceItemFrames
    let onToggleMiniWindow: () -> Void
    /// The tab the popover opens on. Production always starts on Overview;
    /// demo mode builds one popover per captured page.
    var initialPage: OverviewPage = .overview
    var onPageChange: ((OverviewPage) -> Void)? = nil
    var onHeaderHeightChange: ((CGFloat) -> Void)? = nil

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var quotaService: QuotaService
    @EnvironmentObject var remoteProbeService: RemoteProbeService
    @State private var overviewPage: OverviewPage = .overview
    @State private var staleCacheCheckedPage: OverviewPage?
    @State private var hasAppliedInitialPage = false
    /// Whether this Mac is in a sync group. Mirrored rather than observed:
    /// the model publishes far more than this, and the root need not redraw
    /// for it.
    @State private var isInSyncGroup = false

    var body: some View {
        let shellDensity = shellDensity
        let contentDensity = activeDensity
        let shellContentWidth = max(0, width - shellDensity.popoverPaddingH * 2)
        VStack(alignment: .leading, spacing: 0) {
            PopoverHeaderRefresh(service: environment.costService) { groupRefreshing in
                HeaderView(
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    plan: nil,
                    lastUpdated: latestUpdated,
                    isRefreshing: groupRefreshing || isRefreshing,
                    titleFontSize: shellDensity.titleFontSize + 2,
                    subtitleFontSize: shellDensity.subtitleFontSize,
                    accessory: AnyView(OverviewPageSwitch(selection: pageSelection, density: shellDensity, isInSyncGroup: isInSyncGroup)),
                    onRefresh: refresh,
                    onToggleMiniWindow: onToggleMiniWindow,
                    onShowWorkbench: { environment.showWorkbench() },
                    onShowSettings: { environment.showSettingsWindow() }
                )
            }
            .frame(height: shellDensity.headerHeight, alignment: .center)
            .padding(.bottom, max(4, shellDensity.interSectionSpacing * 0.45))
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(SurfaceCoordinates.space)).maxY } action: {
                onHeaderHeightChange?($0)
            }
            Divider()
                .opacity(0.3)
                .padding(.bottom, shellDensity.interSectionSpacing)
            if isOnStage {
                // On the Studio's stage the page is a surface to be arranged,
                // not a popover to be scrolled: it cannot be scrolled there
                // (the stage owns the pointer), so a page taller than the
                // popover's ceiling was simply cut off, cards and all. Drawn
                // whole instead; the Studio's Fit and zoom do the rest.
                content(density: contentDensity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .frame(width: shellContentWidth, alignment: .topLeading)
                    .padding(.bottom, 4)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    content(density: contentDensity)
                        // A vertical ScrollView does not always pass a finite
                        // horizontal proposal through to intrinsically wide
                        // HStacks. Provider detail pages then grow to the sum of
                        // both columns' ideal widths and their right edge escapes
                        // the shared popover shell. Give every tab the exact same
                        // viewport width so only its height remains scrollable.
                        .frame(width: shellContentWidth, alignment: .topLeading)
                        .padding(.bottom, 4)
                }
                .frame(maxHeight: maxScrollHeight)
            }
        }
        // Provider pages have a narrower intrinsic HStack than Overview and
        // Misc. Pin the shared shell's inner width before adding padding so
        // SwiftUI never centers those pages inside the outer frame.
        .frame(width: shellContentWidth, alignment: .topLeading)
        .padding(.horizontal, shellDensity.popoverPaddingH)
        .padding(.vertical, shellDensity.popoverPaddingV)
        .frame(width: width, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        // Every control in the popover is hand-drawn; the system focus ring
        // is switched off once here and `VibeBarButtonStyle` draws its own
        // accent hairline where keyboard focus lands.
        .vibeBarControlFocus()
        .readHeight(onContentHeightChange)
        .onAppear {
            if !hasAppliedInitialPage {
                hasAppliedInitialPage = true
                // A caller can name a page the strip is not showing — demo
                // mode restores one by raw value, and a workspace can be
                // disconnected between opening the popover twice. Landing on
                // a tab that is not in the strip leaves nothing selected.
                let pages = OverviewPage.visiblePages(
                    settings: settingsStore.settings,
                    visibility: settingsStore.displayVisibility,
                    hasDevices: remoteProbeService.hasConfiguration || environment.deviceSync.presentation.isMember
                )
                overviewPage = pages.contains(initialPage) ? initialPage : .overview
            }
            refreshStaleCacheForCurrentPage()
        }
        .onChange(of: overviewPage) { _, _ in
            refreshStaleCacheForCurrentPage()
        }
        .onReceive(environment.deviceSync.$presentation.map(\.isMember).removeDuplicates()) { isInSyncGroup = $0 }
    }

    private func refresh() {
        environment.deviceSync.demandUsage(force: true)
        environment.refreshAll()
        if overviewPage == .machines, isInSyncGroup { environment.deviceSync.perform(.syncNow) }
    }

    private var pageSelection: Binding<OverviewPage> {
        Binding(get: { overviewPage }, set: { page in
            overviewPage = page
            onPageChange?(page)
        })
    }

    /// Switching pages already refreshed a missing/stale/expired cache, but
    /// opening the popover straight onto the page it was last left on changes
    /// nothing and so triggered nothing — the provider the user is looking at
    /// right now was the one page that never got this check. Run it on appear
    /// too, and remember the page it ran for so the two paths cannot both fire
    /// for the same one.
    private func refreshStaleCacheForCurrentPage() {
        guard staleCacheCheckedPage != overviewPage else { return }
        staleCacheCheckedPage = overviewPage
        environment.scheduler.triggerRefreshForStaleCacheIfNeeded()
    }

    /// The tabbed popover is one shared shell. The title band, content cards,
    /// and outer margins all use the same density so switching pages never
    /// shifts the left edge or changes the apparent workspace padding.
    private var shellDensity: Theme.Density {
        Theme.overviewDensity(for: settingsStore.settings.popoverDensity)
    }

    private var activeDensity: Theme.Density {
        shellDensity
    }

    private var maxScrollHeight: CGFloat {
        let visible = NSScreen.vibeBarPresentationScreen?.visibleFrame.height ?? 900
        return max(360, visible - 150)
    }

    /// Whether this page is the Studio's surface: the Studio hands every
    /// surface it arranges the frames it reports into, and nothing else does.
    private var isOnStage: Bool { surfaceItemFrames != nil }

    @ViewBuilder
    private func content(density: Theme.Density) -> some View {
        switch overviewPage {
        case .overview:
            OverviewWaterfall(density: density)
        case .claude:
            ProviderDetailView(tool: .claude, density: density)
        case .openAI:
            ProviderDetailView(tool: .codex, density: density)
        case .googleAI:
            GeminiTabPage(density: density)
        case .grok:
            GrokPage(density: density)
        case .metaAI:
            ProviderDetailView(tool: .muse, density: density)
        case .cognition:
            ProviderDetailView(tool: .devin, density: density)
        case .mistralAI:
            ProviderDetailView(tool: .mistralVibe, density: density)
        case .misc:
            MiscProvidersPage(density: density)
        case .machines:
            RemoteMachinesPage(density: density)
        }
    }

    private var headerTitle: String {
        switch overviewPage {
        // The company names are quota-axis identifiers — AGENTS.md
        // § 7.1 — and stay as their owners spell them in every language.
        case .overview: return L10n.Popover.Tab.overview
        case .openAI: return "OpenAI"
        case .claude: return "Anthropic"
        case .googleAI: return "Google AI"
        case .grok: return ToolType.grok.vendorName
        case .metaAI: return "Meta AI"
        case .cognition: return "Cognition"
        case .mistralAI: return "Mistral AI"
        case .misc: return L10n.Popover.Tab.misc
        case .machines: return L10n.Popover.Tab.devices
        }
    }

    private var headerSubtitle: String? {
        switch overviewPage {
        case .overview: return L10n.Popover.Header.overviewSubtitle
        case .openAI, .claude, .googleAI, .grok, .metaAI, .cognition, .mistralAI: return nil
        case .misc: return L10n.Popover.Header.miscSubtitle
        case .machines: return L10n.Popover.Header.devicesSubtitle
        }
    }

    private var visibleTools: [ToolType] {
        // Header timestamps and refresh state aggregate the providers
        // visible in the current popover. The Misc subpage owns its
        // usage-only integrations; the Google AI subpage aggregates the
        // linked partial-primary tools; the Grok page aggregates its family
        // without adding a separate Cursor tab.
        if overviewPage == .misc {
            return settingsStore.settings.visibleMiscProviderList
        }
        if overviewPage == .googleAI {
            return ToolType.googleAIPair
        }
        if overviewPage == .grok {
            return ToolType.grokFamily
        }
        if overviewPage == .machines {
            return []
        }
        switch overviewPage {
        case .overview:
            return settingsStore.settings.visibleCoreProviderList.filter(settingsStore.displayVisibility.showsQuotaCard)
        case .openAI: return [.codex]
        case .claude: return [.claude]
        case .googleAI: return ToolType.googleAIPair
        case .grok: return ToolType.grokFamily
        case .metaAI: return ToolType.muse.coreProviderMembers
        case .cognition: return [.devin]
        case .mistralAI: return [.mistralVibe]
        case .misc: return settingsStore.settings.visibleMiscProviderList
        case .machines: return []
        }
    }

    private var latestUpdated: Date? {
        if overviewPage == .machines {
            return [remoteProbeService.lastUpdated, environment.deviceSync.presentation.lastSync].compactMap { $0 }.max()
        }
        return visibleAccounts
            .compactMap { quotaService.lastUpdatedByAccount[$0.id] }
            .max()
    }

    private var isRefreshing: Bool {
        if overviewPage == .machines { return remoteProbeService.isRefreshing }
        let ids = visibleAccounts.map(\.id)
        return ids.contains { quotaService.inFlightAccountIds.contains($0) }
    }

    private var visibleAccounts: [AccountIdentity] {
        if overviewPage == .misc {
            return settingsStore.settings.visibleMiscProviderInstances
                .compactMap { environment.account(for: $0) }
        }
        return visibleTools.compactMap { environment.account(for: $0) }
    }

}

struct ProviderSectionTitle: View {
    let tool: ToolType
    let title: String
    var subtitle: String?
    let titleFontSize: CGFloat
    let subtitleFontSize: CGFloat
    var iconSize: CGFloat = 17
    var badgeSize: CGFloat = 24
    /// Nearly every caller titles this with `vendorName` — an L1 company — so
    /// the company mark is the default and a product-level heading opts out.
    var showsCompanyMark: Bool = true

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if showsCompanyMark {
                CompanyBrandBadge(
                    tool: tool,
                    iconSize: iconSize,
                    containerSize: badgeSize
                )
            } else {
                ToolBrandBadge(
                    tool: tool,
                    iconSize: iconSize,
                    containerSize: badgeSize
                )
            }
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(title)
                    .font(.system(size: titleFontSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: subtitleFontSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .layoutPriority(1)
    }
}

// MARK: - Overview (per-provider columns + totals header)

/// The popover's tab strip, and — through `layoutPageID` — the list of pages
/// the layout editor can arrange. Internal rather than private so the Settings
/// editor enumerates exactly the tabs the popover is showing instead of
/// maintaining its own idea of which providers exist.
enum OverviewPage: String, CaseIterable, Identifiable {
    case overview
    case openAI
    case claude
    case googleAI
    case grok
    case metaAI
    case cognition
    case mistralAI
    case misc
    case machines

    var id: String { rawValue }

    /// Tabs currently visible in the popover, in strip order.
    ///
    /// Devices appears once this Mac is in a sync group or bound to a
    /// workspace of the previous remote feature, including while either is
    /// blocked. There is no separate opt-in switch because connecting one
    /// *is* the opt-in — and an empty tab that every user carries is a worse
    /// answer than no tab, since the strip's width is shared by every
    /// provider the user actually has.
    static func visiblePages(
        settings: AppSettings,
        visibility: DisplayVisibility,
        hasDevices: Bool
    ) -> [OverviewPage] {
        [.overview]
            + settings.visibleCoreProviderList.filter(visibility.showsPage).compactMap(OverviewPage.page(for:))
            + (hasDevices ? [.machines] : [])
            + [.misc]
    }

    /// The layout-engine page this tab renders, or `nil` for tabs that are not
    /// laid out as two columns of modules. Misc is a self-managing grid of
    /// usage-only provider tiles, not a module page.
    var layoutPageID: PageLayoutPageID? {
        switch self {
        case .overview: return .overview
        case .openAI:   return .detail(.codex)
        case .claude:   return .detail(.claude)
        case .googleAI: return .detail(.gemini)
        case .grok:     return .detail(.grok)
        case .metaAI:   return .detail(.muse)
        case .cognition: return .detail(.devin)
        case .mistralAI: return .detail(.mistralVibe)
        case .misc:     return nil
        case .machines: return nil
        }
    }

    /// L1 enterprise/brand labels. SubProviders are named inside each card,
    /// so the tab strip and card header use one consistent level.
    var label: String {
        switch self {
        case .overview: return L10n.Popover.Tab.overview
        case .openAI:   return "OpenAI"
        case .claude:   return "Anthropic"
        case .googleAI: return "Google AI"
        case .grok:     return ToolType.grok.vendorName
        case .metaAI:   return "Meta AI"
        case .cognition: return "Cognition"
        case .mistralAI: return "Mistral AI"
        case .misc:     return L10n.Popover.Tab.miscShort
        case .machines: return L10n.Popover.Tab.devices
        }
    }

    var coreProvider: ToolType? {
        switch self {
        case .openAI: return .codex
        case .claude: return .claude
        case .googleAI: return .gemini
        case .grok: return .grok
        case .metaAI: return .muse
        case .cognition: return .devin
        case .mistralAI: return .mistralVibe
        case .overview, .misc, .machines: return nil
        }
    }

    static func page(for tool: ToolType) -> OverviewPage? {
        switch tool.coreProviderRepresentative {
        case .codex: return .openAI
        case .claude: return .claude
        case .gemini: return .googleAI
        case .grok: return .grok
        case .muse: return .metaAI
        case .devin: return .cognition
        case .mistralVibe: return .mistralAI
        default: return nil
        }
    }
}

private struct OverviewPageSwitch: View {
    @Binding var selection: OverviewPage
    let density: Theme.Density
    let isInSyncGroup: Bool

    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var remoteProbeService: RemoteProbeService

    private var visiblePages: [OverviewPage] {
        OverviewPage.visiblePages(
            settings: settingsStore.settings,
            visibility: settingsStore.displayVisibility,
            hasDevices: remoteProbeService.hasConfiguration || isInSyncGroup
        )
    }

    /// Marks only, in three groups — Overview, the companies, then Devices
    /// and Misc. The header title beside the strip already names the page, so
    /// a label on the selected tab said it twice and cost the width a
    /// seventh or eighth company needs; every tab keeps its name in the
    /// tooltip and for VoiceOver.
    ///
    /// When even the marks do not fit, companies fold into a menu from the
    /// end of the strip, one at a time, never the one being shown.
    var body: some View {
        let pages = visiblePages
        let companyCount = pages.filter { $0.coreProvider != nil }.count
        ViewThatFits(in: .horizontal) {
            ForEach(0...companyCount, id: \.self) { folded in
                strip(Self.arrangement(pages: pages, selection: selection, folded: folded))
            }
        }
        .onChange(of: settingsStore.displayVisibility) { _, _ in
            fallBackIfSelectionVanished()
        }
        // Disconnecting a workspace removes a tab while the user is standing
        // on it, so the same fallback has to watch configuration too.
        .onChange(of: remoteProbeService.hasConfiguration || isInSyncGroup) { _, _ in
            fallBackIfSelectionVanished()
        }
    }

    struct Arrangement: Equatable {
        var leading: [OverviewPage]
        var companies: [OverviewPage]
        /// Companies folded out of the strip, in strip order. Their menu sits
        /// at the end of the company group, even when no company is left
        /// showing beside it.
        var overflow: [OverviewPage]
        var trailing: [OverviewPage]
    }

    /// Splits the strip into its groups and folds the last `folded` companies
    /// into the overflow menu. A folded selection swaps places with the last
    /// company still showing, so the tab you are on is always on the strip.
    static func arrangement(pages: [OverviewPage], selection: OverviewPage, folded: Int) -> Arrangement {
        let companies = pages.filter { $0.coreProvider != nil }
        let leading = pages.filter { $0 == .overview }
        let trailing = pages.filter { $0.coreProvider == nil && $0 != .overview }
        let keep = max(0, companies.count - max(0, folded))
        var shown = Array(companies.prefix(keep))
        var overflow = Array(companies.dropFirst(keep))
        if let index = overflow.firstIndex(of: selection) {
            overflow.remove(at: index)
            if let last = shown.popLast() {
                overflow.append(last)
            }
            shown.append(selection)
            overflow = companies.filter(overflow.contains)
        }
        return Arrangement(leading: leading, companies: shown, overflow: overflow, trailing: trailing)
    }

    private func strip(_ arrangement: Arrangement) -> some View {
        let hasCompanyGroup = !arrangement.companies.isEmpty || !arrangement.overflow.isEmpty
        return HStack(spacing: 3) {
            ForEach(arrangement.leading) { page in tab(page) }
            if hasCompanyGroup {
                if !arrangement.leading.isEmpty { groupDivider }
                ForEach(arrangement.companies) { page in tab(page) }
                if !arrangement.overflow.isEmpty { overflowMenu(arrangement.overflow) }
            }
            if !arrangement.trailing.isEmpty {
                if hasCompanyGroup || !arrangement.leading.isEmpty { groupDivider }
                ForEach(arrangement.trailing) { page in tab(page) }
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.primary.opacity(0.075), lineWidth: 0.7)
                )
        )
        .fixedSize()
    }

    private var groupDivider: some View {
        Capsule(style: .continuous)
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
    }

    private func tab(_ page: OverviewPage) -> some View {
        let isSelected = selection == page
        return BorderlessRowButton(action: {
            selection = page
        }) {
            OverviewSwitchIcon(page: page, isSelected: isSelected)
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .frame(width: 30, height: 24)
                .background {
                    if isSelected {
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(0.20))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color.accentColor.opacity(0.34), lineWidth: 0.7)
                            )
                    }
                }
        }
        .help(L10n.Popover.showPage(page: page.label))
        .accessibilityLabel(page.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func overflowMenu(_ pages: [OverviewPage]) -> some View {
        Menu {
            ForEach(pages) { page in
                Button(page.label) { selection = page }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: 20, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        // Company names are identifiers, not copy.
        .help(pages.map(\.label).joined(separator: ", "))
    }

    private func fallBackIfSelectionVanished() {
        if !visiblePages.contains(selection) {
            selection = .overview
        }
    }
}

private struct OverviewSwitchIcon: View {
    let page: OverviewPage
    let isSelected: Bool

    private static let iconSize: CGFloat = 13

    var body: some View {
        // Every tab uses the same 13pt icon canvas — mixing 14pt for
        // Overview with 13pt for the rest, and ProviderBrandIconView
        // for codex/claude with ToolBrandIconView for gemini/grok,
        // made the row read "高低不齐" (uneven baselines / sizes).
        // One renderer keeps every tab visually pinned to the same
        // baseline. Overview and Misc still get SF symbols because
        // they aren't single-provider tabs.
        //
        // The strip labels L1 companies, so it draws L1 marks:
        // `CompanyBrandIconView` gives Anthropic, Google AI, SpaceXSI and Meta AI
        // their own rather than borrowing Claude's, Gemini's and Grok's.
        Group {
            switch page {
            case .overview:
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: Self.iconSize, weight: .semibold))
            case .misc:
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: Self.iconSize, weight: .medium))
            case .machines:
                Image(systemName: "laptopcomputer")
                    .font(.system(size: Self.iconSize, weight: .medium))
            case .openAI:
                CompanyBrandIconView(tool: .codex, size: Self.iconSize)
            case .claude:
                CompanyBrandIconView(tool: .claude, size: Self.iconSize)
            case .googleAI:
                CompanyBrandIconView(tool: .gemini, size: Self.iconSize)
            case .grok:
                CompanyBrandIconView(tool: .grok, size: Self.iconSize)
            case .metaAI:
                CompanyBrandIconView(tool: .muse, size: Self.iconSize)
            case .cognition:
                CompanyBrandIconView(tool: .devin, size: Self.iconSize)
            case .mistralAI:
                CompanyBrandIconView(tool: .mistralVibe, size: Self.iconSize)
            }
        }
        .opacity(isSelected ? 1 : 0.72)
        .frame(width: 18, height: 16, alignment: .center)
    }
}

/// Overview popover content: one module waterfall, cost and status summary
/// included.
///
/// The two summary cards used to be a hard-coded header row above the
/// waterfall, on the grounds that "two half-width cards pinned to one shared
/// height" was not something two independently flowing columns could express.
/// They are ordinary modules now, carrying `OverviewMasonryPhase.summary`: the
/// planner places a summary phase across the columns in declaration order
/// rather than balancing it, which reproduces that row exactly while making the
/// two cards arrangeable like everything else.
///
/// Until the user arranges the page by hand this is the live-measured
/// `ColumnMasonryLayout` it has always been — summary row first, then the quota
/// cards balanced globally, then Cost from those seeded column heights, and
/// finally the shorter side filled with supporting analytics. Once a saved
/// arrangement exists, the same cards render in the saved order at the saved
/// column widths.
private struct OverviewWaterfall: View {
    let density: Theme.Density

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var layoutModel: PageLayoutModel
    /// Same reason as `ProviderDetailView`: whether the Overview has cost and
    /// analytics cards at all depends on whether any snapshot has found session
    /// logs, and that answer arrives from the service, which the surrounding
    /// view must observe for the module set to follow it.
    @EnvironmentObject var quotaService: QuotaService
    @EnvironmentObject var costService: CostUsageService
    @State private var masonrySession = ColumnMasonryLayout.Session()
    /// Present only on the Layout Studio's stage — see `StudioPageOverride`.
    @Environment(\.studioPageOverride) private var studioPageOverride

    private let page = PageLayoutPageID.overview

    var body: some View {
        let settings = settingsStore.settings
        let descriptors = PageModuleCatalog.descriptors(
            for: page,
            environment: environment,
            settings: settings
        )
        // One rollup for the whole pass. Every aggregation below used to be
        // re-derived per card — and the module catalog above derived them a
        // fourth time — which is why an unrelated quota publish could cost the
        // Overview several full cross-provider combines per re-render.
        let issue = PageModuleCatalog.overviewCostIssue(environment: environment, settings: settings)
        let context = OverviewModuleContext(
            issue: issue,
            rollup: issue == nil ? PageModuleCatalog.overviewRollup(environment: environment, settings: settings) : nil
        )

        // `auto` is the only mode the balancer runs in. `compact` and `manual`
        // both render fixed columns — one packed for height by
        // `PageLayoutPacker`, band by band, one arranged by hand — through the
        // same path, so the two can never diverge in anything but their source
        // of column order.
        //
        // On the Studio's stage every mode draws through the fixed-column
        // path — with the arrangement a drag is proposing, or with the
        // resolved one, which for `auto` is the same planner answer the
        // balancer would produce. Starting a drag must not switch layouts
        // under the pointer.
        if let override = studioPageOverride, override.page == page {
            arrangedWaterfall(descriptors: descriptors, context: context, arrangement: override.arrangement)
        } else if layoutModel.mode(for: page) == .auto,
                  settings.studioCardGroups[page.rawValue]?.isEmpty ?? true {
            balancedWaterfall(descriptors: descriptors, context: context)
        } else {
            arrangedWaterfall(descriptors: descriptors, context: context)
        }
    }

    /// The page as it was arranged — by the user in `manual`, by the packer in
    /// `compact`: fixed order, saved column widths.
    ///
    /// - Parameter arrangement: what to draw instead of the resolved
    ///   arrangement; the Studio passes the one a drag is proposing.
    private func arrangedWaterfall(
        descriptors: [PageModuleDescriptor],
        context: OverviewModuleContext,
        arrangement: PageLayoutArrangement? = nil
    ) -> some View {
        let resolved = arrangement ?? layoutModel.arrangement(
            for: page,
            descriptors: descriptors,
            spacing: Double(density.interSectionSpacing)
        )
        return PageLayoutColumns(
            page: page,
            descriptors: descriptors,
            arrangement: resolved,
            widths: PageColumnWidths(density: density, ratio: resolved.ratio),
            spacing: density.interSectionSpacing,
            model: layoutModel
        ) { descriptor in
            card(for: descriptor, context: context)
        }
    }

    /// The built-in arrangement: the auto-balancing waterfall, planned inside
    /// the page's segments.
    ///
    /// The segments are handed to the layout rather than derived from the
    /// descriptors' phases, so a grouping the user chose in Settings changes what
    /// the balancer balances. With no chosen grouping the resolved segments *are*
    /// the phase grouping, so the untouched Overview plans exactly as before.
    private func balancedWaterfall(
        descriptors: [PageModuleDescriptor],
        context: OverviewModuleContext
    ) -> some View {
        let visible = layoutModel.visibleDescriptors(for: page, descriptors: descriptors)
        let groups = layoutModel
            .resolvedSegments(for: page, descriptors: descriptors)
            .map { $0.map(\.rawValue) }
        return ColumnMasonryLayout(
            columns: 2,
            spacing: density.interSectionSpacing,
            groups: groups,
            session: masonrySession
        ) {
            ForEach(visible) { descriptor in
                card(for: descriptor, context: context)
                    .measuredPageModule(descriptor.id, page: page, model: layoutModel)
                    .overviewMasonryItem(id: descriptor.id.rawValue, phase: descriptor.masonryPhase)
            }
        }
        // The session lock exists so refreshes cannot reshuffle the dashboard
        // under the user. Re-grouping the page is not a refresh — it is the user
        // asking for a different arrangement — so the lock is released for one
        // pass and the planner answers the new question.
        .onChange(of: groups) { _, _ in
            masonrySession.columnsByID = [:]
        }
    }

    /// The one place an Overview module identity turns back into its card —
    /// called by both the arranged and the balanced path, so the two can never
    /// render a module differently.
    ///
    /// The Overview starts no periodic timer of its own: a page-level tick
    /// would re-measure every card in the masonry twice a minute, and the
    /// masonry session lock would fight it. The two clock-consuming modules —
    /// the quota cards and Upcoming Resets — each own exactly one `PageClock`
    /// at *card* level instead, which is one timer per card rather than one
    /// per bucket row, and none at all while the popover is closed. Never add
    /// a timer below a card.
    @ViewBuilder
    private func card(
        for descriptor: PageModuleDescriptor,
        context: OverviewModuleContext
    ) -> some View {
        switch descriptor.kind {
        case .overviewCostSummary:
            OverviewCostSummaryCard(density: density)
        case .overviewStatusSummary:
            OverviewStatusSummaryCard(
                density: density,
                minHeight: density.overviewSummaryHeight,
                tools: settingsStore.settings.visibleCoreProviderList.filter(\.supportsStatusPage)
            )
        case let .overviewQuotaPart(partition):
            if partition.isCombinedChatGPT {
                OpenAICombinedQuotaCard(density: density)
            } else {
                OverviewQuotaPartitionCard(partition: partition, density: density)
            }
        case let .overviewQuota(tool):
            if tool == .codex {
                OpenAICombinedQuotaCard(density: density)
            } else if tool == .gemini {
                // Gemini Web and AntiGravity share one Google AI company card.
                GeminiCombinedCard(density: density)
            } else if tool == .grok {
                GrokCombinedCard(density: density)
            } else if tool == .muse {
                MetaAICombinedCard(density: density)
            } else {
                ProviderQuotaCard(tool: tool, density: density, compact: false)
            }
        case .overviewQuotaHistoryAll:
            // Sits with the quota cards, not with the analytics: it is the
            // cross-provider version of what they each show one slice of,
            // and it is the only card that can answer "which of my quotas
            // runs out first".
            OverviewQuotaHistoryCard(density: density)
        case .overviewCostAll:
            if let issue = context.issue {
                UsageHistoryNotice(issue: issue, title: L10n.Cost.History.allProviders)
            } else if let rollup = context.rollup {
                CostHistoryView(
                    tool: .codex, snapshot: rollup.combinedSnapshot, density: density,
                    chartHeight: density.overviewCostChartHeight, titleOverride: L10n.Cost.History.allProviders
                )
            }
        case let .overviewCost(tool):
            if let issue = PageModuleCatalog.costIssue(tool, environment: environment) {
                UsageHistoryNotice(issue: issue, title: tool.vendorName)
            } else if tool == .gemini {
                // Google AI (Gemini + AntiGravity) cost, surfaced as the
                // single Google AI platform aligned with the other three.
                // AntiGravity is now the only live Google/Gemini usage
                // source (Gemini CLI no longer writes local telemetry);
                // its `.pb`-only cascades are filled via the
                // language-server RPC in CostUsageScanner.scanAntigravity.
                OverviewCostCard(
                    tool: .antigravity,
                    density: density,
                    snapshotOverride: PageModuleCatalog.googleAICostSnapshot(environment: environment),
                    titleOverride: L10n.Cost.GoogleAI.title,
                    emptyMessageOverride: L10n.Cost.GoogleAI.empty,
                    // The tool name is a quota-axis company name, not copy.
                    toolNameOverride: "Google AI",
                    heatmapTitleOverride: L10n.Usage.WhenYouUse.googleAI
                )
            } else if tool == .grok {
                OverviewCostCard(
                    tool: .grok,
                    density: density,
                    snapshotOverride: PageModuleCatalog.grokCostSnapshot(environment: environment),
                    titleOverride: L10n.Cost.SpaceXAI.title,
                    emptyMessageOverride: L10n.Cost.SpaceXAI.empty,
                    toolNameOverride: ToolType.grok.vendorName,
                    heatmapTitleOverride: L10n.Usage.WhenYouUse.spaceXAI
                )
            } else {
                OverviewCostCard(tool: tool, density: density)
            }
        case .overviewUsageMix:
            OverviewUsageMixCard(density: density)
        case .overviewUpcomingResets:
            UpcomingResetsCard(density: density)
        case .overviewResetHistoryCompare:
            ResetHistoryCompareCard(density: density)
        case .overviewModelRanking:
            if context.issue == .reading {
                UsageHistoryNotice(issue: .reading, title: L10n.Cost.ModelRanking.title)
            } else if let context = context.rollup {
                ModelRankingList(
                    breakdowns: context.modelBreakdowns,
                    density: density,
                    subtitle: L10n.Cost.ModelRanking.allProvidersAllTime
                )
            }
        case .overviewYearHeatmap:
            if context.issue == .reading {
                UsageHistoryNotice(issue: .reading, title: L10n.Cost.History.allProviders)
            } else if let context = context.rollup {
                YearlyContributionHeatmapView(
                    history: context.dailyHistory,
                    density: density,
                    toolName: L10n.Cost.allProviders
                )
            }
        case .overviewActivityHeatmap:
            if context.issue == .reading {
                UsageHistoryNotice(issue: .reading, title: L10n.Usage.WhenYouUse.everything)
            } else if let context = context.rollup {
                UsageActivityView(
                    heatmap: context.heatmap,
                    density: density,
                    titleOverride: L10n.Usage.WhenYouUse.everything
                )
            }
        case .quotaGroup, .serviceStatus, .resetHistoryCompare, .costHeader,
             .costHistory, .modelRanking, .yearHeatmap, .activityHeatmap,
             .costEmpty:
            // Provider-page families. `PageModuleCatalog` never puts them on
            // the Overview, and a stale identifier is dropped before it gets
            // here, so this is unreachable rather than a fallback.
            EmptyView()
        }
    }
}

/// Cross-provider rollups the Overview computes once per pass and hands to
/// whichever modules need them.
private struct OverviewModuleContext {
    let issue: UsageHistoryIssue?
    let rollup: CostRollup?
}

struct UsageHistoryNotice: View {
    let issue: UsageHistoryIssue
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Group {
                switch issue {
                case .reading:
                    Label(L10n.Cost.History.readingTotals, systemImage: "arrow.triangle.2.circlepath")
                case .waitingForRepublication:
                    Label(L10n.Settings.DeviceSync.State.syncing, systemImage: "arrow.triangle.2.circlepath")
                case .expired:
                    Label(L10n.Quota.Grant.expired, systemImage: "clock.badge.exclamationmark")
                case .unrecoverable:
                    Label(L10n.Quota.Forecast.Metric.unavailable, systemImage: "externaldrive.badge.xmark")
                case .unavailable:
                    Label(L10n.Quota.Forecast.Metric.unavailable, systemImage: "exclamationmark.triangle")
                }
            }
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GrokPage: View {
    let density: Theme.Density

    var body: some View {
        ProviderDetailView(tool: .grok, density: density)
    }
}

/// Overview popover card that merges Gemini Web + AntiGravity into one
/// Google AI company card, with each one rendered as an L2 SubProvider.
/// Replaces the previous side-by-side ProviderQuotaCard pair so the
/// the two SubProviders no longer look like
/// unrelated tools to the user.
///
/// The card itself owns the outer card chrome; the inner
/// `ProviderQuotaCard`s render with `embedded: true` so they
/// contribute only the per-tool header + bucket list, not their
/// own rounded-rectangle background.
private struct GeminiCombinedCard: View {
    let density: Theme.Density

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var quotaService: QuotaService

    var body: some View {
        let geminiAccounts = environment.accountStore
            .accounts(for: .gemini)
            .sorted { $0.id < $1.id }
        let anyGeminiInFlight = geminiAccounts.contains {
            quotaService.inFlightAccountIds.contains($0.id)
        }
        let antigravityAccount = environment.account(for: .antigravity)
        let antigravityInFlight = antigravityAccount.map {
            quotaService.inFlightAccountIds.contains($0.id)
        } ?? false
        let anyInFlight = anyGeminiInFlight || antigravityInFlight
        let visibility = settingsStore.displayVisibility
        let geminiPlanBadge = planBadge(for: .gemini, accountIds: geminiAccounts.map(\.id))
        let antigravityPlanBadge = planBadge(
            for: .antigravity,
            accountIds: antigravityAccount.map { [$0.id] } ?? []
        )

        VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .center, spacing: 8) {
                ProviderSectionTitle(
                    tool: .gemini,
                    title: ToolType.gemini.vendorName,
                    subtitle: nil,
                    titleFontSize: density.titleFontSize,
                    subtitleFontSize: density.subtitleFontSize,
                    iconSize: 16,
                    badgeSize: 24
                )
                Spacer(minLength: 4)
                BorderlessIconButton(
                    systemImage: "arrow.clockwise",
                    help: L10n.Popover.refreshGoogleAI
                ) {
                    environment.refresh(.gemini)
                    environment.refresh(.antigravity)
                }
                .disabled(anyInFlight)
                if anyInFlight {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                }
            }

            if visibility.showsQuota(.gemini) {
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: .gemini, size: 13)
                        .opacity(0.85)
                    Text("Gemini Web")
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let label = geminiPlanBadge {
                        PlanBadgeView(text: label, fontSize: max(9, density.subtitleFontSize - 1))
                    }
                }

                // Gemini Web buckets follow its SubProvider row. AntiGravity gets
                // an equivalent row below so the two L2 services and their L3
                // quota/model groups remain visually distinct.
                ForEach(geminiAccounts, id: \.id) { account in
                    ProviderQuotaCard(
                        tool: .gemini,
                        accountId: account.id,
                        density: density,
                        compact: false,
                        embedded: true
                    )
                }
                if geminiAccounts.isEmpty {
                    ProviderQuotaCard(
                        tool: .gemini,
                        density: density,
                        compact: false,
                        embedded: true
                    )
                }
            }

            if visibility.showsQuota(.antigravity) {
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: .antigravity, size: 13)
                        .opacity(0.85)
                    Text(ToolType.antigravity.toolName)
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let label = antigravityPlanBadge {
                        PlanBadgeView(
                            text: label,
                            fontSize: max(9, density.subtitleFontSize - 1)
                        )
                    }
                }
                .padding(.top, 4)

                ProviderQuotaCard(
                    tool: .antigravity,
                    density: density,
                    compact: false,
                    embedded: true
                )
            }
            ProviderConsoleCreditRows(tool: .gemini, density: density)
        }
        .padding(density.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }

    /// Resolve the plan-badge text for a Google AI SubProvider. Looks
    /// at the cached quota first (Gemini Web returns "Pro" / "Ultra" /
    /// "Free") and falls back to the account-level plan string. nil
    /// when nothing meaningful is set so the caller suppresses the
    /// badge instead of drawing an empty pill.
    private func planBadge(for tool: ToolType, accountIds: [String]) -> String? {
        let quotaPlan = accountIds
            .compactMap { quotaService.cachedQuota(for: $0)?.plan }
            .first
        let accountPlan = accountIds
            .compactMap { id in environment.accountStore.accounts.first(where: { $0.id == id })?.plan }
            .first
        let label = settingsStore.settings.planBadgeLabel(
            for: tool,
            quotaPlan: quotaPlan,
            accountPlan: accountPlan
        )
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

/// Overview card for Meta AI: Muse Code and Muse, each by its own switch. With
/// one of them to draw it is that product's plain card.
private struct MetaAICombinedCard: View {
    let density: Theme.Density

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var quotaService: QuotaService

    var body: some View {
        let members = settingsStore.displayVisibility.quotaCardMembers(of: .muse) { member in
            environment.account(for: member).map { $0.source != .notConfigured } ?? false
                || environment.quota(for: member)?.buckets.isEmpty == false
        }
        if members.count > 1 {
            combined(members)
        } else {
            ProviderQuotaCard(tool: members.first ?? .muse, density: density, compact: false)
        }
    }

    private func combined(_ members: [ToolType]) -> some View {
        let anyInFlight = members.contains { member in
            environment.account(for: member).map { quotaService.inFlightAccountIds.contains($0.id) } ?? false
        }
        return VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .center, spacing: 8) {
                ProviderSectionTitle(
                    tool: .muse,
                    title: ToolType.muse.vendorName,
                    subtitle: nil,
                    titleFontSize: density.titleFontSize,
                    subtitleFontSize: density.subtitleFontSize,
                    iconSize: 16,
                    badgeSize: 24
                )
                Spacer(minLength: 4)
                BorderlessIconButton(systemImage: "arrow.clockwise", help: L10n.Common.refresh) {
                    environment.refresh(tools: members)
                }
                .disabled(anyInFlight)
                if anyInFlight {
                    ProgressView().controlSize(.small)
                        .frame(width: 16, height: 16)
                }
            }

            ForEach(members, id: \.self) { member in
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: member, size: 13)
                        .opacity(0.85)
                    Text(member.quotaSubProviderName())
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let badge = planBadge(for: member) {
                        PlanBadgeView(text: badge, fontSize: max(9, density.subtitleFontSize - 1))
                    }
                }
                .padding(.top, member == members.first ? 0 : 4)

                ProviderQuotaCard(tool: member, density: density, compact: false, embedded: true)
            }
        }
        .padding(density.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }

    private func planBadge(for tool: ToolType) -> String? {
        let account = environment.account(for: tool)
        let label = settingsStore.settings.planBadgeLabel(
            for: tool,
            quotaPlan: account.flatMap { quotaService.cachedQuota(for: $0.id)?.plan },
            accountPlan: account?.plan
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        return label?.isEmpty == false ? label : nil
    }
}

/// Overview card for the SpaceXSI provider family. Grok, Cursor, and the
/// cloud-only Grok Bot quota are separate SubProviders in the same card.
private struct GrokCombinedCard: View {
    let density: Theme.Density

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var quotaService: QuotaService

    var body: some View {
        let grokAccount = environment.account(for: .grok)
        let cursorAccount = environment.account(for: .cursor)
        let cursorQuota = cursorAccount.flatMap { quotaService.cachedQuota(for: $0.id) }
            ?? environment.quota(for: .cursor)
        // On The X Subscription Cursor draws from Grok's weekly pool. Cursor
        // then answers with its plan badge and only the `grok_bot_weekly`
        // bucket, which is that same pool. When the Grok section above has a
        // live snapshot the pool is already drawn there, with its split by
        // product, so Cursor and Grok Bot collapse to one line of members.
        // Without a Grok snapshot — Grok unconfigured, failed, or another
        // account — the Grok Bot section stays as the pool's only view.
        let grokQuota = grokAccount.flatMap { quotaService.cachedQuota(for: $0.id) }
        let grokHasLivePool = grokQuota.map { !$0.buckets.isEmpty && $0.error == nil } ?? false
            && grokAccount.map { quotaService.lastErrorByAccount[$0.id] == nil } ?? false
        let cursorIsUnified = cursorQuota.map { quota in
            quota.error == nil
                && !quota.buckets.contains { $0.id == "models" || $0.id == "other_models" }
                && cursorAccount.map { $0.source != .notConfigured } ?? true
        } ?? false
        // Cursor and Grok sign in separately and may be different accounts:
        // one pool is recognised by its reset, which the two providers
        // report to the millisecond; two pools that do not reset together
        // are both kept on screen.
        let samePool: Bool = {
            guard let grokReset = grokQuota?.weeklyBucket?.resetAt,
                  let cursorReset = cursorQuota?.bucket(id: "grok_bot_weekly")?.resetAt
            else { return false }
            return abs(grokReset.timeIntervalSince(cursorReset)) < 60
        }()
        let cursorPoolShownByGrok = cursorIsUnified && grokHasLivePool && samePool
        let showsCursor = !cursorIsUnified
            && ((cursorAccount.map { $0.source != .notConfigured } ?? false) || cursorQuota != nil)
        let showsGrokBot = !cursorPoolShownByGrok
            && cursorQuota?.buckets.contains { $0.id == "grok_bot_weekly" } == true
        let anyInFlight = [grokAccount, cursorAccount].compactMap { $0 }.contains {
            quotaService.inFlightAccountIds.contains($0.id)
        }
        let grokBadge = planBadge(for: .grok, account: grokAccount)
        let cursorBadge = planBadge(for: .cursor, account: cursorAccount)
        // The X Subscription: one pool read by both accounts. The product
        // row names the plan, the pool is drawn once (Cursor's finer
        // reading over xAI's rounded one), and the members sit under it.
        // Only while Cursor's latest refresh succeeded: a failed refresh
        // leaves its last snapshot cached with the error recorded beside
        // it, and a pool drawn from that stale figure would hide both the
        // error and the freshness warning Cursor's own section shows.
        let sharedPool = SharedPoolSummary.resolve(environment: environment)
        // The X Subscription proper: the Grok account says it is on the
        // unified pool. One card, Grok's pool with its split by product,
        // and no Cursor or Grok Bot rows — Cursor's account is a duplicate
        // reader there and its errors are not this card's (`XSubscriptionPolicy`).
        let unified = environment.isXSubscriptionUnified
        let showsXSubscription = unified || sharedPool != nil
        let showsLegacyMembers = !showsXSubscription

        VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .center, spacing: 8) {
                ProviderSectionTitle(
                    tool: .grok,
                    title: ToolType.grok.vendorName,
                    subtitle: nil,
                    titleFontSize: density.titleFontSize,
                    subtitleFontSize: density.subtitleFontSize,
                    iconSize: 16,
                    badgeSize: 24
                )
                Spacer(minLength: 4)
                BorderlessIconButton(
                    systemImage: "arrow.clockwise",
                    help: L10n.Common.refresh
                ) {
                    if unified {
                        environment.refresh(.grok)
                    } else {
                        environment.refresh(tools: [.grok, .cursor])
                    }
                }
                .disabled(anyInFlight)
                if anyInFlight {
                    ProgressView().controlSize(.small)
                        .frame(width: 16, height: 16)
                }
            }


            if showsXSubscription {
                HStack(alignment: .center, spacing: 6) {
                    BrandMarkIconView(mark: .xSubscription, size: 13)
                        .opacity(0.85)
                    Text(SharedPoolSummary.subProviderName)
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let badge = unified ? grokBadge : (grokBadge ?? cursorBadge) {
                        PlanBadgeView(text: badge, fontSize: max(9, density.subtitleFontSize - 1))
                    }
                }

                // The pool row through the provider card, so the reset-credit
                // inventory, the split by product, a live error and the
                // freshness warning stay.
                ProviderQuotaCard(
                    tool: .grok,
                    density: density,
                    compact: false,
                    embedded: true,
                    includedBucketIDs: ["weekly"],
                    bucketOverride: sharedPool?.bucket
                )
            } else {
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: .grok, size: 13)
                        .opacity(0.85)
                    Text("Grok")
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let grokBadge {
                        PlanBadgeView(text: grokBadge, fontSize: max(9, density.subtitleFontSize - 1))
                    }
                }

                ProviderQuotaCard(
                    tool: .grok,
                    density: density,
                    compact: false,
                    embedded: true
                )
            }

            if showsLegacyMembers, cursorIsUnified, !showsGrokBot {
                // The members of the pool drawn above: Cursor and Grok Bot
                // on the same plan, with nothing of their own to chart. Also
                // the row a configured Cursor keeps when no pool reading is
                // on screen at all (its status call failed and Grok has no
                // snapshot), so the account and its plan never vanish.
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: .cursor, size: 13)
                        .opacity(0.85)
                    Text(ToolType.cursor.toolName)
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    BrandMarkIconView(mark: .grokBot, size: 13)
                        .opacity(0.85)
                        .padding(.leading, 6)
                    Text("Grok Bot")
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let cursorBadge {
                        PlanBadgeView(text: cursorBadge, fontSize: max(9, density.subtitleFontSize - 1))
                    }
                }
                .padding(.top, 4)
            }

            if showsLegacyMembers, showsCursor {
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: .cursor, size: 13)
                        .opacity(0.85)
                    Text(ToolType.cursor.toolName)
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let cursorBadge {
                        PlanBadgeView(text: cursorBadge, fontSize: max(9, density.subtitleFontSize - 1))
                    }
                }
                .padding(.top, 4)

                ProviderQuotaCard(
                    tool: .cursor,
                    density: density,
                    compact: false,
                    embedded: true,
                    includedBucketIDs: ["models", "other_models"]
                )

            }

            if showsLegacyMembers, showsGrokBot {
                    HStack(alignment: .center, spacing: 6) {
                        BrandMarkIconView(mark: .grokBot, size: 13)
                            .opacity(0.85)
                        Text("Grok Bot")
                            .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if let cursorBadge {
                            PlanBadgeView(text: cursorBadge, fontSize: max(9, density.subtitleFontSize - 1))
                        }
                    }
                    .padding(.top, 4)

                    ProviderQuotaCard(
                        tool: .cursor,
                        density: density,
                        compact: false,
                        embedded: true,
                        includedBucketIDs: ["grok_bot_weekly"],
                        suppressGroupTitles: true,
                        showsFreshnessWarning: false
                    )
            }
        }
        .padding(density.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }

    private func planBadge(for tool: ToolType, account: AccountIdentity?) -> String? {
        let quotaPlan = account.flatMap { quotaService.cachedQuota(for: $0.id)?.plan }
        let label = settingsStore.settings.planBadgeLabel(
            for: tool,
            quotaPlan: quotaPlan,
            accountPlan: account?.plan
        )
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}

/// The dedicated Google AI sub-page (still routed through `OverviewPage.googleAI`
/// for backwards compatibility with persisted menu-bar settings, but labelled "Google AI" at
/// every user-facing surface). Provider pages share one asymmetric layout:
/// live quota, forecast and service status remain together in the narrow left
/// column; cost and analytics use the wider right column.
private struct GeminiTabPage: View {
    let density: Theme.Density

    var body: some View {
        // The Google AI page combines Gemini Web + AntiGravity cost.
        ProviderDetailView(tool: .gemini, density: density)
    }
}

/// Empty state for the Gemini sub-page cost section. AntiGravity's
/// `.pb`-only cascades are fetched from the running language server, so
/// the first sync needs AntiGravity open; the result is then cached and
/// survives Antigravity quitting.
private struct GeminiCostEmptyCard: View {
    let density: Theme.Density

    var body: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .center, spacing: 8) {
                ProviderSectionTitle(
                    tool: .gemini,
                    title: L10n.Cost.GoogleAI.title,
                    subtitle: L10n.Cost.noUsageYet,
                    titleFontSize: density.titleFontSize,
                    subtitleFontSize: density.subtitleFontSize,
                    iconSize: 16,
                    badgeSize: 24
                )
                Spacer(minLength: 4)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.Cost.Gemini.emptyTitle)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
                Text(L10n.Cost.Gemini.emptyDetail)
                    .font(.system(size: max(10, density.subtitleFontSize - 1)))
                    .foregroundStyle(.tertiary)
                    .lineLimit(nil)
            }
            Spacer(minLength: 0)
        }
        .padding(density.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }
}

/// The Overview's cost and token headline grid — the left half of what used to
/// be a hard-coded header row, now an arrangeable module.
///
/// It keeps its pinned height (`Theme.Density.overviewSummaryHeight`), which is
/// what makes it read as one row with the status card beside it; the width comes
/// from whichever column the layout puts it in, like every other card.
private struct OverviewCostSummaryCard: View {
    let density: Theme.Density

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var costService: CostUsageService
    @EnvironmentObject var settingsStore: SettingsStore
    /// All devices, or this Mac alone, when there are others to count.
    /// Window state in `UserDefaults`, like the Workbench's page: writing it
    /// through `AppSettings` would wake every settings subscriber.
    @State private var ledgerTokens: UsageTokenHeadlineTotals?
    @AppStorage("overview.costDeviceScope") private var deviceScopeRaw = OverviewDeviceScope.allDevices.rawValue
    @State private var showsDevices = false

    private var deviceScope: OverviewDeviceScope {
        OverviewDeviceScope(rawValue: deviceScopeRaw) ?? .allDevices
    }

    var body: some View {
        // Headline totals span every cost-aware provider, including
        // Google AI (Gemini + AntiGravity): AntiGravity usage is now
        // captured offline (`.db`) and via the language-server RPC
        // (`.pb`), so it's reliable enough to roll up here.
        let visibleCostProviders = ToolType.costAwareProviders.filter(settingsStore.displayVisibility.showsUsage)
        // Ten reduce passes, a per-provider calendar scan for "yesterday", and
        // two peak scans over the combined daily history — all of it derived
        // once per cost refresh in Core rather than once per render pass here.
        // With other devices in the sync group the headline counts them all
        // (or this Mac alone, by choice), from the same per-device overview
        // the Devices and Usage pages read. With none it is what it always was.
        let overview = environment.deviceSync.costOverview(tools: visibleCostProviders)
        let breakdown = OverviewDeviceBreakdown(overview, devices: environment.deviceSync.devices)
        let thisMacOnly = costService.overviewUsesLocalOnly(
            hasPicker: breakdown != nil, selectedLocal: deviceScope == .thisMac, tools: visibleCostProviders)
        let totals = thisMacOnly
            ? breakdown?.local ?? overview.local ?? costService.totals(of: visibleCostProviders)
            : (breakdown == nil && overview.unrecoverableThrough == nil ? costService.totals(of: visibleCostProviders) : overview.total)
        let unavailable: Set<CostTimeframe> = thisMacOnly ? [] : overview.unavailablePeriods
        let remote = thisMacOnly ? costService.standaloneProbeTotals(of: visibleCostProviders)
            : breakdown?.remote ?? costService.remoteTotals(of: visibleCostProviders)
        let headlineTokens = costService.overviewTokenHeadline(
            tools: visibleCostProviders, localLedger: ledgerTokens, displayedTotals: totals,
            selectedRemote: remote, thisMacOnly: thisMacOnly
        )
        let tokenTaskID = visibleCostProviders.map(\.rawValue).joined(separator: ",")
            + "|\(costService.lastRefreshedAt?.timeIntervalSince1970 ?? 0)"
        VStack(alignment: .leading, spacing: 8) {
            // Centred: the device chip is a capsule in a smaller font, and
            // the refresh button has no text, so a baseline row would hang
            // both below the title.
            HStack(alignment: .center, spacing: 8) {
                Text(L10n.Cost.title)
                    .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
                if let breakdown {
                    devicesChip(breakdown)
                }
                Spacer()
                if !thisMacOnly, environment.deviceSync.offersSharedUsage {
                    SharedUsageTimestamp(model: environment.deviceSync, fallback: costService.lastRefreshedAt,
                                         fontSize: max(9, density.subtitleFontSize - 1), openSettings: openSharedRow)
                } else if let lastRefreshed = costService.lastRefreshedAt {
                    Text(ResetCountdownFormatter.updatedAgo(from: lastRefreshed, now: Date()))
                        .font(.system(size: max(9, density.subtitleFontSize - 1)))
                        .foregroundStyle(.tertiary)
                }
                if costService.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 12, height: 12)
                }
                BorderlessIconButton(systemImage: "arrow.clockwise", help: L10n.Cost.refreshData) {
                    environment.refreshCostUsage()
                }
                .disabled(costService.isRefreshing)
            }
            if !thisMacOnly, let issue = costService.historyIssue(for: visibleCostProviders),
               issue != .unrecoverable || overview.unavailableStatus != nil {
                UsageHistoryNotice(issue: issue, title: L10n.Cost.History.allProviders)
                if overview.unavailableStatus != nil { sharedSettingsButton }
            } else if !thisMacOnly && overview.groupWaitingForRepublication {
                Label(L10n.Settings.DeviceSync.State.syncing, systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            } else if !thisMacOnly && (overview.unavailableStatus != nil || !overview.expiredDays.isEmpty) {
                HStack(spacing: 10) {
                    Label(L10n.Quota.Forecast.Metric.unavailable, systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                    if overview.unavailableStatus != nil { sharedSettingsButton }
                }
                .frame(maxWidth: overview.unavailableStatus != nil ? .infinity : nil, maxHeight: .infinity)
            } else {
                // 4 × 3 summary: durable all-time/peak context first, followed by
                // matching cost and token timeframes. The flexible gaps use the
                // full pinned height, instead of leaving one empty band below the
                // third row.
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 0) {
                        metric(label: L10n.Cost.Metric.totalCost, value: unavailable.contains(.all) ? "—" : formatCost(totals.allTimeCostUSD), highlight: true)
                        divider
                        metric(label: L10n.Cost.Metric.totalTokens, value: unavailable.contains(.all) ? "—" : formatTokens(headlineTokens.allTimeTokens), highlight: true)
                        divider
                        metric(label: L10n.Cost.Metric.peakDay, value: unavailable.contains(.all) ? "—" : formatCost(totals.peakDayCostUSD))
                        divider
                        metric(label: L10n.Cost.Metric.peakTokenDay, value: unavailable.contains(.all) ? "—" : formatTokens(headlineTokens.peakDayTokens))
                    }
                    Spacer(minLength: 8)
                    HStack(alignment: .top, spacing: 0) {
                        metric(label: L10n.Cost.Timeframe.today, value: unavailable.contains(.today) ? "—" : formatCost(totals.todayCostUSD))
                        divider
                        metric(label: L10n.Cost.Timeframe.yesterday, value: unavailable.contains(.yesterday) ? "—" : formatCost(totals.yesterdayCostUSD))
                        divider
                        metric(label: L10n.Cost.Metric.sevenDay, value: unavailable.contains(.week) ? "—" : formatCost(totals.last7DaysCostUSD))
                        divider
                        metric(label: L10n.Cost.Metric.thirtyDay, value: unavailable.contains(.month) ? "—" : formatCost(totals.last30DaysCostUSD))
                    }
                    Spacer(minLength: 8)
                    HStack(alignment: .top, spacing: 0) {
                        metric(label: L10n.Cost.Metric.todayTokens, value: unavailable.contains(.today) ? "—" : formatTokens(headlineTokens.todayTokens))
                        divider
                        metric(label: L10n.Cost.Metric.yesterdayTokens, value: unavailable.contains(.yesterday) ? "—" : formatTokens(headlineTokens.yesterdayTokens))
                        divider
                        metric(label: L10n.Cost.Metric.sevenDayTokens, value: unavailable.contains(.week) ? "—" : formatTokens(headlineTokens.last7DaysTokens))
                        divider
                        metric(label: L10n.Cost.Metric.thirtyDayTokens, value: unavailable.contains(.month) ? "—" : formatTokens(headlineTokens.last30DaysTokens))
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(density.cardPadding)
        .frame(
            maxWidth: .infinity,
            minHeight: density.overviewSummaryHeight,
            idealHeight: density.overviewSummaryHeight,
            maxHeight: density.overviewSummaryHeight,
            alignment: .topLeading
        )
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
        .task(id: tokenTaskID) {
            guard let ledger = environment.usageLedger else { return }
            ledgerTokens = try? await ledger.tokenHeadlineTotals(tools: visibleCostProviders)
        }
    }

    private func openSharedRow() {
        environment.deviceSync.showsSharedRow = true
        environment.showSettings(.page(.remote))
    }

    private var sharedSettingsButton: some View {
        Button(L10n.Common.openSettings, action: openSharedRow)
            .controlSize(.small)
    }

    private func devicesChip(_ breakdown: OverviewDeviceBreakdown) -> some View {
        Button {
            showsDevices.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: deviceScope == .thisMac ? "desktopcomputer" : "macbook.and.iphone")
                    .font(.system(size: max(8, density.subtitleFontSize - 3), weight: .semibold))
                Text(breakdown.chipTitle(scope: deviceScope))
                    .font(.system(size: max(9, density.subtitleFontSize - 2), weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
            .contentShape(Capsule())
        }
        .buttonStyle(.vibeBar(cornerRadius: 9))
        .help(L10n.Popover.Overview.Devices.help)
        .accessibilityLabel(L10n.Popover.Overview.Devices.accessibility(scope: breakdown.chipTitle(scope: deviceScope)))
        .popover(isPresented: $showsDevices, arrowEdge: .bottom) {
            OverviewDeviceBreakdownView(breakdown: breakdown, scope: Binding(
                get: { deviceScope },
                set: { deviceScopeRaw = $0.rawValue }
            ), shared: environment.deviceSync.sharedSurface, openShared: openSharedRow)
        }
    }

    private var divider: some View {
        Divider()
            .frame(height: 28)
            .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func metric(label: String, value: String, highlight: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: max(8, density.subtitleFontSize - 2), weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)
            Text(value)
                .font(.system(
                    size: highlight ? density.bucketTitleFontSize + 1 : density.bucketTitleFontSize,
                    weight: highlight ? .bold : .semibold,
                    design: .rounded
                ).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatCost(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        if value < 0.01 { return "$0.00" }
        if value < 100  { return String(format: "$%.2f", value) }
        return String(format: "$%.0f", value)
    }

    private func formatTokens(_ tokens: Int64) -> String {
        if tokens >= 1_000_000_000 { return String(format: "%.2fB", Double(tokens) / 1_000_000_000) }
        if tokens >= 1_000_000 { return String(format: "%.2fM", Double(tokens) / 1_000_000) }
        if tokens >= 1_000 { return String(format: "%.1fk", Double(tokens) / 1_000) }
        return "\(tokens)"
    }
}

/// The Overview's live provider-status grid — the right half of the old header
/// row, now an arrangeable module.
///
/// Pinned to exactly `minHeight` — before its background, mirroring the cost
/// summary's frame — so the two cards always read as one aligned pair, the way
/// the old header row's outer pin kept them. The tile grid divides the pinned
/// interior rather than growing the card.
private struct OverviewStatusSummaryCard: View {
    let density: Theme.Density
    let minHeight: CGFloat
    let tools: [ToolType]

    @EnvironmentObject var serviceStatus: ServiceStatusController

    var body: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.Status.Overview.title)
                    .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
                Spacer()
                if let lastFetched = serviceStatus.lastFetched {
                    Text(ResetCountdownFormatter.updatedAgo(from: lastFetched, now: Date()))
                        .font(.system(size: max(9, density.subtitleFontSize - 1)))
                        .foregroundStyle(.tertiary)
                }
                if !serviceStatus.inFlight.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 12, height: 12)
                }
                BorderlessIconButton(systemImage: "arrow.clockwise", help: L10n.Status.Card.refresh) {
                    serviceStatus.refreshAll()
                }
                .disabled(!serviceStatus.inFlight.isEmpty)
            }
            if tools.isEmpty {
                Text(L10n.Status.Overview.enableProvider)
                    .font(.system(size: max(9, density.subtitleFontSize - 1)))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                let plan = statusGridPlan(toolCount: tools.count)
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: density.cardSpacing, alignment: .top),
                        count: plan.columns
                    ),
                    alignment: .leading,
                    spacing: density.cardSpacing
                ) {
                    ForEach(tools, id: \.self) { tool in
                        providerStatusTile(tool, plan: plan)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(density.cardPadding)
        // Pinned exactly, and before the background, so the rounded card is
        // drawn at this height rather than at whatever the tile grid would
        // prefer — a frame applied outside the background would leave the
        // oversized card bleeding past it. Mirrors the cost summary's frame.
        .frame(
            maxWidth: .infinity,
            minHeight: minHeight,
            idealHeight: minHeight,
            maxHeight: minHeight,
            alignment: .topLeading
        )
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }

    /// How the tiles share the pinned card. Each tile keeps two lines — the
    /// state row and the provider's own words — while that fits; past four
    /// companies the rows get too short for two lines, so a tile collapses to
    /// its state row and keeps the words in its tooltip, and past six a third
    /// column (with no state word, the icon already says it) keeps the rows
    /// tall enough for that one line. The card never grows: it is pinned
    /// beside the cost summary.
    private struct StatusGridPlan {
        let columns: Int
        let tileHeight: CGFloat
        let showsDetail: Bool
        let showsStateLabel: Bool
    }

    private func statusGridPlan(toolCount: Int) -> StatusGridPlan {
        let count = max(1, toolCount)
        let iconRow = density.bucketTitleFontSize + 6
        let verticalPadding = max(4, density.cardPadding - 9) * 2
        let detailLine = ceil(max(9, density.subtitleFontSize - 1) * 1.25)
        let twoLines = iconRow + density.bucketRowSpacing + detailLine + verticalPadding
        let oneLine = iconRow + verticalPadding
        func rows(_ columns: Int) -> Int { Int(ceil(Double(count) / Double(min(columns, count)))) }

        let twoColumns = min(2, count)
        let twoColumnHeight = statusTileHeight(rowCount: rows(2))
        if twoColumnHeight >= twoLines {
            return StatusGridPlan(columns: twoColumns, tileHeight: twoColumnHeight, showsDetail: true, showsStateLabel: true)
        }
        if twoColumnHeight >= oneLine {
            return StatusGridPlan(columns: twoColumns, tileHeight: twoColumnHeight, showsDetail: false, showsStateLabel: true)
        }
        return StatusGridPlan(
            columns: min(3, count),
            tileHeight: max(oneLine, statusTileHeight(rowCount: rows(3))),
            showsDetail: false,
            showsStateLabel: false
        )
    }

    private func statusTileHeight(rowCount: Int) -> CGFloat {
        let rows = max(1, rowCount)
        // The refresh button keeps the header at least 22 pt tall regardless
        // of the title font, so budgeting less would overdraw the pin below.
        let headerHeight = max(22, density.bucketTitleFontSize + 6)
        let gridSpacing = CGFloat(max(0, rows - 1)) * density.cardSpacing
        let available = minHeight
            - density.cardPadding * 2
            - headerHeight
            - density.cardSpacing
            - gridSpacing
        // The card's pinned height is authoritative — the tiles divide what is
        // left rather than growing the card past the cost summary beside it.
        // `statusGridPlan` picks a column count and tile shape that fit.
        return max(0, available / CGFloat(rows))
    }

    private func providerStatusTile(_ tool: ToolType, plan: StatusGridPlan) -> some View {
        let projection = serviceStatus.projection(for: tool)
        let state = statusState(projection)
        let detail = statusDetail(projection, state: state)
        let uptime = projection.snapshot.flatMap {
            $0.aggregateUptimePercent > 0 ? $0.aggregateUptimePercent : nil
        }
        return VStack(alignment: .leading, spacing: density.bucketRowSpacing) {
            HStack(spacing: plan.showsStateLabel ? 7 : 8) {
                if plan.showsStateLabel {
                    Image(systemName: state.iconName)
                        .font(.system(size: density.bucketTitleFontSize + 1, weight: .semibold))
                        .foregroundStyle(state.color)
                        .frame(width: 17, height: 17)
                }
                // Framed at its drawn size, not a fixed 22 pt box: the icon row
                // sets the tile's tallest line, and the pinned card leaves each
                // tile (height − chrome) / rows — at compact density that is
                // 45 pt, and four points of air here were what pushed the
                // detail line out of it.
                CompanyBrandIconView(tool: tool, size: density.bucketTitleFontSize + 6)
                    .opacity(0.9)
                    .frame(
                        width: density.bucketTitleFontSize + 6,
                        height: density.bucketTitleFontSize + 6
                    )
                    // A third-width tile has no room for the state icon beside
                    // the mark and the company name, so the state rides on the
                    // mark as a badge instead of truncating the name.
                    .overlay(alignment: .bottomTrailing) {
                        if !plan.showsStateLabel {
                            Image(systemName: state.iconName)
                                .font(.system(size: max(8, density.subtitleFontSize - 3), weight: .bold))
                                .foregroundStyle(state.color)
                                .background(Circle().fill(.background).padding(-1))
                                .offset(x: 4, y: 3)
                        }
                    }
                Text(statusTitle(for: tool))
                    .font(.system(size: density.subtitleFontSize + 1, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: plan.showsStateLabel ? 4 : 0)
                if plan.showsStateLabel {
                    Text(state.label)
                        .font(.system(size: max(9, density.subtitleFontSize - 1), weight: .semibold, design: .rounded))
                        .foregroundStyle(state.color)
                        .lineLimit(1)
                }
            }
            if plan.showsDetail {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(detail)
                        .font(.system(size: max(9, density.subtitleFontSize - 1)))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let uptime {
                        Text(String(format: "%.2f%%", uptime))
                            .font(.system(size: max(9, density.subtitleFontSize - 1), weight: .medium, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, plan.showsStateLabel ? density.cardPadding - 2 : max(6, density.cardPadding - 6))
        // The vertical budget is fixed by the pinned card: icon row + row
        // spacing + one detail line + this padding must fit within
        // (summary height − card chrome) / 2 at every density — 45/54/66 pt.
        // With the old max(6, padding − 4) the interior needed more than the
        // pin allowed and the detail line was compressed to nothing.
        .padding(.vertical, max(4, density.cardPadding - 9))
        .frame(minHeight: plan.tileHeight, maxHeight: plan.tileHeight, alignment: .center)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(state.color.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(state.color.opacity(0.18), lineWidth: 0.6)
        )
        // Whatever a collapsed tile leaves out is still one hover away.
        .help(
            ([statusTitle(for: tool), state.label, detail]
                + [uptime.map { String(format: "%.2f%%", $0) }].compactMap { $0 })
                .joined(separator: " · ")
        )
    }

    private func statusDetail(
        _ projection: ServiceStatusController.Projection,
        state: OverviewStatusState
    ) -> String {
        if projection.isRefreshing { return L10n.Status.Overview.refreshing }
        if projection.error != nil { return L10n.Status.Overview.fetchFailed }
        if let incident = projection.snapshot?.recentIncidents.first, !incident.isResolved {
            return incident.name
        }
        // `effectiveDescription`, not `description`: the stored field holds
        // only what the provider itself published, and is empty for the
        // feeds that publish an indicator and no wording. The accessor is
        // what turns that into our own translated summary.
        return projection.snapshot?.effectiveDescription ?? state.detail
    }

    private func statusState(_ projection: ServiceStatusController.Projection) -> OverviewStatusState {
        if projection.isRefreshing {
            return .checking
        }
        if projection.error != nil {
            return .down
        }
        guard let indicator = projection.snapshot?.effectiveIndicator else {
            return .checking
        }
        switch indicator {
        case .none:
            return .up
        case .maintenance:
            return .maintenance
        case .minor, .major:
            // Partial degradation should not look like a hard outage. AQ
            // pointed out that an OpenAI page reporting a degraded sub-system
            // was rendering as the same red X we use for "fully down", which
            // overstated the severity. Reserve the red X for `.critical` only.
            return .degraded
        case .critical:
            return .down
        }
    }

    private func statusTitle(for tool: ToolType) -> String {
        // Service-status row always renders at the L1 vendor level —
        // the Gemini/AntiGravity pair both roll up to Google so the
        // shared status feed gets one "Google" header instead of two.
        tool.statusProviderName
    }

}

private enum OverviewStatusState {
    case up
    case degraded
    case down
    case checking
    case maintenance

    var label: String {
        switch self {
        case .up:          return L10n.Status.Overview.up
        case .degraded:    return L10n.Status.Component.degraded
        case .down:        return L10n.Status.Overview.down
        case .checking:    return L10n.Status.Overview.checking
        case .maintenance: return L10n.Status.Component.maintenance
        }
    }

    var iconName: String {
        switch self {
        case .up:          return "checkmark.circle.fill"
        case .degraded:    return "exclamationmark.triangle.fill"
        case .down:        return "xmark.octagon.fill"
        case .checking:    return "arrow.clockwise.circle.fill"
        case .maintenance: return "wrench.and.screwdriver.fill"
        }
    }

    var detail: String {
        switch self {
        case .up:          return L10n.Status.Component.operational
        case .degraded:    return L10n.Status.Component.partialOutage
        case .down:        return L10n.Status.Overview.needsAttention
        case .checking:    return L10n.Status.Overview.checking
        case .maintenance: return L10n.Status.Component.maintenance
        }
    }

    var color: Color {
        switch self {
        case .up:          return .green
        // Yellow-gold reads as "warning" without escalating to the red used
        // for full outages. Same tone the pace marker uses for "slightly
        // ahead" so the palette stays consistent.
        case .degraded:    return Color(red: 0.96, green: 0.72, blue: 0.20)
        case .down:        return .red
        case .checking:    return .blue
        case .maintenance: return .blue
        }
    }
}

/// Cost card for the Overview right column — full Cost History bar chart with
/// timeframe picker, plus a 4-column summary header. Tall enough to roughly
/// match the height of the left-column quota cards (~280pt by default).
private struct OverviewCostCard: View {
    let tool: ToolType
    let density: Theme.Density
    var snapshotOverride: CostSnapshot? = nil
    var titleOverride: String? = nil
    var emptyMessageOverride: String? = nil
    var toolNameOverride: String? = nil
    var heatmapTitleOverride: String? = nil

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var costService: CostUsageService
    @State private var detailPresented: Bool = false

    var body: some View {
        let snapshot = snapshotOverride ?? environment.costService.snapshot(for: tool)
        let title = titleOverride ?? "\(tool.vendorName) Cost"
        let toolName = toolNameOverride ?? tool.vendorName
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .center) {
                ProviderSectionTitle(
                    tool: tool,
                    title: title,
                    titleFontSize: density.titleFontSize,
                    subtitleFontSize: density.subtitleFontSize,
                    iconSize: 15,
                    badgeSize: 22
                )
                Spacer(minLength: 4)
                if costService.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 12, height: 12)
                }
                BorderlessIconButton(systemImage: "arrow.clockwise", help: L10n.Cost.refreshProvider(provider: toolName)) {
                    environment.refreshCostUsage()
                }
                .disabled(costService.isRefreshing)
                if snapshot != nil {
                    Button {
                        detailPresented = true
                    } label: {
                        Image(systemName: "rectangle.expand.vertical")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.vibeBar)
                    .foregroundStyle(.secondary)
                    .help(L10n.Cost.openFullCharts)
                    .popover(isPresented: $detailPresented, arrowEdge: .trailing) {
                        CostDetailPopoverContent(
                            tool: tool,
                            density: density,
                            snapshotOverride: snapshot,
                            titleOverride: L10n.Cost.fullCharts(title: title),
                            toolNameOverride: toolName,
                            heatmapTitleOverride: heatmapTitleOverride
                        )
                            .vibeBarNoInitialFocus()
                    }
                }
            }
            if let snapshot, snapshot.jsonlFilesFound > 0 {
                CostSummaryRow(snapshot: snapshot, density: density)
                TopModelTile(snapshot: snapshot, density: density)
                CostHistoryView(
                    tool: tool,
                    snapshot: snapshot,
                    density: density,
                    chartHeight: density.detailCostChartHeight
                )
                    .padding(.top, 2)
            } else {
                Text(emptyMessageOverride ?? emptyMessage)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(density.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }

    private var emptyMessage: String {
        switch tool {
        case .codex:  return L10n.Cost.Empty.codex
        case .claude: return L10n.Cost.Empty.claude
        case .gemini: return L10n.Cost.Empty.gemini
        case .antigravity: return L10n.Cost.Empty.antigravity
        case .grok: return L10n.Cost.Empty.grok
        case .muse: return L10n.Cost.Empty.muse
        case .devin: return L10n.Cost.Empty.devin
        case .mistralVibe: return L10n.Cost.Empty.mistralVibe
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .cursor, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            // Misc providers' empty cost-history view shouldn't be
            // reachable (cost cards are gated on
            // `tool.supportsTokenCost`), but render a graceful
            // fallback if it ever is.
            return L10n.Cost.notTracked(provider: tool.menuTitle)
        }
    }
}

/// Detail popover surfaced when the user clicks the expand button on an
/// Overview cost card. Contains the yearly contribution heatmap + weekday-hour
/// heatmap + hourly burn rate.
private struct CostDetailPopoverContent: View {
    let tool: ToolType
    let density: Theme.Density
    var snapshotOverride: CostSnapshot? = nil
    var titleOverride: String? = nil
    var toolNameOverride: String? = nil
    var heatmapTitleOverride: String? = nil

    @EnvironmentObject var environment: AppEnvironment

    var body: some View {
        let snapshot = snapshotOverride ?? environment.costService.snapshot(for: tool)
        DetailPopoverShell(title: titleOverride ?? L10n.Cost.providerFullCharts(provider: tool.vendorName),
                           density: density, tool: tool, updatedAt: snapshot?.updatedAt) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: density.interSectionSpacing) {
                    if let snap = snapshot {
                        YearlyContributionHeatmapView(
                            history: snap.dailyHistory, density: density, toolName: toolNameOverride ?? tool.menuTitle)
                        UsageActivityView(heatmap: snap.heatmap, density: density, titleOverride: heatmapTitleOverride)
                    }
                }
            }
        }
    }

}

// MARK: - Single-provider detail (two-column waterfall)

/// Single-provider popover content. Two-column layout — narrow left for the
/// live subscription panel, wider right for cost charts and heatmaps. The two
/// columns size independently and do NOT have to match in height.
///
/// Left column (fixed order, narrow):
///   1. One Subscription Utilization card per quota group, in provider order.
///      The first carries the provider header; each carries its own rows,
///      reset-history strips and quota-history chart.
///   2. Service Status
///
/// Right column (wide): Cost summary → Cost History → Model Ranking →
/// yearly contribution heatmap → weekday-hour heatmap.
private struct ProviderDetailView: View {
    let tool: ToolType
    let density: Theme.Density

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var layoutModel: PageLayoutModel
    /// Observed so the page's *module set* tracks the data behind it. The
    /// catalog asks these two which quota groups and which cost cards exist;
    /// reading them only through `environment`, which publishes neither, left a
    /// group that arrived on the first refresh — or the cost cards after the
    /// first scan — missing until something unrelated redrew the page.
    ///
    /// This is a separate trigger from the clock below, and deliberately so:
    /// a service publish re-runs `body` and rebuilds the descriptors, while a
    /// timeline tick re-runs only the closure inside `TimelineView`, which
    /// captures them. Ticking never re-derives the page.
    @EnvironmentObject var quotaService: QuotaService
    @EnvironmentObject var costService: CostUsageService
    /// Present only on the Layout Studio's stage — see `StudioPageOverride`.
    @Environment(\.studioPageOverride) private var studioPageOverride

    var body: some View {
        let page = PageLayoutPageID.detail(tool)
        let descriptors = PageModuleCatalog.descriptors(
            for: page,
            environment: environment,
            settings: settingsStore.settings
        )
        // `auto` returns the page's built-in split here, so a provider page
        // needs no second branch: every mode renders the same fixed-order
        // columns, only their contents differ.
        let proposed = studioPageOverride?.page == page ? studioPageOverride?.arrangement : nil
        let resolved = proposed ?? layoutModel.arrangement(
            for: page,
            descriptors: descriptors,
            spacing: Double(density.interSectionSpacing)
        )
        let context = ProviderPageContext(
            pageTool: tool,
            groups: PageModuleCatalog.quotaGroupModules(tool: tool, environment: environment),
            snapshot: PageModuleCatalog.detailCostSnapshot(tool: tool, environment: environment)
        )
        // Exactly one periodic clock per page, at the page level. The quota
        // group cards' countdown strings are the only thing on the page that
        // reads the wall clock; they take the tick as plain data so no card
        // owns a timer of its own. `QuotaHistoryChartView` stays `.equatable()`
        // inside `QuotaGroupCard`, so the chart still ignores the tick.
        //
        // `PageClock` rather than `TimelineView(.periodic(from: .now, ...))`:
        // the anchor has to be stable across body passes (otherwise every
        // re-render re-phases the tick and the forecast memo never hits), and
        // the popover keeps this tree alive after it closes, so the clock has
        // to stop while it is hidden.
        PageClock(interval: 30) { tickDate in
            PageLayoutColumns(
                page: page,
                descriptors: descriptors,
                arrangement: resolved,
                // On `auto` the columns keep the exact clamped narrow-left
                // widths they have always had. The ratio presets take over in
                // the other two modes — including `compact`, where the ratio
                // is one of the inputs the packer balanced against.
                //
                // A drag on the Studio's stage lands the page in `manual`,
                // so the columns take the ratio widths from the moment a
                // card lifts rather than jumping to them at the drop.
                widths: layoutModel.isCustomized(page) || proposed != nil
                    ? PageColumnWidths(density: density, ratio: resolved.ratio)
                    : ProviderDetailColumnWidths(density: density).columnWidths,
                spacing: density.interSectionSpacing,
                model: layoutModel
            ) { descriptor in
                ProviderPageModule(
                    descriptor: descriptor,
                    context: context,
                    density: density,
                    mode: settingsStore.displayMode,
                    now: tickDate
                )
            }
        }
    }
}

/// Everything a provider page resolves once per pass and every one of its
/// modules draws from.
private struct ProviderPageContext {
    let pageTool: ToolType
    let groups: [QuotaGroupModule]
    let snapshot: CostSnapshot?

    /// Tool the cost cards are labelled and keyed by. Gemini's page shows the
    /// combined Gemini + AntiGravity total, which is carried on an AntiGravity
    /// snapshot but presented under the page's L1 company/brand.
    var costTool: ToolType { pageTool == .gemini ? .antigravity : pageTool }
    var costTitle: String? { "\(pageTool.vendorName) Cost" }
    var costToolName: String { pageTool.vendorName }
    var activityHeatmapTitle: String? { pageTool == .gemini ? L10n.Usage.WhenYouUse.googleAI : nil }

    func group(id: String) -> QuotaGroupModule? {
        groups.first { $0.id == id }
    }
}

/// The one place a provider-page module identity turns back into its card.
private struct ProviderPageModule: View {

    /// The provider pages whose empty cost card is one sentence, keyed by tool.
    static func emptyCostMessage(for tool: ToolType) -> String? {
        switch tool {
        case .muse: L10n.Cost.Empty.muse
        case .devin: L10n.Cost.Empty.devin
        case .mistralVibe: L10n.Cost.Empty.mistralVibe
        default: nil
        }
    }
    let descriptor: PageModuleDescriptor
    let context: ProviderPageContext
    let density: Theme.Density
    let mode: DisplayMode
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore
    /// Tick from the page's single clock. Plain data — this view never starts
    /// a timer, however many quota groups the page ends up arranging.
    let now: Date

    /// A provider whose account exists before it is connected (the
    /// cookie-backed ones) says how to connect it, rather than reporting the
    /// empty quota as missing utilization.
    private var awaitingSetupHint: String? {
        let awaited = context.groups.first?.tool ?? context.pageTool
        guard environment.account(for: awaited)?.source == .notConfigured else { return nil }
        return ProviderQuotaCard.loginHint(for: awaited)
    }

    var body: some View {
        switch descriptor.kind {
        case let .quotaGroup(groupID):
            if let group = context.group(id: groupID) {
                QuotaGroupCard(
                    module: group,
                    mode: mode,
                    density: density,
                    now: now,
                    // Only the provider-header card draws the refresh
                    // button, so only it needs the tools behind it.
                    refreshTools: group.showsProviderHeader
                        ? PageModuleCatalog.quotaRefreshTools(for: context.pageTool)
                        : [],
                    emptyMessage: group.rows.isEmpty && context.pageTool != .codex
                        && settingsStore.displayVisibility.showsQuota(group.tool)
                        ? (awaitingSetupHint ?? L10n.Quota.Group.noUtilization)
                        : nil
                )
            }
        case .serviceStatus:
            ServiceStatusCard(tools: [context.pageTool], density: density)
        case .resetHistoryCompare:
            // A source can still have recorded resets after tracking it is turned off.
            ResetHistoryCompareCard(
                density: density,
                tools: PageModuleCatalog.quotaHistoryTools(for: context.pageTool),
                titleOverride: L10n.ResetHistory.cardTitle
            )
        case .costHeader:
            if let snapshot = context.snapshot {
                CostHeaderCard(
                    tool: context.costTool,
                    snapshot: snapshot,
                    density: density,
                    titleOverride: context.costTitle,
                    toolNameOverride: context.pageTool.vendorName
                )
            }
        case .costHistory:
            if let snapshot = context.snapshot {
                CostHistoryView(
                    tool: context.costTool,
                    snapshot: snapshot,
                    density: density,
                    chartHeight: density.detailCostChartHeight
                )
            }
        case .modelRanking:
            if let snapshot = context.snapshot {
                ModelRankingList(snapshot: snapshot, density: density)
            }
        case .yearHeatmap:
            if let snapshot = context.snapshot {
                YearlyContributionHeatmapView(
                    history: snapshot.dailyHistory,
                    density: density,
                    toolName: context.costToolName
                )
            }
        case .activityHeatmap:
            if let snapshot = context.snapshot {
                UsageActivityView(
                    heatmap: snapshot.heatmap,
                    density: density,
                    titleOverride: context.activityHeatmapTitle
                )
            }
        case .costEmpty:
            if let issue = PageModuleCatalog.costIssue(context.pageTool, environment: environment) {
                UsageHistoryNotice(issue: issue, title: context.pageTool.vendorName)
            } else if context.pageTool == .gemini {
                GeminiCostEmptyCard(density: density)
            } else if let message = Self.emptyCostMessage(for: context.pageTool) {
                Text(message)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
            } else if context.pageTool == .grok {
                Text(L10n.Cost.SpaceXAI.empty)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
            } else {
                Text(L10n.Cost.Empty.genericCLI(provider: context.pageTool.menuTitle))
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
            }
        case .overviewCostSummary, .overviewStatusSummary, .overviewQuota, .overviewQuotaPart,
             .overviewQuotaHistoryAll, .overviewCostAll, .overviewCost,
             .overviewUsageMix, .overviewUpcomingResets,
             .overviewResetHistoryCompare, .overviewModelRanking,
             .overviewYearHeatmap, .overviewActivityHeatmap:
            // Overview families. `PageModuleCatalog` never puts them on a
            // provider page, and a stale identifier is dropped before it gets
            // here, so this is unreachable rather than a fallback.
            EmptyView()
        }
    }
}

/// Exact widths for the shared provider-detail shell. Flexible HStack children
/// use their intrinsic ideal size inside a vertical ScrollView, which can make
/// the analytics column wider than the visible popover. Resolve the two
/// columns from the shell's finite content width instead, while preserving the
/// existing narrow-left / wide-right density ratios.
private struct ProviderDetailColumnWidths {
    let left: CGFloat
    let right: CGFloat
    let total: CGFloat

    init(density: Theme.Density) {
        total = max(0, density.popoverWidth - density.popoverPaddingH * 2)
        let usable = max(0, total - density.interSectionSpacing)
        let preferredLeft = min(
            density.detailLeftColumnRange.upperBound,
            max(
                density.detailLeftColumnRange.lowerBound,
                density.popoverWidth * density.detailLeftColumnFraction
            )
        )
        let maximumLeft = max(
            density.detailLeftColumnRange.lowerBound,
            usable - density.detailRightColumnMinimum
        )
        left = min(preferredLeft, maximumLeft)
        right = max(0, usable - left)
    }

    var columnWidths: PageColumnWidths {
        PageColumnWidths(left: left, right: right, total: total)
    }
}

/// Composite Cost header for the provider's wide analytics column: 4-cell
/// summary row + Top Model.
private struct CostHeaderCard: View {
    let tool: ToolType
    let snapshot: CostSnapshot
    let density: Theme.Density
    var titleOverride: String? = nil
    var toolNameOverride: String? = nil

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var costService: CostUsageService

    var body: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            HStack(alignment: .center) {
                ProviderSectionTitle(
                    tool: tool,
                    title: titleOverride ?? L10n.Cost.Provider.title(provider: tool.vendorName),
                    titleFontSize: density.titleFontSize,
                    subtitleFontSize: density.subtitleFontSize,
                    iconSize: 15,
                    badgeSize: 22
                )
                Spacer()
                Text(snapshot.updatedAt, style: .relative)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
                if costService.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 12, height: 12)
                }
                BorderlessIconButton(systemImage: "arrow.clockwise", help: L10n.Cost.refreshProvider(provider: toolNameOverride ?? tool.menuTitle)) {
                    environment.refreshCostUsage()
                }
                .disabled(costService.isRefreshing)
            }
            CostSummaryRow(snapshot: snapshot, density: density)
            TopModelTile(snapshot: snapshot, density: density)
        }
        .padding(density.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .fill(.background.tertiary.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                .stroke(.separator.opacity(0.4), lineWidth: 0.5)
        )
    }
}

// MARK: - Provider quota card

/// Provider quota card. Renders all top-level buckets, then any grouped
/// (Additional Features) buckets, then live extras (credits / overage) at the
/// bottom — Extras is no longer its own tab.
///
/// When `accountId` is non-nil the card targets that specific account
/// (used by Gemini Web, where `.gemini` has a dedicated `web-gemini`
/// account). The default — `accountId == nil` — falls
/// back to "first account for this tool", which is the single-account
/// behaviour every other provider uses today.
///
/// Every caller is an Overview card. It draws a SubProvider's limit reset
/// credits as *inventory* — how many are left and when each expires — but
/// never their record: which were received or spent, and when, belongs to
/// that provider's own page (`QuotaGroupCard`), the Workbench Resets page
/// (`ResetCreditsRecordCard`) and the reset journal.
struct ProviderQuotaCard: View {
    let tool: ToolType
    var accountId: String?
    let density: Theme.Density
    /// When true, only the headline (no-group) buckets are rendered. Used in
    /// Overview where 3 cards are stacked. Single-provider popovers pass `false`
    /// so every bucket appears (Sonnet, Designs, Daily Routines, …).
    var compact: Bool = false
    /// When true, drop the outer rounded-rectangle chrome so the card can
    /// be nested inside a larger L1 company card. The combined Google AI and
    /// SpaceXSI cards use this for their L2 SubProvider sections.
    var embedded: Bool = false
    var includedBucketIDs: Set<String>?
    var suppressGroupTitles: Bool = false
    /// Only the partition carrying shared metadata shows account balances
    /// and reset credits when the overview splits a source across cards.
    var showsResetCreditInventory: Bool = true
    var showsFreshnessWarning: Bool = true
    /// In a shared product card, identify which source a status line applies to.
    var statusSource: String?
    /// A bucket drawn in place of the cached one with the same id — The X
    /// Subscription's pool, read to finer precision on another account.
    /// The card's chrome (reset credits, live error, freshness) still
    /// comes from this tool's own account.
    var bucketOverride: QuotaBucket?

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var quotaService: QuotaService

    var body: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            // The embedded variant lives inside a parent container
            // (e.g. GeminiCombinedCard) that already owns the L2
            // title + per-provider refresh. Rendering ProviderSectionTitle
            // again here produced two "Gemini" headers stacked on top of
            // each other — drop the inner header so the parent's title
            // is the only label.
            if !embedded {
                HStack(alignment: .center, spacing: 8) {
                    ProviderSectionTitle(
                        tool: tool,
                        title: tool.vendorName,
                        subtitle: nil,
                        titleFontSize: density.titleFontSize,
                        subtitleFontSize: density.subtitleFontSize,
                        iconSize: 16,
                        badgeSize: 24
                    )
                    Spacer(minLength: 4)
                    BorderlessIconButton(systemImage: "arrow.clockwise", help: L10n.Common.refresh) {
                        environment.refresh(tool)
                    }
                    .disabled(isProviderRefreshing)
                    if isProviderRefreshing {
                        ProgressView().controlSize(.small)
                            .frame(width: 16, height: 16)
                    }
                }
                HStack(alignment: .center, spacing: 6) {
                    ToolBrandIconView(tool: tool, size: 13)
                        .opacity(0.85)
                    Text(subProviderTitle)
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if resolvedPlanBadge?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                        PlanBadgeView(
                            text: resolvedPlanBadge,
                            fontSize: max(9, density.subtitleFontSize - 1)
                        )
                    }
                }
            }

            // A newer reading from another device is what the rows show; this
            // Mac's own staleness then says nothing about them, short of a
            // warning that needs the person (a sign-in).
            if let freshnessWarning = currentFreshnessWarning,
               syncedReading == nil || freshnessWarning.requiresAction {
                Label(
                    statusText(freshnessWarning.label),
                    systemImage: freshnessWarning.requiresAction
                        ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark"
                )
                    .font(.system(size: max(9, density.subtitleFontSize - 1), weight: .medium))
                    .foregroundStyle(freshnessWarning.requiresAction ? .red : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(freshnessWarning.help)
            }

            if !visibleBuckets.isEmpty {
                // One clock for the whole card. Every bucket row used to own a
                // `TimelineView(.periodic(from: .now, by: 30))`, which meant N
                // timers per card, N different tick phases, and therefore N
                // distinct `now` values reaching `QuotaService.paceForecast` —
                // the memo there could never hit. The rows take the date as
                // plain data now, and the shared anchor in `QuotaClockSchedule`
                // makes every card on the page ask for the same instant.
                //
                // Both inputs are resolved *outside* the clock: `visibleBuckets`
                // re-reads the cached quota and `resolvedAccount` scans the
                // account store, and neither answer can change on a tick.
                let buckets = visibleBuckets
                let bucketAccountId = resolvedAccount?.id
                // An account-class failure is this card's state: the error
                // leads, and the last reading stays only as dimmed context.
                let actionError = resolvedActionRequiredError
                let creditQuota = showsResetCreditInventory ? resolvedQuota : nil
                if let actionError {
                    messageRow(text: actionError.userFacingMessage, color: .red)
                }
                PageClock(interval: 30) { tickDate in
                    let reading = environment.quotaReading(
                        accountId: bucketAccountId, needsAction: actionError != nil, now: tickDate
                    )
                    VStack(alignment: .leading, spacing: density.cardSpacing) {
                        bucketContent(buckets, accountId: bucketAccountId, isStale: reading.isStale, now: tickDate)
                        if let creditQuota, creditQuota.providerExtras != nil {
                            creditRows(creditQuota, now: tickDate)
                        }
                    }
                    .quotaReading(reading)
                }
                if let remote = syncedReading {
                    PageClock(interval: 30) { now in
                        Label(DeviceSyncQuotaOverlay.note(remote, devices: environment.deviceSync.devices, now: now),
                              systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: max(9, density.subtitleFontSize - 1)))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(L10n.Settings.DeviceSync.Quota.help)
                    }
                }
                if let quota = creditQuota, quota.resetCredits?.hasAvailable == true {
                    ResetCreditsInventoryRow(credits: quota.resetCredits, buckets: quota.buckets, density: density)
                }
                if let liveError = resolvedLiveError {
                    messageRow(text: L10n.Quota.Update.failed(reason: liveError.userFacingMessage), color: .orange)
                }
            } else if showsResetCreditInventory, let quota = resolvedQuota, quota.apiCredits != nil {
                let actionError = resolvedActionRequiredError
                if let actionError {
                    messageRow(text: actionError.userFacingMessage, color: .red)
                }
                PageClock(interval: 30) { now in
                    VStack(alignment: .leading, spacing: density.cardSpacing) {
                        creditRows(quota, now: now, followsQuota: false)
                    }
                    .quotaReading(environment.quotaReading(
                        accountId: resolvedAccount?.id, needsAction: actionError != nil, now: now
                    ))
                }
                if actionError == nil, let liveError = resolvedLiveError {
                    messageRow(text: L10n.Quota.Update.failed(reason: liveError.userFacingMessage), color: .orange)
                }
            } else if !settingsStore.displayVisibility.showsMainQuota(tool) {
                // The windows are switched off: the credits stand on their own.
                if showsResetCreditInventory, let quota = resolvedQuota {
                    PageClock(interval: 30) { now in
                        VStack(alignment: .leading, spacing: density.cardSpacing) {
                            creditRows(quota, now: now, followsQuota: false)
                        }
                    }
                }
            } else if let liveError = resolvedLiveError {
                messageRow(text: liveError.userFacingMessage, color: .orange)
            } else {
                messageRow(text: emptyMessage, color: .secondary)
            }
            if showsResetCreditInventory, !embedded {
                ProviderConsoleCreditRows(tool: tool, density: density)
            }
        }
        .padding(embedded ? 0 : density.cardPadding)
        .background(
            embedded
                ? AnyView(Color.clear)
                : AnyView(
                    RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                        .fill(.background.tertiary.opacity(0.6))
                )
        )
        .overlay(
            embedded
                ? AnyView(EmptyView())
                : AnyView(
                    RoundedRectangle(cornerRadius: density.cardCornerRadius, style: .continuous)
                        .stroke(.separator.opacity(0.4), lineWidth: 0.5)
                )
        )
    }

    private var resolvedAccount: AccountIdentity? {
        if let accountId {
            return environment.accountStore.accounts.first { $0.id == accountId }
        }
        return environment.account(for: tool)
    }

    private var resolvedQuota: AccountQuota? {
        if let account = resolvedAccount, let cached = environment.displayedQuota(accountID: account.id) {
            return cached
        }
        return accountId == nil ? environment.quota(for: tool) : nil
    }

    private var resolvedLiveError: QuotaError? {
        displayableError(
            resolvedAccount.flatMap { quotaService.lastErrorByAccount[$0.id] },
            with: resolvedQuota,
            account: resolvedAccount
        )
    }

    /// A current account-class failure (`QuotaError.isCredentialState`) while
    /// the card still holds an earlier reading. `QuotaService` already keeps
    /// such errors out of `lastErrorByAccount` for its 30-minute grace after
    /// a success, so one that is here has outlived the grace.
    private var resolvedActionRequiredError: QuotaError? {
        guard !isAwaitingSetup,
              let account = resolvedAccount,
              account.source != .notConfigured,
              let error = quotaService.lastErrorByAccount[account.id],
              error.isCredentialState
        else { return nil }
        return error
    }

    private var isProviderRefreshing: Bool {
        resolvedAccount.map { quotaService.inFlightAccountIds.contains($0.id) } == true
    }

    private var currentFreshnessWarning: QuotaFreshnessLabel.Description? {
        guard showsFreshnessWarning, !isAwaitingSetup else { return nil }
        return resolvedAccount.flatMap { freshnessWarning(for: $0, now: Date()) }
    }

    /// A provider whose card exists before it is set up — the cookie-backed
    /// ones, whose account is always present so Settings can offer the import
    /// — and which has never returned a quota. There is nothing stale and
    /// nothing to re-login to, so the card shows its setup hint instead of a
    /// failed refresh.
    private var isAwaitingSetup: Bool {
        resolvedAccount?.source == .notConfigured && (resolvedQuota?.buckets.isEmpty ?? true)
    }

    private var resolvedPlanBadge: String? {
        settingsStore.settings.planBadgeLabel(
            for: tool,
            quotaPlan: resolvedQuota?.plan,
            accountPlan: resolvedAccount?.plan
        )
    }

    /// A newer reading another device made of this account wins the figures
    /// (`DeviceSyncQuotaOverlay`); the note under the rows names it.
    private var visibleBuckets: [QuotaBucket] {
        DeviceSyncQuotaOverlay.buckets(displayBuckets(from: resolvedQuota), remote: syncedReading)
            .filter { settingsStore.displayVisibility.showsBucket(tool: tool, id: $0.id) }
    }

    private var syncedReading: DeviceSyncQuotaSnapshot? {
        environment.syncedQuota(accountID: resolvedAccount?.id)
    }

    private var subProviderTitle: String {
        tool.quotaSubProviderName()
    }

    private func displayBuckets(from quota: AccountQuota?) -> [QuotaBucket] {
        guard let quota else { return [] }
        return quota.buckets.compactMap { cached in
            guard includedBucketIDs?.contains(cached.id) ?? true else { return nil }
            let bucket = bucketOverride?.id == cached.id ? bucketOverride! : cached
            guard suppressGroupTitles else { return bucket }
            var copy = bucket
            copy.groupTitle = nil
            return copy
        }
    }

    /// Same composition as `QuotaGroupCard.providerFreshnessWarning`; both go
    /// through `QuotaFreshnessLabel` so the overview card and the provider
    /// page cannot describe one account's staleness two different ways.
    private func freshnessWarning(
        for account: AccountIdentity,
        now: Date
    ) -> QuotaFreshnessLabel.Description? {
        QuotaFreshnessLabel.describe(
            lastSuccessAt: quotaService.lastUpdatedByAccount[account.id],
            lastAttemptAt: quotaService.lastAttemptedByAccount[account.id],
            errorMessage: quotaService.lastErrorByAccount[account.id]?.userFacingMessage,
            staleAfter: TimeInterval(settingsStore.settings.quotaStaleAfterSeconds),
            errorRequiresAction: quotaService.lastErrorByAccount[account.id]?.isCredentialState ?? false,
            now: now
        )
    }

    private func creditRows(_ quota: AccountQuota, now: Date, followsQuota: Bool = true) -> some View {
        SubscriptionCreditRows(quota: quota, density: density, now: now, showsFirstSeparator: followsQuota) { credit in
            ProviderBucketRow(tool: tool, credit: credit, mode: settingsStore.displayMode, density: density, now: now)
        }
    }

    private func bucketContent(
        _ buckets: [QuotaBucket],
        accountId: String?,
        isStale: Bool,
        now: Date
    ) -> some View {
        let split = QuotaBucketGroups.split(buckets, title: QuotaGroupLabelLocalizer.display)
        let primary = split.primary
        let extras = split.groups.flatMap(\.buckets)
        return VStack(alignment: .leading, spacing: density.bucketGroupSpacing) {
            if !primary.isEmpty {
                ForEach(primary) { bucket in
                    ProviderBucketRow(
                        tool: tool,
                        accountId: accountId,
                        bucket: bucket,
                        mode: settingsStore.displayMode,
                        density: density,
                        now: now,
                        isStale: isStale
                    )
                }
            }
            if !compact, !extras.isEmpty {
                let groups = split.groups
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    QuotaGroupSection(
                        title: QuotaGroupLabelLocalizer.display(group.title), density: density,
                        showsSeparator: index > 0 || !primary.isEmpty, parentSpacing: density.bucketGroupSpacing
                    ) {
                        ForEach(group.buckets) { bucket in
                            ProviderBucketRow(
                                tool: tool,
                                accountId: accountId,
                                bucket: bucket,
                                mode: settingsStore.displayMode,
                                density: density,
                                now: now,
                                isStale: isStale
                            )
                        }
                    }
                }
            } else if compact, !extras.isEmpty {
                Text(L10n.Quota.perModelLimits(count: extras.count, provider: tool.menuTitle))
                    .font(.system(size: density.resetCountdownFontSize))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var emptyMessage: String {
        if tool.isChatGPTQuotaSource, let account = resolvedAccount, account.source != .notConfigured {
            return L10n.Quota.Group.noUtilization
        }
        return Self.loginHint(for: tool)
    }

    /// What a provider's quota card says when it has nothing to show yet.
    static func loginHint(for tool: ToolType) -> String {
        switch tool {
        case .chatgptChat: return L10n.Error.noAccountFound
        case .codex:  return L10n.Quota.Login.codex
        case .claude: return L10n.Quota.Login.claude
        case .grok: return L10n.Quota.Login.grok
        case .cursor: return L10n.Quota.Login.cursor
        case .muse: return L10n.Quota.Login.muse
        case .museAgent: return L10n.Quota.Login.museAgent
        case .devin: return L10n.Quota.Login.devin
        case .mistralVibe: return L10n.Quota.Login.mistralVibe
        case .alibaba, .alibabaTokenPlan, .gemini, .antigravity, .copilot, .zai, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            // Misc providers route through the Misc page's per-card
            // setup CTA. This empty-message path is only reachable from
            // a primary-provider detail view, but cover misc cases
            // defensively in case a future change reuses the helper.
            return L10n.Quota.Login.misc(provider: tool.menuTitle)
        }
    }

    private func messageRow(text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle").foregroundStyle(color)
            Text(statusText(text))
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(color)
            Spacer()
        }
        .padding(.vertical, 2)
    }

    private func statusText(_ text: String) -> String {
        statusSource.map { "\($0) · \(text)" } ?? text
    }

    private func displayableError(
        _ error: QuotaError?,
        with quota: AccountQuota?,
        account: AccountIdentity? = nil
    ) -> QuotaError? {
        guard let error else { return nil }
        // Never set up: the card's own hint says what to do, and "No account
        // found" on a provider the user has not connected yet reads as a
        // failure rather than the next step.
        if error.isCredentialState,
           account?.source == .notConfigured,
           quota?.buckets.isEmpty ?? true {
            return nil
        }
        // A credential route can disappear temporarily when an account source
        // reloads, even though the last successful quota remains complete and
        // usable until its next reset. Do not turn that transient routing state
        // into a large orange error inside an otherwise healthy quota card.
        // Settings still exposes the live route-health result, while network
        // and response-format failures continue to surface here.
        guard error.isCredentialState,
              let quota,
              !quota.buckets.isEmpty
        else {
            return error
        }
        return nil
    }
}

struct ProviderBucketRow: View {
    let tool: ToolType
    let accountId: String?
    let bucket: QuotaBucket
    let mode: DisplayMode
    let density: Theme.Density
    /// Tick from the enclosing card's single clock. Plain data — this row
    /// starts no timer, however many buckets the card ends up rendering. The
    /// visible cadence is unchanged (30 s, minute-granular countdowns); only
    /// the owner of the clock moved up one level.
    let now: Date
    /// The enclosing card already draws this reading as stale, so the row
    /// does not dim its bar a second time.
    var isStale = false
    /// Set when the row draws a credit with a total rather than a window.
    var credit: CreditQuotaRow?

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var quotaService: QuotaService

    var body: some View {
        content(now: now)
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let percent = bucket.displayPercent(mode, tool: tool)
        let pace = UsagePace.compute(bucket: bucket, now: now, allowsPostResetGrace: true)
        let forecast = credit == nil ? paceForecast(now: now) : credit?.forecast
        let timePaceDisplayed = pace.map { expectedDisplay(for: $0, mode: mode) }
        // Same expired-window treatment as `QuotaGroupCard`: past the reset
        // grace this row is drawing the previous cycle, so it says "reset
        // passed" and drops the live percent colour.
        let caption = credit?.deadline(now: now) ?? QuotaWindowStart.caption(for: bucket, now: now)
        let resetStatus: ResetCountdownFormatter.ResetStatus? = {
            if case .reset(let status) = caption { return status }
            return nil
        }()
        let isExpired = resetStatus?.isExpired ?? false
        let barOpacity = isExpired && !isStale ? 0.45 : 1
        VStack(alignment: .leading, spacing: density.bucketRowSpacing) {
            QuotaRowHeader(
                title: credit?.title ?? QuotaGroupLabelLocalizer.displayComposed(bucket.title),
                caption: caption,
                percent: bucket.hasPercentage ? L10n.Common.percent(value: Int(percent.rounded())) : nil,
                percentStyle: isExpired
                    ? AnyShapeStyle(.secondary)
                    : AnyShapeStyle(Theme.barColor(percent: percent, mode: mode)),
                density: density, wrapsCaption: credit != nil
            )
            let breakdown = bucket.hasPercentage ? bucket.shares.flatMap(QuotaShareBreakdown.init(shares:)) : nil
            bucketBar(
                percent: percent,
                forecast: forecast,
                timePaceDisplayed: timePaceDisplayed,
                productLayer: mode == .remaining
                    ? breakdown.map { QuotaProductTrackLayer(breakdown: $0, usedPercent: bucket.usedPercent) }
                    : nil
            )
            .opacity(barOpacity)
            if let breakdown {
                if mode == .used {
                    QuotaProductStrip(breakdown: breakdown, usedPercent: bucket.usedPercent, barHeight: density.bucketBarHeight)
                        .opacity(barOpacity)
                        .padding(.top, -1)
                }
                QuotaShareLegend(breakdown: breakdown, fontSize: density.resetCountdownFontSize)
            }
            if !bucket.hasPercentage {
                QuotaLearningStatus(bucket: bucket, fontSize: density.resetCountdownFontSize)
            } else if let forecast {
                QuotaForecastRow(
                    forecast: forecast,
                    now: now,
                    fontSize: density.resetCountdownFontSize,
                    displayMode: mode,
                    endsAtExpiry: credit != nil
                )
            } else if let pace {
                UsagePaceRow(pace: pace, now: now, fontSize: density.resetCountdownFontSize)
            }
            QuotaAmountCaption(bucket: bucket, mode: mode, fontSize: density.resetCountdownFontSize)
            if tool == .claude, credit == nil {
                QuotaCreditCaption(accountId: accountId, bucket: bucket, mode: mode, now: now,
                                   fontSize: density.resetCountdownFontSize)
            }
            // The provider page's whole-window estimate, one secondary line,
            // only where the estimate is reliable — the same dictionary read
            // and the same words as the provider card.
            if credit == nil, bucket.hasPercentage,
               let capacity = QuotaCapacityCaption.text(
                   environment: environment,
                   accountId: accountId ?? environment.account(for: tool)?.id,
                   bucket: bucket
               ) {
                Text(capacity.text)
                    .font(.system(size: max(8, density.resetCountdownFontSize - 1)))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.85)
                    .padding(.top, -2)
                    .help(capacity.help)
            }
        }
    }

    @ViewBuilder
    private func bucketBar(
        percent: Double,
        forecast: QuotaPaceForecast?,
        timePaceDisplayed: Double?,
        productLayer: QuotaProductTrackLayer? = nil
    ) -> some View {
        Group {
            if !bucket.hasPercentage {
                QuotaBarShape(percent: 0, mode: mode, height: density.bucketBarHeight, indeterminate: true)
            } else if let forecast {
                ForecastQuotaBar(
                    percent: percent,
                    mode: mode,
                    timePacePercent: timePaceDisplayed,
                    forecastProjection: QuotaForecastBarProjection(
                        projectedUsedLowerPercent: forecast.projectedUsedLowerPercent,
                        projectedUsedUpperPercent: forecast.projectedUsedUpperPercent,
                        projectedUsedMedianPercent: forecast.projectedUsedPercent,
                        displayMode: mode
                    ),
                    forecastColor: QuotaForecastPalette.color(for: forecast.verdict),
                    height: density.bucketBarHeight,
                    productLayer: productLayer
                )
            } else if let timePaceDisplayed {
                PaceMarkerCapsule(
                    usedPercent: percent,
                    expectedPercent: timePaceDisplayed,
                    mode: mode,
                    height: density.bucketBarHeight,
                    productLayer: productLayer
                )
            } else {
                QuotaBarShape(percent: percent, mode: mode, height: density.bucketBarHeight, productLayer: productLayer)
            }
        }
    }

    private func paceForecast(now: Date) -> QuotaPaceForecast? {
        guard let resolvedAccountId = accountId ?? environment.account(for: tool)?.id else { return nil }
        let snapshot = environment.costService.quotaActivitySnapshot(for: tool)
        return quotaService.paceForecast(
            accountId: resolvedAccountId,
            bucket: bucket,
            activityHeatmap: snapshot?.heatmap,
            dailyActivity: snapshot?.dailyHistory ?? [],
            now: now,
            allowsPostResetGrace: true
        )
    }

    private func expectedDisplay(for pace: UsagePace, mode: DisplayMode) -> Double {
        switch mode {
        case .used:      return pace.expectedUsedPercent
        case .remaining: return 100 - pace.expectedUsedPercent
        }
    }
}

extension ProviderBucketRow {
    /// A credit in the same row: its bucket, its name, its own forecast.
    init(tool: ToolType, credit: CreditQuotaRow, mode: DisplayMode, density: Theme.Density, now: Date) {
        self.init(tool: tool, accountId: nil, bucket: credit.bucket, mode: mode, density: density, now: now, credit: credit)
    }
}

private struct HeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private extension View {
    func readHeight(_ onChange: @escaping (CGFloat) -> Void) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(key: HeightPreferenceKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(HeightPreferenceKey.self, perform: onChange)
    }
}

/// Subscribe only to the group calculation flag, outside the popover root.
private struct PopoverHeaderRefresh<Content: View>: View {
    let service: CostUsageService
    let content: (Bool) -> Content
    @State private var refreshing = false

    var body: some View {
        content(refreshing)
            .onReceive(service.$refreshingGroup.removeDuplicates()) { refreshing = $0 }
    }
}

#if DEBUG
/// The Overview's cost card on its own, for `SharedUsageDemo`'s renders.
struct DemoCostCard: View {
    let density: Theme.Density

    var body: some View { OverviewCostSummaryCard(density: density) }
}
#endif
