import SwiftUI
import VibeBarCore

/// Colour family a module belongs to, used by the layout editor's accent
/// stripe. Deliberately coarse: the editor is telling the user "this block is
/// the Claude quota card", not re-drawing the card.
enum PageModuleAccent {
    case provider(ToolType)
    case cost
    case neutral

    var color: Color {
        switch self {
        case let .provider(tool): Theme.providerAccent(for: tool)
        case .cost: Color.accentColor
        case .neutral: Color.secondary
        }
    }
}

/// What a module *is*, as a payload-free tag.
///
/// The tag is the contract between the two halves of the registry: the catalog
/// decides which modules a page has (and what they are called, where they
/// default to, what colour they wear), and the page's own `content(for:)`
/// switch turns each tag back into the real card using data it already
/// computed. Keeping the payloads out means the Settings editor can enumerate
/// a page's modules without building — or even being able to build — its
/// views.
enum PageModuleKind: Hashable {
    // Overview
    /// The cost + token headline grid. A module like any other since the
    /// summary band stopped being hard-coded above the waterfall.
    case overviewCostSummary
    case overviewStatusSummary
    case overviewQuota(ToolType)
    case overviewQuotaPart(OverviewQuotaPartition)
    case overviewQuotaHistoryAll
    case overviewCostAll
    case overviewCost(ToolType)
    case overviewUsageMix
    case overviewUpcomingResets
    /// Every weekly-and-longer quota's reset history side by side — where
    /// quota is being wasted, across providers.
    case overviewResetHistoryCompare
    case overviewModelRanking
    case overviewYearHeatmap
    case overviewActivityHeatmap
    // Provider detail
    /// Carries `QuotaGroupModule.id` so the page can find the live group again.
    case quotaGroup(String)
    case serviceStatus
    /// The same comparison scoped to this page's provider family.
    case resetHistoryCompare
    case costHeader
    case costHistory
    case modelRanking
    case yearHeatmap
    case activityHeatmap
    case costEmpty
}

/// One module a page can render, described well enough for the layout editor
/// to draw and arrange it without touching the card itself.
struct PageModuleDescriptor: Identifiable {
    let id: PageLayoutModuleID
    let kind: PageModuleKind
    let displayName: String
    /// Column this module occupies in the page's built-in arrangement. Used to
    /// build the default config, which is also where the resolver drops a
    /// module the saved layout has never seen.
    let defaultColumn: Int
    let accent: PageModuleAccent
    /// Phase the Overview's auto-balancing waterfall places this card in.
    /// Ignored on provider pages, which have no auto mode.
    let masonryPhase: OverviewMasonryPhase
    /// Stand-in height for the editor before this card has ever been rendered.
    let fallbackHeight: Double
}

/// The single registry of page modules.
///
/// Both halves of the feature read this: the popover pages render exactly the
/// descriptors it returns, and the Settings layout editor arranges exactly the
/// same list. There is no second, hand-maintained table of "modules the editor
/// knows about" to drift out of step.
enum PageModuleCatalog {
    // MARK: - Fallback heights

    private enum FallbackHeight {
        static let quota: Double = 260
        static let quotaHistory: Double = 300
        /// One row per weekly-and-longer quota plus header, legend and axis.
        /// The Overview's copy carries every provider's lanes, a provider
        /// page's carries two to four — stand-ins until the first measurement
        /// replaces them.
        static let resetCompareAll: Double = 460
        static let resetCompareProvider: Double = 220
        static let cost: Double = 320
        static let analytics: Double = 200
        static let usageMix: Double = 300
        static let status: Double = 150
        static let placeholder: Double = 90
        /// The summary cards are pinned to `Theme.Density.overviewSummaryHeight`
        /// (148 / 178 / 210), so this stand-in only has to be the right order of
        /// magnitude until the first measurement replaces it.
        static let summary: Double = 150
    }

    // MARK: - Pages

    /// Layout-editable pages, in the order the popover's tab strip shows them.
    /// Driven by the same `OverviewPage` enumeration the tab strip uses, so a
    /// provider hidden from the popover disappears from the editor too.
    static func editablePages(settings: AppSettings) -> [(page: PageLayoutPageID, title: String)] {
        // `remoteConfigured` cannot change this list: Remote machines has no
        // `layoutPageID`, so the `compactMap` drops it either way. Passing
        // false keeps the editor from depending on a service it never reads.
        OverviewPage.visiblePages(settings: settings, visibility: DisplayVisibility(settings: settings), hasDevices: false).compactMap { page in
            guard let id = page.layoutPageID else { return nil }
            return (id, page.label)
        }
    }

    // MARK: - Descriptors

    @MainActor
    static func descriptors(
        for page: PageLayoutPageID,
        environment: AppEnvironment,
        settings: AppSettings
    ) -> [PageModuleDescriptor] {
        if page.isOverview {
            return overviewDescriptors(environment: environment, settings: settings)
        }
        guard let tool = page.detailTool else { return [] }
        return detailDescriptors(tool: tool, environment: environment, settings: settings)
    }

    @MainActor
    private static func overviewDescriptors(
        environment: AppEnvironment,
        settings: AppSettings
    ) -> [PageModuleDescriptor] {
        var result: [PageModuleDescriptor] = []
        // Order below is the order `OverviewWaterfall` hands the cards to
        // `ColumnMasonryLayout`. The planner's quota/cost pairing depends on
        // it, so the two must not diverge.
        //
        // The two summary cards come first and carry the `.summary` phase, which
        // is what puts them side by side in the top row in `auto` and in their
        // own band in `compact`. They used to be a hard-coded header row above
        // the waterfall, which is why they were the two cards on the Overview
        // the user could not move.
        result.append(
            PageModuleDescriptor(
                id: .custom("overview-summary-cost"),
                kind: .overviewCostSummary,
                displayName: "Cost Summary",
                defaultColumn: 0,
                accent: .cost,
                masonryPhase: .summary,
                fallbackHeight: FallbackHeight.summary
            )
        )
        result.append(
            PageModuleDescriptor(
                id: .custom("overview-summary-status"),
                kind: .overviewStatusSummary,
                displayName: "Status Summary",
                defaultColumn: 1,
                accent: .neutral,
                masonryPhase: .summary,
                fallbackHeight: FallbackHeight.summary
            )
        )
        // The history band, in reading order: when quota comes back, how it has
        // been trending, and how much of the last cycles expired unused.
        //
        // These are quota *answers*, but they are not the quota cards. Carrying
        // `.quota` put all three in the band a reader scans for "how much is
        // left", which grew that band to seven cards; `.history` is that band's
        // own segment, immediately below it.
        result.append(
            PageModuleDescriptor(
                id: .custom("overview-upcoming-resets"),
                kind: .overviewUpcomingResets,
                displayName: "Upcoming Resets",
                defaultColumn: 1,
                accent: .neutral,
                masonryPhase: .history,
                fallbackHeight: FallbackHeight.status
            )
        )
        result.append(
            PageModuleDescriptor(
                id: .quotaHistoryAll,
                kind: .overviewQuotaHistoryAll,
                displayName: "All Providers Quota History",
                defaultColumn: 0,
                accent: .neutral,
                masonryPhase: .history,
                fallbackHeight: FallbackHeight.quotaHistory
            )
        )
        // The retrospective half of the horizon's question: Upcoming Resets
        // says when quota comes back, this says how much of the last one
        // expired unused.
        result.append(
            PageModuleDescriptor(
                id: .custom("overview-reset-history-compare"),
                kind: .overviewResetHistoryCompare,
                displayName: "Reset History Compare",
                defaultColumn: 1,
                accent: .neutral,
                masonryPhase: .history,
                fallbackHeight: FallbackHeight.resetCompareAll
            )
        )
        let visibility = environment.settingsStore.displayVisibility
        let issue = overviewCostIssue(environment: environment, settings: settings)
        // The cards keep their places while the group's totals are read.
        let hasCostData = (issue == nil || issue == .reading) && self.hasCostData(environment: environment, settings: settings)
        if hasCostData {
            // The composition explorer opens the cost band rather than the
            // quota one: it measures what was spent, which is the question the
            // cards under it answer per provider.
            result.append(
                PageModuleDescriptor(
                    id: .custom("overview-usage-mix"),
                    kind: .overviewUsageMix,
                    displayName: "Usage Mix",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .cost,
                    fallbackHeight: FallbackHeight.usageMix
                )
            )
        }
        if settings.overviewQuotaGranularity == .company {
            for tool in settings.visibleCoreProviderList where visibility.showsQuotaCard(tool) {
                let title = tool == .codex ? ToolType.chatGPTQuotaTitle : "\(tool.vendorName) Quota"
                result.append(
                    PageModuleDescriptor(
                        id: .custom("overview-quota:\(tool.rawValue)"),
                        kind: .overviewQuota(tool),
                        displayName: title,
                        defaultColumn: 0,
                        accent: .provider(tool),
                        masonryPhase: .quota,
                        fallbackHeight: FallbackHeight.quota
                    )
                )
            }
        } else {
            for part in overviewQuotaPartitions(environment: environment, settings: settings) {
                result.append(PageModuleDescriptor(
                    id: .custom(part.id), kind: .overviewQuotaPart(part),
                    displayName: [part.tool.isChatGPTQuotaSource ? nil : part.tool.vendorName, part.displayTitle, part.groupTitle]
                        .compactMap { $0 }.joined(separator: " · "),
                    defaultColumn: 0, accent: .provider(part.tool), masonryPhase: .quota,
                    fallbackHeight: FallbackHeight.quota
                ))
            }
        }
        if hasCostData || issue != nil {
            result.append(
                PageModuleDescriptor(
                    id: .costAll,
                    kind: .overviewCostAll,
                    displayName: "All Providers Cost History",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .cost,
                    fallbackHeight: FallbackHeight.cost
                )
            )
        }
        for tool in overviewCostProviders(settings: settings, visibility: visibility) {
            result.append(
                PageModuleDescriptor(
                    id: .cost(tool: tool),
                    kind: .overviewCost(tool),
                    displayName: "\(tool.vendorName) Cost",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .cost,
                    fallbackHeight: FallbackHeight.cost
                )
            )
        }
        if ToolType.googleAIPair.contains(where: visibility.showsUsage) {
            result.append(
                PageModuleDescriptor(
                    id: .cost(tool: .gemini),
                    kind: .overviewCost(.gemini),
                    displayName: "Google AI Cost",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .cost,
                    fallbackHeight: FallbackHeight.cost
                )
            )
        }
        if hasCostData {
            result.append(
                PageModuleDescriptor(
                    id: .custom("model-breakdown:all"),
                    kind: .overviewModelRanking,
                    displayName: "Model Ranking",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .auxiliary,
                    fallbackHeight: FallbackHeight.analytics
                )
            )
            result.append(
                PageModuleDescriptor(
                    id: .custom("heatmap-year:all"),
                    kind: .overviewYearHeatmap,
                    displayName: "Contribution Heatmap",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .auxiliary,
                    fallbackHeight: FallbackHeight.analytics
                )
            )
            result.append(
                PageModuleDescriptor(
                    id: .custom("heatmap-activity:all"),
                    kind: .overviewActivityHeatmap,
                    displayName: "Activity Heatmap",
                    defaultColumn: 1,
                    accent: .cost,
                    masonryPhase: .auxiliary,
                    fallbackHeight: FallbackHeight.analytics
                )
            )
        }
        return result
    }

    @MainActor
    static func overviewQuotaPartitions(environment: AppEnvironment, settings: AppSettings) -> [OverviewQuotaPartition] {
        let visibility = environment.settingsStore.displayVisibility
        // The X Subscription: Grok's and Cursor's quotas read one pool, drawn
        // once under the bundle's name; Cursor adds no card of its own.
        let sharedPool = SharedPoolSummary.resolve(environment: environment)
        let unified = environment.isXSubscriptionUnified
        return settings.visibleCoreProviderList.flatMap { company in
            company.coreProviderMembers.flatMap { member -> [OverviewQuotaPartition] in
                // With no window of its own left, a source still gets its one
                // card when its credits are on.
                guard visibility.showsQuota(member)
                    || (member == company && DisplayItemCatalog.sources(of: company).contains {
                        !$0.coversBuckets && visibility.shows($0.id)
                    }) else { return [] }
                if sharedPool != nil, member == .grok {
                    return [OverviewQuotaPartition.sharedPool(granularity: settings.overviewQuotaGranularity)]
                }
                if sharedPool != nil || unified, member == .cursor { return [] }
                if RetiredQuotaProviders.contains(member) { return [] }
                if member == .cursor,
                   !(environment.account(for: .cursor).map { $0.source != .notConfigured } ?? false),
                   environment.quota(for: .cursor) == nil { return [] }
                // Muse keeps an account while signed out so its Settings
                // controls have something to refresh; like Cursor it earns no
                // Overview row until a session is saved or quota came back.
                if member == .museAgent,
                   !(environment.account(for: .museAgent).map { $0.source != .notConfigured } ?? false),
                   environment.quota(for: .museAgent)?.buckets.isEmpty ?? true { return [] }
                let accounts = member == .gemini
                    ? environment.accountStore.accounts(for: .gemini).sorted { $0.id < $1.id }
                    : (environment.account(for: member).map { [$0] } ?? [])
                let buckets = accounts.isEmpty ? (environment.quota(for: member)?.buckets ?? [])
                    : accounts.flatMap { environment.displayedQuota(accountID: $0.id)?.buckets ?? [] }
                return OverviewQuotaPartition.partitions(tool: member, buckets: buckets,
                    granularity: settings.overviewQuotaGranularity)
            }
        }
    }

    @MainActor
    private static func detailDescriptors(
        tool: ToolType,
        environment: AppEnvironment,
        settings: AppSettings
    ) -> [PageModuleDescriptor] {
        var result: [PageModuleDescriptor] = []
        // Left column: one card per quota group. Service status used to end it;
        // it now closes the wide column instead — the narrow one is the quota
        // column, and status was the shortest card on the page holding up the
        // tallest. See `AGENTS.md` § 11.
        for module in quotaGroupModules(tool: tool, environment: environment) {
            result.append(
                PageModuleDescriptor(
                    // `QuotaGroupModule.id` is byte-identical to
                    // `PageLayoutModuleID.quotaGroup(tool:groupKey:)` except
                    // for the `#2` suffix it adds when one heading legitimately
                    // appears twice. Using it verbatim keeps those two cards
                    // distinct instead of letting the config dedupe swallow one.
                    id: PageLayoutModuleID(rawValue: module.id),
                    kind: .quotaGroup(module.id),
                    displayName: quotaGroupDisplayName(module),
                    defaultColumn: 0,
                    accent: .provider(module.tool),
                    masonryPhase: .quota,
                    fallbackHeight: FallbackHeight.quota
                )
            )
        }

        // Right column: cost, the analytics derived from it, the reset-history
        // table, and service status last.
        //
        // Order here *is* the rendered order — `PageLayoutSegments` puts a
        // provider page's modules in one segment, so `masonryPhase` never
        // reorders them and the appends below are the layout.
        let costTitle = tool.vendorName
        let showsQuotaWindows = tool.coreProviderMembers.contains(
            where: environment.settingsStore.displayVisibility.showsQuota
        )
        let resetHistory = PageModuleDescriptor(
            id: .custom("reset-history-compare:\(tool.rawValue)"),
            kind: .resetHistoryCompare,
            displayName: "Reset History Compare",
            defaultColumn: 1,
            accent: .provider(tool),
            masonryPhase: .auxiliary,
            fallbackHeight: FallbackHeight.resetCompareProvider
        )
        let serviceStatus = PageModuleDescriptor(
            id: .status,
            kind: .serviceStatus,
            displayName: "Service Status",
            defaultColumn: 1,
            accent: .neutral,
            masonryPhase: .auxiliary,
            fallbackHeight: FallbackHeight.status
        )
        guard let snapshot = detailCostSnapshot(tool: tool, environment: environment),
              snapshot.jsonlFilesFound > 0
        else {
            // Usage that is switched off is not usage that was not found.
            let usageTools = tool == .gemini ? ToolType.googleAIPair : [tool]
            if usageTools.contains(where: environment.settingsStore.displayVisibility.showsUsage) {
                result.append(
                    PageModuleDescriptor(
                        id: .custom("cost-empty:\(tool.rawValue)"),
                        kind: .costEmpty,
                        displayName: "\(costTitle) Cost — no data",
                        defaultColumn: 1,
                        accent: .cost,
                        masonryPhase: .cost,
                        fallbackHeight: FallbackHeight.placeholder
                    )
                )
            }
            // Neither card depends on cost data, so both still close the page.
            if showsQuotaWindows { result.append(resetHistory) }
            result.append(serviceStatus)
            return result
        }
        result.append(
            PageModuleDescriptor(
                id: .cost(tool: tool),
                kind: .costHeader,
                displayName: "\(costTitle) Cost",
                defaultColumn: 1,
                accent: .cost,
                masonryPhase: .cost,
                fallbackHeight: FallbackHeight.cost
            )
        )
        result.append(
            PageModuleDescriptor(
                id: .custom("cost-history:\(tool.rawValue)"),
                kind: .costHistory,
                displayName: "\(costTitle) Cost History",
                defaultColumn: 1,
                accent: .cost,
                masonryPhase: .cost,
                fallbackHeight: FallbackHeight.cost
            )
        )
        result.append(
            PageModuleDescriptor(
                id: .modelBreakdown(tool: tool),
                kind: .modelRanking,
                displayName: "Model Ranking",
                defaultColumn: 1,
                accent: .cost,
                masonryPhase: .auxiliary,
                fallbackHeight: FallbackHeight.analytics
            )
        )
        // After the ranking, not above the cost cards: the page's headline is
        // what this provider costs, and the reset table is the retrospective
        // under it.
        if showsQuotaWindows { result.append(resetHistory) }
        result.append(
            PageModuleDescriptor(
                id: .custom("heatmap-year:\(tool.rawValue)"),
                kind: .yearHeatmap,
                displayName: "Contribution Heatmap",
                defaultColumn: 1,
                accent: .cost,
                masonryPhase: .auxiliary,
                fallbackHeight: FallbackHeight.analytics
            )
        )
        result.append(
            PageModuleDescriptor(
                id: .custom("heatmap-activity:\(tool.rawValue)"),
                kind: .activityHeatmap,
                displayName: "Activity Heatmap",
                defaultColumn: 1,
                accent: .cost,
                masonryPhase: .auxiliary,
                fallbackHeight: FallbackHeight.analytics
            )
        )
        result.append(serviceStatus)
        return result
    }

    private static func quotaGroupDisplayName(_ module: QuotaGroupModule) -> String {
        let scope = module.title ?? "All Models"
        if module.pageTool == .codex {
            return module.rows.isEmpty ? ToolType.chatGPTQuotaTitle : "\(ToolType.chatGPTQuotaTitle) · \(scope)"
        }
        // A linked SubProvider's groups (AntiGravity under Google AI) say whose they
        // are; the page tool's own groups do not need repeating.
        guard module.tool != module.pageTool else { return scope }
        return "\(module.tool.toolName) · \(scope)"
    }

    // MARK: - Shared page data

    /// The quota-group cards a provider page draws, including the signed-out
    /// placeholder. Shared by the pages and by the editor so a group that
    /// appears mid-session (a bucket arriving after a refresh) shows up in both
    /// at the same moment.
    @MainActor
    static func quotaGroupModules(
        tool: ToolType,
        environment: AppEnvironment
    ) -> [QuotaGroupModule] {
        let visibility = environment.settingsStore.displayVisibility
        guard visibility.showsQuotaCard(tool) else { return [] }
        let buckets: [QuotaBucket]
        let accountId: String?
        var additional: [FillTimelineSeries] = []
        if tool == .gemini {
            // Sort order alone picked the alphabetically-first Gemini account
            // even when it had never returned a bucket, so a second account
            // holding the only real snapshot rendered as an empty card. Prefer
            // whichever account actually has data; fall back to the same
            // deterministic order when none does.
            let geminiAccounts = environment.accountStore
                .accounts(for: .gemini)
                .sorted { $0.id < $1.id }
            let geminiAccount = geminiAccounts.first { account in
                environment.displayedQuota(accountID: account.id)?.buckets.isEmpty == false
            } ?? geminiAccounts.first
            accountId = geminiAccount?.id
            buckets = geminiAccount.flatMap {
                environment.displayedQuota(accountID: $0.id)?.buckets
            } ?? []
            if let antigravity = environment.account(for: .antigravity) {
                additional = (environment.displayedQuota(accountID: antigravity.id)?.buckets ?? [])
                    .map { FillTimelineSeries(tool: .antigravity, accountId: antigravity.id, bucket: $0) }
            }
        } else if tool == .codex {
            accountId = environment.account(for: .codex)?.id
            buckets = environment.quota(for: .codex)?.buckets ?? []
        } else if tool == .muse {
            // Muse, Meta AI's second SubProvider, stacks under Muse Code.
            // A Muse nobody set up adds no card to the page.
            accountId = environment.account(for: .muse)?.id
            buckets = environment.quota(for: .muse)?.buckets ?? []
            if let agent = environment.account(for: .museAgent) {
                additional = (environment.displayedQuota(accountID: agent.id)?.buckets ?? [])
                    .map { FillTimelineSeries(tool: .museAgent, accountId: agent.id, bucket: $0) }
            }
        } else if tool == .grok {
            accountId = environment.account(for: .grok)?.id
            if let sharedPool = SharedPoolSummary.resolve(environment: environment) {
                // One pool, one card, under the bundle's name; the members
                // are drawn beneath it rather than as Cursor's own series.
                let modules = QuotaGroupModuleBuilder.modules(
                    pageTool: tool,
                    buckets: [sharedPool.bucket],
                    primaryAccountId: accountId,
                    additionalQuotaSeries: [],
                    sharedPool: sharedPool
                )
                guard modules.isEmpty else { return modules }
                return [QuotaGroupModuleBuilder.placeholderModule(pageTool: tool, accountId: accountId)]
            }
            buckets = environment.quota(for: .grok)?.buckets ?? []
            if !environment.isXSubscriptionUnified, let cursor = environment.account(for: .cursor) {
                additional = (environment.displayedQuota(accountID: cursor.id)?.buckets ?? [])
                    .map { FillTimelineSeries(tool: .cursor, accountId: cursor.id, bucket: $0) }
            }
        } else {
            accountId = environment.account(for: tool)?.id
            buckets = environment.quota(for: tool)?.buckets ?? []
        }
        // A newer reading another device made of the same account wins the
        // card's figures; the card says where they came from. The overlay may
        // bring a bucket back, so what is hidden is taken out again.
        let modules = QuotaGroupModuleBuilder.modules(
            pageTool: tool,
            buckets: DeviceSyncQuotaOverlay.buckets(buckets, remote: environment.syncedQuota(accountID: accountId))
                .filter { visibility.showsBucket(tool: tool, id: $0.id) },
            primaryAccountId: accountId,
            additionalQuotaSeries: additional
        )
        guard modules.isEmpty else { return modules }
        // The card waits on a source that is on, never on one that is off.
        let awaited = tool.coreProviderMembers.first(where: visibility.showsQuota) ?? tool
        return [QuotaGroupModuleBuilder.placeholderModule(
            pageTool: tool, tool: awaited, accountId: environment.account(for: awaited)?.id ?? accountId,
            namesProduct: visibility.namesProduct(awaited)
        )]
    }

    /// Tools whose refresh button the provider-header quota card pumps.
    static func quotaRefreshTools(for tool: ToolType) -> [ToolType] {
        return quotaHistoryTools(for: tool)
    }

    /// History keeps past observations even when a source is turned off.
    static func quotaHistoryTools(for tool: ToolType) -> [ToolType] {
        switch tool {
        case .codex: [.codex]
        case .muse: ToolType.muse.coreProviderMembers
        case .gemini: ToolType.googleAIPair
        case .grok: ToolType.grokFamily
        default: [tool]
        }
    }

    @MainActor
    static func costIssue(_ tool: ToolType, environment: AppEnvironment) -> UsageHistoryIssue? {
        let visible = environment.settingsStore.displayVisibility
        let tools: [ToolType] = switch tool {
        case .gemini: ToolType.googleAIPair.filter(visible.showsUsage)
        case .grok: visible.showsUsage(tool) ? ToolType.grokFamily : []
        default: visible.showsUsage(tool) ? [tool] : []
        }
        return environment.costService.historyIssue(for: tools)
    }

    /// Cost snapshot behind a provider page. Gemini's page shows the combined
    /// Gemini + AntiGravity total under one "Gemini" label.
    @MainActor
    static func detailCostSnapshot(
        tool: ToolType,
        environment: AppEnvironment
    ) -> CostSnapshot? {
        guard costIssue(tool, environment: environment) == nil else { return nil }
        switch tool {
        case .gemini:
            return googleAICostSnapshot(environment: environment)
        case .grok:
            return grokCostSnapshot(environment: environment)
        default:
            guard environment.settingsStore.displayVisibility.showsUsage(tool) else { return nil }
            return environment.costService.snapshot(for: tool)
        }
    }

    /// Combined Gemini + AntiGravity cost, surfaced as the single "Gemini"
    /// (Google AI) platform.
    ///
    /// Routed through the service's memo rather than combining here: combining
    /// re-rebases both providers and re-buckets ~720 hourly keys, and this is
    /// asked for from the module catalog, the Overview's Gemini card, and the
    /// Gemini page — all within one render pass.
    @MainActor
    static func googleAICostSnapshot(environment: AppEnvironment) -> CostSnapshot {
        environment.costService.combinedSnapshot(
            of: ToolType.googleAIPair.filter(environment.settingsStore.displayVisibility.showsUsage),
            labelledAs: .antigravity
        )
    }

    /// Combined Grok CLI sessions + Cursor dashboard events.
    @MainActor
    static func grokCostSnapshot(environment: AppEnvironment) -> CostSnapshot {
        environment.costService.combinedSnapshot(
            of: ToolType.grokFamily,
            labelledAs: .grok
        )
    }

    /// Cost providers rendered as their own per-provider card on the Overview.
    /// Google AI is rendered separately (combined Gemini + AntiGravity), so it
    /// is not listed here.
    static func overviewCostProviders(settings: AppSettings, visibility: DisplayVisibility) -> [ToolType] {
        settings.visibleCoreProviderList.filter(visibility.showsUsage).filter { tool in
            tool == .codex || tool == .claude || tool == .grok || tool == .muse
                || tool == .devin || tool == .mistralVibe
        }
    }

    /// Every cross-provider rollup the Overview's "all providers" cards need,
    /// as one memoized value: the per-provider snapshots, the combined daily
    /// history, heatmap, model ranking and combined snapshot.
    ///
    /// One call per render pass, and the answer is cached in
    /// `CostUsageService` until the next cost refresh or the next local day.
    /// The Overview used to derive these four separate times per `body` — once
    /// inside the module catalog, once for the context, once for the
    /// all-providers cost card and once for the Gemini card — each of which
    /// re-rebased every provider's whole daily history.
    @MainActor
    static func overviewRollup(
        environment: AppEnvironment,
        settings: AppSettings
    ) -> CostRollup {
        var groups: [CostSnapshotGroup] = []
        let visibility = environment.settingsStore.displayVisibility
        let googleTools = ToolType.googleAIPair.filter(visibility.showsUsage)
        if !googleTools.isEmpty {
            groups.append(CostSnapshotGroup(label: .antigravity, tools: googleTools))
        }
        if visibility.showsUsage(.grok) {
            groups.append(CostSnapshotGroup(label: .grok, tools: ToolType.grokFamily))
        }
        return environment.costService.rollup(
            individualTools: overviewCostProviders(settings: settings, visibility: visibility).filter { $0 != .grok },
            groups: groups,
            labelledAs: .codex
        )
    }

    @MainActor
    static func overviewCostIssue(environment: AppEnvironment, settings: AppSettings) -> UsageHistoryIssue? {
        let visibility = environment.settingsStore.displayVisibility
        var tools = overviewCostProviders(settings: settings, visibility: visibility)
        tools.append(contentsOf: ToolType.googleAIPair.filter(visibility.showsUsage))
        if visibility.showsUsage(.grok) { tools.append(contentsOf: ToolType.grokFamily) }
        return environment.costService.historyIssue(for: tools)
    }

    /// Whether the Overview has any cost data at all.
    ///
    /// Answered from raw file counts, never from a rollup: `jsonlFilesFound`
    /// survives rebasing and combining untouched, so the question that decides
    /// whether the cost and analytics modules exist costs a handful of
    /// dictionary lookups instead of a full cross-provider combine.
    @MainActor
    static func hasCostData(environment: AppEnvironment, settings: AppSettings) -> Bool {
        let visibility = environment.settingsStore.displayVisibility
        var tools = overviewCostProviders(settings: settings, visibility: visibility)
        tools.append(contentsOf: ToolType.googleAIPair.filter(visibility.showsUsage))
        if visibility.showsUsage(.grok) {
            tools.append(.cursor)
        }
        return environment.costService.hasJSONLFiles(in: tools)
    }

    // MARK: - Default configuration

    /// The page's built-in arrangement, i.e. what a user who never opens the
    /// editor sees.
    ///
    /// Provider pages have a hand-coded split, so their default is simply the
    /// descriptors' own `defaultColumn`, re-ordered to obey the segmentation.
    /// The Overview has no hand-coded split — it auto-balances — so its default
    /// is what the balancer would produce from the last measured heights,
    /// computed with the same Core planner the live waterfall uses, and handed
    /// the same segments. That keeps the editor's "before you touched it"
    /// picture honest instead of showing an arrangement the popover never had.
    ///
    /// - Parameter segments: the page's resolved segmentation. Empty falls back
    ///   to "no grouping", which on the Overview means the planner's own phase
    ///   grouping.
    static func defaultConfig(
        for page: PageLayoutPageID,
        descriptors: [PageModuleDescriptor],
        measuredHeights: [PageLayoutModuleID: Double],
        spacing: Double,
        segments: [[PageLayoutModuleID]] = []
    ) -> PageLayoutConfig {
        guard page.isOverview else {
            var columns = [[PageLayoutModuleID]](repeating: [], count: PageLayoutConfig.columnCount)
            for descriptor in descriptors {
                let column = min(max(0, descriptor.defaultColumn), PageLayoutConfig.columnCount - 1)
                columns[column].append(descriptor.id)
            }
            return PageLayoutConfig(
                ratio: defaultRatio(for: page),
                // A provider page's built-in split decides the column; the
                // segmentation decides the order down it. Catalog order survives
                // inside a segment because the sort is stable.
                columns: PageLayoutSegments.sortedColumns(columns, segments: segments)
            )
        }

        let items = descriptors.map { descriptor in
            OverviewMasonryPlanner.Item(
                id: descriptor.id.rawValue,
                height: measuredHeights[descriptor.id] ?? descriptor.fallbackHeight,
                phase: descriptor.masonryPhase.corePhase
            )
        }
        let plan = OverviewMasonryPlanner.plan(
            items: items,
            groups: segments.map { $0.map(\.rawValue) },
            columns: 2,
            spacing: spacing
        )
        var columns = [[(module: PageLayoutModuleID, y: Double)]](
            repeating: [],
            count: PageLayoutConfig.columnCount
        )
        for descriptor in descriptors {
            guard let position = plan.positions[descriptor.id.rawValue] else {
                columns[0].append((descriptor.id, .greatestFiniteMagnitude))
                continue
            }
            let column = min(max(0, position.column), PageLayoutConfig.columnCount - 1)
            columns[column].append((descriptor.id, position.y))
        }
        return PageLayoutConfig(
            ratio: defaultRatio(for: page),
            columns: columns.map { column in
                column.sorted { $0.y < $1.y }.map(\.module)
            }
        )
    }

    /// Width split a page falls back to. Provider pages are narrow-left by
    /// design; the Overview balances two equal columns.
    static func defaultRatio(for page: PageLayoutPageID) -> PageColumnRatio {
        page.isOverview ? .equal : .narrowWide
    }

    // MARK: - Default segmentation

    /// The groups every mode arranges within when the user has not chosen a
    /// segmentation of their own.
    ///
    /// Derived from the modules' `masonryPhase`, so the grouping the Overview
    /// reads in is the grouping every mode respects — this is the whole reason a
    /// packed Overview no longer slots a heatmap between two quota cards, and
    /// the reason handing these to `auto` changes nothing about an Overview
    /// nobody has re-grouped: the planner's phase grouping *is* this. The policy
    /// itself is `PageLayoutSegments.defaultSegments`; this is the adapter from
    /// the catalog's descriptors to it.
    static func defaultSegments(
        for page: PageLayoutPageID,
        descriptors: [PageModuleDescriptor]
    ) -> [[PageLayoutModuleID]] {
        PageLayoutSegments.defaultSegments(
            modules: descriptors.map {
                PageLayoutSegments.Module(id: $0.id, phase: $0.masonryPhase.corePhase)
            },
            page: page
        )
    }
}
