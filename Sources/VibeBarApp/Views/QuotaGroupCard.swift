import SwiftUI
import VibeBarCore

/// One quota group, resolved into everything its card needs to draw itself.
///
/// A "group" is exactly what `QuotaBucketGrouping` already means by one: a
/// contiguous run of rows sharing a heading, including the unnamed run (Claude's
/// 5 Hours + Weekly — "all models") that prints no heading. Splitting the old
/// single Subscription Utilization card into one card per group is a layout
/// change only; the grouping itself still comes from `QuotaBucketGrouping`, so a
/// heading, a card boundary and a history chart can never disagree.
struct QuotaGroupModule: Identifiable {
    /// One live quota row inside the group.
    struct Row: Identifiable {
        let id: String
        /// The tool this bucket actually came from — differs from the module's
        /// page tool only for linked SubProviders (AntiGravity on Google AI).
        let tool: ToolType
        let accountId: String?
        let bucket: QuotaBucket
        /// Set when the row is a credit with a total rather than a window.
        var credit: CreditQuotaRow?
    }

    /// Layout-engine identity: `"quota-group:<tool>:<groupKey>"`. Stable across
    /// launches and across re-logins — see `QuotaBucketGrouping.moduleID`.
    let id: String
    /// The group's slug on its own, so the layout engine can rebuild this
    /// module's identity through `PageLayoutModuleID.quotaGroup(tool:groupKey:)`
    /// and land on the same string `id` already holds.
    let groupKey: String
    /// The provider page the card is drawn on.
    let pageTool: ToolType
    /// The tool the group's buckets came from.
    let tool: ToolType
    let accountId: String?
    /// The group's heading, `nil` for the unnamed run.
    let title: String?
    /// Whether the quota/model group heading is distinct from its SubProvider
    /// heading. Grok Bot is itself a SubProvider, not a model group.
    let showsGroupTitle: Bool
    /// Account-scoped identity of the group's history chart. Unchanged from the
    /// pre-split card so an existing chart keeps its state.
    let chartKey: String
    let rows: [Row]
    /// Set on the first card of a SubProvider run when it has a heading of
    /// its own. ChatGPT has one product heading for its two sources.
    let linkedSectionTitle: String?
    /// Metadata such as freshness and reset credits belongs to the source
    /// account, even when the source does not have a SubProvider heading.
    let showsSourceMetadata: Bool
    let linkedSectionIconTool: ToolType?
    /// The bucket the linked section starts at, so its header can wear the
    /// SubProvider's own mark where it has one — Grok Bot rides Cursor's
    /// account, and only the bucket says so.
    var linkedSectionBucketID: String?
    /// A mark the linked section wears instead of a tool's: The X
    /// Subscription's, on the pool card.
    var linkedSectionIconMark: BrandMark?
    /// The X Subscription's pool, when this card is it: its members are
    /// drawn under the rows.
    var sharedPool: SharedPoolSummary?
    /// Set on the first card of the page. It inherits the provider header —
    /// brand icon, product name, plan badge, refresh button — that the single
    /// pre-split card carried at the top.
    let showsProviderHeader: Bool

    /// Every bucket in the group, in provider order. This is what the group's
    /// history chart plots.
    var groupBuckets: [QuotaBucket] { rows.map(\.bucket) }
}

/// Resolves a provider page's quota buckets into the per-group card modules the
/// page renders, preserving the pre-split card's ordering exactly: primary
/// buckets first in provider order, then any linked SubProvider's, split wherever
/// `QuotaBucketGrouping.key` changes.
enum QuotaGroupModuleBuilder {
    private struct RawBucket {
        let id: String
        let tool: ToolType
        let accountId: String?
        let bucket: QuotaBucket
    }

    /// - Parameters:
    ///   - pageTool: the provider page being rendered.
    ///   - buckets: the page tool's own live quotas.
    ///   - primaryAccountId: account behind `buckets`, `nil` when signed out.
    ///   - additionalQuotaSeries: linked SubProviders stacked under the page
    ///     tool (AntiGravity on Google AI).
    static func modules(
        pageTool: ToolType,
        buckets: [QuotaBucket],
        primaryAccountId: String?,
        additionalQuotaSeries: [FillTimelineSeries],
        sharedPool: SharedPoolSummary? = nil
    ) -> [QuotaGroupModule] {
        let primary = buckets.map {
            RawBucket(
                id: "primary:\(pageTool.rawValue):\($0.id)",
                tool: pageTool,
                accountId: primaryAccountId,
                bucket: $0
            )
        }
        let additional = additionalQuotaSeries.map {
            RawBucket(id: $0.id, tool: $0.tool, accountId: $0.accountId, bucket: $0.bucket)
        }
        let raw = primary + additional
        guard !raw.isEmpty else { return [] }

        // Groups are runs of adjacent rows sharing a chart key — the same
        // contiguity the pre-split card's heading logic assumed, so the card
        // boundaries land exactly where the headings and charts already did.
        let titles = raw.map {
            QuotaBucketGrouping.title(pageTool: pageTool, itemTool: $0.tool, bucket: $0.bucket)
        }
        let chartKeys = zip(raw, titles).map {
            QuotaBucketGrouping.key(accountId: $0.0.accountId, itemTool: $0.0.tool, title: $0.1)
        }

        var modules: [QuotaGroupModule] = []
        var moduleIDCounts: [String: Int] = [:]
        var seenSectionKeys: Set<String> = []
        var index = 0
        while index < raw.count {
            var end = index
            while end + 1 < raw.count, chartKeys[end + 1] == chartKeys[index] { end += 1 }
            let head = raw[index]
            let title = titles[index]

            // A SubProvider name is printed once on the first card in its run.
            // Grok Bot is a distinct SubProvider even though its quota comes
            // from the Cursor dashboard adapter.
            // The section stays keyed by the SubProvider (L2); on The X
            // Subscription's pool card it merely reads as the plan.
            var linkedSectionTitle: String?
            let resolvedSubProviderTitle = head.tool.quotaSubProviderName(bucketID: head.bucket.id)
            let sectionKey = "\(head.tool.rawValue):\(resolvedSubProviderTitle)"
            let showsSourceMetadata = seenSectionKeys.insert(sectionKey).inserted
            if pageTool == .codex {
                if modules.isEmpty { linkedSectionTitle = ToolType.chatGPTQuotaTitle }
            } else if showsSourceMetadata {
                linkedSectionTitle = sharedPool != nil && head.tool == pageTool
                    ? SharedPoolSummary.subProviderName
                    : resolvedSubProviderTitle
            }

            // Two runs can in principle carry the same heading (a heading that
            // reappears after another one). Keep `ForEach` identity unique
            // without perturbing the common single-run id.
            let groupKey = QuotaBucketGrouping.slug(title: title)
            let baseID = QuotaBucketGrouping.moduleID(tool: head.tool, title: title)
            let occurrence = (moduleIDCounts[baseID] ?? 0) + 1
            moduleIDCounts[baseID] = occurrence

            modules.append(
                QuotaGroupModule(
                    id: occurrence == 1 ? baseID : "\(baseID)#\(occurrence)",
                    groupKey: groupKey,
                    pageTool: pageTool,
                    tool: head.tool,
                    accountId: head.accountId,
                    title: title,
                    showsGroupTitle: ProviderCatalog.quotaGrouping(tool: head.tool, bucketID: head.bucket.id) != .ungrouped,
                    chartKey: chartKeys[index],
                    rows: raw[index...end].map {
                        QuotaGroupModule.Row(
                            id: $0.id,
                            tool: $0.tool,
                            accountId: $0.accountId,
                            bucket: $0.bucket
                        )
                    },
                    linkedSectionTitle: linkedSectionTitle,
                    showsSourceMetadata: showsSourceMetadata,
                    linkedSectionIconTool: head.tool,
                    linkedSectionBucketID: head.bucket.id,
                    linkedSectionIconMark: sharedPool != nil && head.tool == pageTool ? .xSubscription : nil,
                    sharedPool: head.tool == pageTool ? sharedPool : nil,
                    showsProviderHeader: modules.isEmpty
                )
            )
            index = end + 1
        }
        return modules
    }

    /// The card a page shows when it has no live quota at all — signed out, or
    /// nothing fetched yet. It still carries the provider header and its
    /// refresh button, exactly as the pre-split card did.
    ///
    /// Its identity is the identity of the group that will *replace* it. A
    /// page's first real group is the page tool's own unnamed run, whose
    /// heading is whatever `QuotaBucketGrouping.forcedTitle` imposes — `nil`
    /// for most providers (slug `all`), "Gemini Chat" on the Gemini page (slug
    /// `gemini-chat`). Reading it from that one function rather than hardcoding
    /// `nil` is what keeps a layout arranged while signed out from being
    /// discarded as a stale identifier once buckets arrive.
    ///
    /// Without `namesProduct` the card stands for a balance alone: no product
    /// heading, and no account whose sign-in it would warn about.
    static func placeholderModule(
        pageTool: ToolType, tool: ToolType? = nil, accountId: String?, namesProduct: Bool = true
    ) -> QuotaGroupModule {
        let tool = tool ?? pageTool
        let title = QuotaBucketGrouping.forcedTitle(pageTool: pageTool, itemTool: tool)
        return QuotaGroupModule(
            id: QuotaBucketGrouping.moduleID(tool: tool, title: title),
            groupKey: QuotaBucketGrouping.slug(title: title),
            pageTool: pageTool,
            tool: tool,
            accountId: namesProduct ? accountId : nil,
            title: title,
            showsGroupTitle: namesProduct,
            chartKey: QuotaBucketGrouping.key(accountId: nil, itemTool: tool, title: title),
            rows: [],
            linkedSectionTitle: !namesProduct ? nil
                : pageTool == .codex ? ToolType.chatGPTQuotaTitle : tool.quotaSubProviderName(),
            showsSourceMetadata: true,
            linkedSectionIconTool: tool,
            showsProviderHeader: true
        )
    }

}

/// One quota group as a self-contained card module.
///
/// Fixed internal order: group header → the group's bucket rows (bar, pace and
/// forecast markers, verdict, forecast disclosure) → each row's "Reset history"
/// strip → the group's quota-history chart. Everything below the header is the
/// content the pre-split Subscription Utilization card drew inline; only the
/// card boundary is new.
struct QuotaGroupCard: View {
    let module: QuotaGroupModule
    let mode: DisplayMode
    let density: Theme.Density
    let now: Date
    /// Tools the header's refresh button pumps. Only the provider-header card
    /// draws that button, so only it needs these.
    var refreshTools: [ToolType] = []
    /// Drawn instead of the rows when the page has no live quota at all.
    var emptyMessage: String?

    @EnvironmentObject var environment: AppEnvironment
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var quotaService: QuotaService
    @State private var expandedForecastIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: density.cardSpacing) {
            header
            if let emptyMessage {
                emptyText(emptyMessage)
            } else {
                ForEach(module.rows) { row in
                    let reading = environment.quotaReading(
                        accountId: row.accountId,
                        needsAction: needsAccountAction(row.accountId),
                        now: now
                    )
                    self.row(for: row, isStale: reading.isStale)
                        // A reading past the stale threshold loses its status
                        // colours. The last reading of an account that needs signing
                        // in again is context, not its state; the header's
                        // warning says what is wrong.
                        .quotaReading(reading)
                }
                groupHistoryChart
            }
            if module.showsSourceMetadata, let remote = environment.syncedQuota(accountID: module.accountId) {
                PageClock(interval: 30) { now in
                    Label(DeviceSyncQuotaOverlay.note(remote, devices: environment.deviceSync.devices, now: now),
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: max(9, density.subtitleFontSize - 1)))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(L10n.Settings.DeviceSync.Quota.help)
                }
            }
            if module.showsSourceMetadata, let quota = sourceQuota {
                SubscriptionCreditRows(quota: quota, density: density, now: now) { creditRow($0, tool: module.tool) }
                    .opacity(needsAccountAction(quota.accountId) ? 0.5 : 1)
                let ledger = settingsStore.displayVisibility.showsMainQuota(module.tool)
                    ? quotaService.resetCreditLedger[quota.accountId] ?? [] : []
                if ResetCreditsRow.shows(credits: quota.resetCredits, ledger: ledger) {
                    Divider()
                    ResetCreditsRow(credits: quota.resetCredits, ledger: ledger, buckets: quota.buckets, density: density)
                }
            }
            if module.showsProviderHeader,
               let provider = ConsoleCreditProvider.allCases.first(where: { $0.tool == module.pageTool }) {
                ConsoleCreditResultRows(provider: provider, density: density, now: now) { creditRow($0, tool: provider.tool) }
            }
            if module.pageTool == .codex, module.showsProviderHeader,
               settingsStore.displayVisibility.showsMainQuota(.codex) {
                unavailableChatGPTSources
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

    // MARK: - Header

    private var sourceQuota: AccountQuota? {
        if let id = module.accountId { return environment.displayedQuota(accountID: id) }
        return environment.quota(for: module.tool)
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            if module.showsProviderHeader {
                HStack(alignment: .center, spacing: 8) {
                    ProviderSectionTitle(
                        tool: module.pageTool,
                        title: module.pageTool.vendorName,
                        subtitle: nil,
                        titleFontSize: density.titleFontSize,
                        subtitleFontSize: density.subtitleFontSize,
                        iconSize: 16,
                        badgeSize: 24
                    )
                    Spacer(minLength: 4)
                    SectionRefreshButton(isRefreshing: isRefreshing) {
                        environment.refresh(tools: refreshTools)
                    }
                }
            }
            if let linkedSectionTitle = module.linkedSectionTitle {
                // The pre-split card separated a linked SubProvider's rows with a
                // divider; the card boundary does that now, so only the name
                // and brand icon survive.
                HStack(alignment: .center, spacing: 6) {
                    if let mark = module.linkedSectionIconMark {
                        BrandMarkIconView(mark: mark, size: 13)
                            .opacity(0.85)
                    } else {
                        QuotaBrandIconView(
                            tool: module.linkedSectionIconTool ?? module.tool,
                            bucketID: module.linkedSectionBucketID,
                            size: 13
                        )
                            .opacity(0.85)
                    }
                    Text(linkedSectionTitle)
                        .font(.system(size: max(10, density.subtitleFontSize), weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let subProviderPlanBadge {
                        PlanBadgeView(
                            text: subProviderPlanBadge,
                            fontSize: max(9, density.subtitleFontSize - 1)
                        )
                    }
                }
            }
            if let sourcePlan = chatGPTSourcePlanBadge {
                HStack(spacing: 6) {
                    Text(ChatGPTQuotaPresentation.sourceLabel(for: module.tool))
                        .font(.system(size: density.subtitleFontSize, weight: .semibold))
                        .foregroundStyle(.secondary)
                    PlanBadgeView(text: sourcePlan, fontSize: max(9, density.subtitleFontSize - 1))
                }
            }
            if let warning = providerFreshnessWarning,
               environment.syncedQuota(accountID: module.accountId) == nil || warning.requiresAction {
                Label(
                    scopedWarning(warning.label),
                    systemImage: warning.requiresAction
                        ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark"
                )
                    .font(.system(size: max(9, density.subtitleFontSize - 1), weight: .medium))
                    .foregroundStyle(warning.requiresAction ? .red : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(warning.help)
            }
            if module.showsGroupTitle, let title = module.title {
                HStack(spacing: 5) {
                    QuotaGroupHeading(title: QuotaGroupLabelLocalizer.display(title), density: density)
                }
            }
        }
    }

    private var chatGPTPresentation: ChatGPTQuotaPresentation {
        ChatGPTQuotaPresentation(environment: environment, settings: settingsStore.settings)
    }

    private var chatGPTSourcePlanBadge: String? {
        guard module.pageTool == .codex, module.showsSourceMetadata else { return nil }
        let presentation = chatGPTPresentation
        guard presentation.connectedTools.count > 1, presentation.commonPlanBadge == nil
        else { return nil }
        return presentation.planBadge(for: module.tool)
    }

    private func scopedWarning(_ label: String) -> String {
        guard module.pageTool == .codex, chatGPTPresentation.connectedTools.count > 1 else { return label }
        return "\(ChatGPTQuotaPresentation.sourceLabel(for: module.tool)) · \(label)"
    }

    @ViewBuilder
    private var unavailableChatGPTSources: some View {
        let tools = chatGPTPresentation.connectedTools
        if tools.isEmpty, module.rows.isEmpty {
            emptyText(ProviderQuotaCard.loginHint(for: .codex))
        }
        ForEach(tools, id: \.self) { tool in
            if environment.quota(for: tool)?.buckets.isEmpty ?? true {
                ProviderQuotaCard(tool: tool, density: density, embedded: true,
                                  showsResetCreditInventory: false,
                                  showsFreshnessWarning: tool != module.tool || !module.rows.isEmpty,
                                  statusSource: tools.count > 1 ? ChatGPTQuotaPresentation.sourceLabel(for: tool) : nil)
            }
        }
    }

    private func emptyText(_ message: String) -> some View {
        Text(message)
            .font(.system(size: density.subtitleFontSize))
            .foregroundStyle(.tertiary)
            .padding(.vertical, 8)
    }

    private var isRefreshing: Bool {
        refreshTools.contains { refreshTool in
            guard let id = environment.account(for: refreshTool)?.id else { return false }
            return quotaService.inFlightAccountIds.contains(id)
        }
    }

    private var providerFreshnessWarning: QuotaFreshnessLabel.Description? {
        guard module.showsProviderHeader || module.showsSourceMetadata,
              let accountId = module.accountId,
              // A provider still waiting to be connected has nothing stale:
              // the card's own hint says what to do, and the failed attempt
              // behind it would read as a broken account instead.
              !isAwaitingSetup
        else { return nil }
        return QuotaFreshnessLabel.describe(
            lastSuccessAt: quotaService.lastUpdatedByAccount[accountId],
            lastAttemptAt: quotaService.lastAttemptedByAccount[accountId],
            errorMessage: quotaService.lastErrorByAccount[accountId]?.userFacingMessage,
            staleAfter: TimeInterval(settingsStore.settings.quotaStaleAfterSeconds),
            errorRequiresAction: quotaService.lastErrorByAccount[accountId]?.isCredentialState ?? false,
            now: now
        )
    }

    /// Whether a row's account is in an account-class failure. One dictionary
    /// lookup per row; `QuotaService` keeps these errors out for its grace
    /// period after a success, so one that is present is current.
    private func needsAccountAction(_ accountId: String?) -> Bool {
        guard let accountId else { return false }
        return quotaService.lastErrorByAccount[accountId]?.isCredentialState ?? false
    }

    /// The account exists before the provider is connected — the
    /// cookie-backed ones, always present so Settings can offer the import —
    /// and no quota has ever come back for it.
    private var isAwaitingSetup: Bool {
        guard let account = environment.account(for: module.tool),
              account.source == .notConfigured
        else { return false }
        return environment.displayedQuota(accountID: account.id)?.buckets.isEmpty ?? true
    }

    private var subProviderPlanBadge: String? {
        if module.pageTool == .codex { return chatGPTPresentation.commonPlanBadge }
        let account = environment.account(for: module.tool)
        let quotaPlan = account.flatMap { environment.displayedQuota(accountID: $0.id)?.plan }
            ?? environment.quota(for: module.tool)?.plan
        let label = settingsStore.settings.planBadgeLabel(
            for: module.tool,
            quotaPlan: quotaPlan,
            accountPlan: account?.plan
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        return label?.isEmpty == false ? label : nil
    }

    // MARK: - Group history chart

    @ViewBuilder
    private var groupHistoryChart: some View {
        if let accountId = module.accountId, !module.rows.isEmpty, module.rows.contains(where: { $0.bucket.supportsForecast }) {
            // `.equatable()` is load-bearing, not an optimisation: this card is
            // re-proposed every 30 seconds by the `TimelineView` the rows above
            // need for their countdowns, and the chart reads no clock of its
            // own. Without it every tick would re-segment and re-thin thousands
            // of marks — and could land mid-pan.
            QuotaHistoryChartView(
                tool: module.tool,
                accountId: accountId,
                group: QuotaBucketGroup(
                    id: module.chartKey,
                    title: module.title,
                    buckets: module.groupBuckets.filter(\.supportsForecast)
                ),
                fillPointsByBucket: fillPointsByBucket(
                    accountId: accountId,
                    buckets: module.groupBuckets.filter(\.supportsForecast)
                ),
                density: density,
                isEmbedded: true
            )
            .equatable()
        }
    }

    /// The chart's fill lanes, read here instead of inside the chart.
    ///
    /// This card already observes `QuotaService`, so pulling the lanes out here
    /// costs nothing extra — while an `@EnvironmentObject` read *inside* the
    /// `.equatable()` chart invalidated it directly on every service publish,
    /// straight past the diff that is supposed to keep a refresh from
    /// re-segmenting thousands of marks.
    private func fillPointsByBucket(
        accountId: String,
        buckets: [QuotaBucket]
    ) -> [String: [FillTimelinePoint]] {
        var lanes: [String: [FillTimelinePoint]] = [:]
        for bucket in buckets {
            let key = SubscriptionHistoryKey(accountId: accountId, bucketId: bucket.id)
            if let points = quotaService.observationsByAccountBucket[key] {
                lanes[bucket.id] = points
            }
        }
        return lanes
    }

    // MARK: - Rows

    /// A credit with a total, drawn as this page draws its windows.
    private func creditRow(_ credit: CreditQuotaRow, tool: ToolType) -> some View {
        row(for: .init(id: credit.id, tool: tool, accountId: nil, bucket: credit.bucket, credit: credit), isStale: false)
    }

    @ViewBuilder
    private func row(for item: QuotaGroupModule.Row, isStale: Bool) -> some View {
        percentageRow(for: item, isStale: isStale)
    }

    @ViewBuilder
    private func percentageRow(for item: QuotaGroupModule.Row, isStale: Bool) -> some View {
        let bucket = item.bucket
        let pace = UsagePace.compute(bucket: bucket, now: now, allowsPostResetGrace: true)
        let forecast = item.credit == nil ? paceForecast(for: item) : item.credit?.forecast
        let used = bucket.displayPercent(.used, tool: item.tool)
        let timeExpected = pace.map { displayedPercent(fromUsed: $0.expectedUsedPercent) }
        let forecastProjection = forecast.map {
            QuotaForecastBarProjection(
                projectedUsedLowerPercent: $0.projectedUsedLowerPercent,
                projectedUsedUpperPercent: $0.projectedUsedUpperPercent,
                projectedUsedMedianPercent: $0.projectedUsedPercent,
                displayMode: mode
            )
        }
        // A window that already rolled over is showing the previous cycle's
        // fill. Say so on the reset line and pull the percentage and bar back
        // to secondary, so a stale 100% cannot pass for a live one.
        // A window that has not started has no countdown at all — Codex's
        // quoted reset for it is "if you started now" (`QuotaWindowStart`).
        let caption = item.credit?.deadline(now: now) ?? QuotaWindowStart.caption(for: bucket, now: now)
        let resetStatus: ResetCountdownFormatter.ResetStatus? = {
            if case .reset(let status) = caption { return status }
            return nil
        }()
        let isExpired = resetStatus?.isExpired ?? false
        // A stale row is already pulled back as a whole; dimming its bar
        // twice would erase it.
        let barOpacity = isExpired && !isStale ? 0.45 : 1
        VStack(alignment: .leading, spacing: density.bucketRowSpacing) {
            QuotaRowHeader(
                title: item.credit?.title ?? QuotaGroupLabelLocalizer.displayComposed(bucket.title),
                caption: caption,
                percent: bucket.hasPercentage ? percentLabel(used: used) : nil,
                percentStyle: isExpired ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary),
                density: density, wrapsCaption: item.credit != nil
            )
            let breakdown = bucket.hasPercentage ? bucket.shares.flatMap(QuotaShareBreakdown.init(shares:)) : nil
            quotaReferenceBar(
                used: used,
                pace: pace,
                forecast: forecast,
                learning: !bucket.hasPercentage,
                productLayer: mode == .remaining
                    ? breakdown.map { QuotaProductTrackLayer(breakdown: $0, usedPercent: bucket.usedPercent) }
                    : nil
            )
                .opacity(barOpacity)
            if let breakdown {
                if mode == .used {
                    QuotaProductStrip(breakdown: breakdown, usedPercent: bucket.usedPercent, barHeight: max(10, density.bucketBarHeight))
                        .opacity(barOpacity)
                        .padding(.top, -1)
                }
            }
            if bucket.hasPercentage {
            percentageAxis
            referenceLegend(
                timeExpected: timeExpected,
                forecastExpected: forecastProjection?.medianPercent,
                forecastColor: forecast.map { QuotaForecastPalette.color(for: $0.verdict) },
                endsAtExpiry: item.credit != nil
            )
            // The split as a table, under the bar's own axis and markers so
            // the bar keeps its scale; the product strip above it is the
            // same colours in the same order.
            if let breakdown {
                QuotaShareTable(
                    breakdown: breakdown,
                    localUsage: productLocalUsage(for: item, breakdown: breakdown),
                    fontSize: density.subtitleFontSize
                )
                .padding(.vertical, 2)
            }
            // ChatGPT Agentic's weekly row: the daily analytics split by
            // feature and model (and by surface when the table above is not
            // drawn because the window's days carry no data yet).
            if item.tool == .codex, bucket.id == CodexUsageBreakdownSummarizer.weeklyBucketID,
               let usage = item.accountId.flatMap({ environment.displayedQuota(accountID: $0) })?.usageBreakdown {
                CodexUsageBreakdownSection(
                    breakdown: usage,
                    showsSurfaces: breakdown == nil,
                    fontSize: density.subtitleFontSize,
                    now: now
                )
            }
            Text(SubscriptionWindowProgress.summary(
                usedPercent: used,
                // A grant past its expiry has no reset coming. Until the card
                // drops it, only the figure is left to say.
                resetAt: bucket.notStarted || (item.credit != nil && isExpired) ? nil : bucket.resetAt,
                rawWindowSeconds: bucket.rawWindowSeconds,
                displayMode: mode,
                now: now
            ))
                .font(.system(size: density.subtitleFontSize, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            QuotaAmountCaption(bucket: bucket, mode: mode, fontSize: density.subtitleFontSize)
            if item.tool == .claude, item.credit == nil {
                QuotaCreditCaption(accountId: item.accountId, bucket: bucket, mode: mode, now: now,
                                   fontSize: density.subtitleFontSize)
            }
            if let capacity = capacityText(for: item) {
                Text(capacity.text)
                    .font(.system(size: max(9, density.subtitleFontSize - 1)))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(capacity.help)
            }
            if let forecast {
                QuotaForecastRow(
                    forecast: forecast,
                    now: now,
                    fontSize: density.subtitleFontSize,
                    showGuidance: true,
                    displayMode: mode,
                    endsAtExpiry: item.credit != nil
                )
            } else if let pace {
                HStack(spacing: 6) {
                    Text(pace.stageSummary)
                        .font(.system(size: density.subtitleFontSize, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(etaText(pace: pace))
                        .font(.system(size: density.subtitleFontSize))
                        .foregroundStyle(.secondary)
                }
            }
            if let series = historySeries(for: item) {
                FillTimelineChart(
                    series: series,
                    mode: mode,
                    density: density,
                    targetPercent: forecast.map(displayedTarget)
                )
            }
            if let forecast {
                forecastExplanation(itemID: item.id, forecast: forecast, pace: pace, endsAtExpiry: item.credit != nil)
            }
            } else {
                QuotaLearningStatus(bucket: bucket, fontSize: density.subtitleFontSize)
            }
        }
    }

    @ViewBuilder
    private func quotaReferenceBar(
        used: Double,
        pace: UsagePace?,
        forecast: QuotaPaceForecast?,
        learning: Bool = false,
        productLayer: QuotaProductTrackLayer? = nil
    ) -> some View {
        let barHeight = max(10, density.bucketBarHeight)
        if learning {
            QuotaBarShape(percent: 0, mode: mode, height: barHeight, indeterminate: true)
        } else if let forecast {
            ForecastQuotaBar(
                percent: displayedPercent(fromUsed: used),
                mode: mode,
                timePacePercent: pace.map { displayedPercent(fromUsed: $0.expectedUsedPercent) },
                forecastProjection: QuotaForecastBarProjection(
                    projectedUsedLowerPercent: forecast.projectedUsedLowerPercent,
                    projectedUsedUpperPercent: forecast.projectedUsedUpperPercent,
                    projectedUsedMedianPercent: forecast.projectedUsedPercent,
                    displayMode: mode
                ),
                forecastColor: QuotaForecastPalette.color(for: forecast.verdict),
                height: barHeight,
                productLayer: productLayer
            )
        } else if let pace {
            PaceMarkerCapsule(
                usedPercent: displayedPercent(fromUsed: used),
                expectedPercent: displayedPercent(fromUsed: pace.expectedUsedPercent),
                mode: mode,
                height: barHeight,
                productLayer: productLayer
            )
        } else {
            QuotaBarShape(percent: displayedPercent(fromUsed: used), mode: mode, height: barHeight, productLayer: productLayer)
        }
    }

    private var percentageAxis: some View {
        HStack(spacing: 0) {
            ForEach([0, 25, 50, 75, 100], id: \.self) { value in
                Text(L10n.Common.percent(value: value))
                    .font(.system(size: max(8, density.subtitleFontSize - 3), design: .rounded).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: true, vertical: false)
                if value < 100 {
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// The whole-window estimate line, from the environment's cache — a
    /// dictionary read; the ledger query ran after the refresh. Shown only
    /// when the estimate is reliable: an unreliable one says nothing here
    /// (MCP's `capacityEstimate` carries the reason).
    /// This Mac's figures for the products of a split, from the cache the
    /// estimate pass fills — one dictionary read per product row.
    private func productLocalUsage(
        for item: QuotaGroupModule.Row,
        breakdown: QuotaShareBreakdown
    ) -> [String: QuotaProductLocalUsage] {
        guard let accountId = item.accountId, !environment.productLocalUsage.isEmpty else { return [:] }
        var out: [String: QuotaProductLocalUsage] = [:]
        for row in breakdown.rows {
            let key = QuotaProductUsageKey(accountId: accountId, bucketId: item.bucket.id, product: row.label)
            if let usage = environment.productLocalUsage[key] { out[row.label] = usage }
        }
        return out
    }

    private func capacityText(for item: QuotaGroupModule.Row) -> QuotaCapacityCaption.Caption? {
        QuotaCapacityCaption.text(environment: environment, accountId: item.accountId, bucket: item.bucket)
    }

    private func paceForecast(for item: QuotaGroupModule.Row) -> QuotaPaceForecast? {
        guard let accountId = item.accountId else { return nil }
        let snapshot = environment.costService.quotaActivitySnapshot(for: item.tool)
        return quotaService.paceForecast(
            accountId: accountId,
            bucket: item.bucket,
            activityHeatmap: snapshot?.heatmap,
            dailyActivity: snapshot?.dailyHistory ?? [],
            now: now,
            allowsPostResetGrace: true
        )
    }

    @ViewBuilder
    private func referenceLegend(
        timeExpected: Double?,
        forecastExpected: Double?,
        forecastColor: Color?,
        endsAtExpiry: Bool
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                referenceItems(
                    timeExpected: timeExpected,
                    forecastExpected: forecastExpected,
                    forecastColor: forecastColor,
                    endsAtExpiry: endsAtExpiry
                )
                Spacer(minLength: 4)
            }
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        referenceItems(
                            timeExpected: timeExpected,
                            forecastExpected: forecastExpected,
                            forecastColor: forecastColor,
                            endsAtExpiry: endsAtExpiry
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        referenceItems(
                            timeExpected: timeExpected,
                            forecastExpected: forecastExpected,
                            forecastColor: forecastColor,
                            endsAtExpiry: endsAtExpiry
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func referenceItems(
        timeExpected: Double?,
        forecastExpected: Double?,
        forecastColor: Color?,
        endsAtExpiry: Bool
    ) -> some View {
        if let timeExpected {
            referenceLegendItem(
                color: .secondary,
                markerStyle: .timePace,
                label: L10n.Quota.Forecast.Metric.timePace,
                value: modeValue(percent: Int(timeExpected.rounded()))
            )
        }
        if let forecastExpected, let forecastColor {
            referenceLegendItem(
                color: forecastColor,
                markerStyle: .forecast,
                label: endsAtExpiry ? L10n.Quota.Forecast.Metric.forecastAtExpiry : L10n.Quota.Forecast.Metric.forecastAtReset,
                value: modeValue(percent: Int(forecastExpected.rounded()))
            )
        }
    }

    private enum ReferenceMarkerStyle {
        case timePace
        case forecast
    }

    private func referenceLegendItem(
        color: Color,
        markerStyle: ReferenceMarkerStyle,
        label: String,
        value: String
    ) -> some View {
        HStack(spacing: 5) {
            referenceMarker(style: markerStyle, color: color)
            Text(L10n.Quota.Forecast.Legend.item(label: label, value: value))
                .font(.system(size: max(8, density.subtitleFontSize - 1), weight: .medium))
                .foregroundStyle(color)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private func referenceMarker(style: ReferenceMarkerStyle, color: Color) -> some View {
        switch style {
        case .timePace:
            ZStack {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.black.opacity(0.16))
                    .frame(width: 5, height: 12)
                RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                    .fill(color.opacity(0.78))
                    .frame(width: 2.4, height: 11)
            }
            .frame(width: 5, height: 12)
        case .forecast:
            ZStack {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.black.opacity(0.12))
                    .frame(width: 5, height: 12)
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(color)
                    .frame(width: 3, height: 11)
            }
            .frame(width: 5, height: 12)
        }
    }

    // MARK: - Forecast disclosure

    private struct ForecastMetric: Identifiable {
        let id: String
        let label: String
        let value: String
        let detail: String
    }

    private func forecastExplanation(
        itemID: String,
        forecast: QuotaPaceForecast,
        pace: UsagePace?,
        endsAtExpiry: Bool
    ) -> some View {
        let metrics = forecastMetrics(forecast: forecast, pace: pace, endsAtExpiry: endsAtExpiry)
        let isExpanded = expandedForecastIDs.contains(itemID)
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if isExpanded {
                        expandedForecastIDs.remove(itemID)
                    } else {
                        expandedForecastIDs.insert(itemID)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(L10n.Quota.Forecast.Explain.title)
                        .font(.system(size: density.subtitleFontSize, weight: .semibold))
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right")
                        .font(.system(size: max(8, density.subtitleFontSize - 2), weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.vibeBar)
            .accessibilityLabel(
                isExpanded
                    ? L10n.Quota.Forecast.Explain.hide
                    : L10n.Quota.Forecast.Explain.show
            )

            if isExpanded {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 126), spacing: 7)],
                    alignment: .leading,
                    spacing: 7
                ) {
                    ForEach(metrics) { metric in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(metric.label.uppercased())
                                .font(.system(size: max(8, density.subtitleFontSize - 2), weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                            Text(metric.value)
                                .font(.system(size: density.subtitleFontSize, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .minimumScaleFactor(0.88)
                            Text(metric.detail)
                                .font(.system(size: max(8, density.subtitleFontSize - 1)))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .frame(
                            maxWidth: .infinity,
                            minHeight: forecastMetricCardHeight,
                            maxHeight: forecastMetricCardHeight,
                            alignment: .topLeading
                        )
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.035))
                        )
                    }
                }
                Text(L10n.Quota.Forecast.Explain.footer)
                    .font(.system(size: max(8, density.subtitleFontSize - 1)))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.top, 2)
    }

    private var forecastMetricCardHeight: CGFloat {
        switch density.profile {
        case .compact: 72
        case .regular: 76
        case .spacious: 84
        }
    }

    private func forecastMetrics(
        forecast: QuotaPaceForecast,
        pace: UsagePace?,
        endsAtExpiry: Bool
    ) -> [ForecastMetric] {
        func atEnd(_ value: String) -> String {
            endsAtExpiry ? L10n.Quota.Forecast.Value.atExpiry(value: value) : L10n.Quota.Forecast.Value.atReset(value: value)
        }
        // A grant runs once, so it has no earlier cycles to compare. Without
        // a start date it has no schedule to be measured against either.
        let omitted: Set<String> = !endsAtExpiry ? [] : pace == nil ? ["history", "time", "plan", "activity"] : ["history"]
        let diagnostics = forecast.diagnostics
        let timePaceValue = pace
            .map { atNow(quotaValue(fromUsed: $0.expectedUsedPercent)) }
            ?? L10n.Quota.Forecast.Metric.unavailable
        let timePaceDetail = pace
            .map { L10n.Quota.Forecast.Metric.timePaceDetail(stage: $0.stageSummary) }
            ?? L10n.Quota.Forecast.Metric.timePaceMissing
        let recentValue = diagnostics.recentProjectionUsedPercent
            .map { atEnd(quotaValue(fromUsed: $0)) }
            ?? L10n.Quota.Forecast.Confidence.learning
        let recentDetail = diagnostics.recentSampleCount > 0
            ? L10n.Quota.Forecast.Metric.recentIntervals(count: diagnostics.recentSampleCount)
            : L10n.Quota.Forecast.Metric.recentMissing
        let historyValue = diagnostics.historicalProjectionUsedPercent
            .map { atEnd(quotaValue(fromUsed: $0)) }
            ?? L10n.Quota.Forecast.Metric.noComparison
        let historyDetail = diagnostics.comparableCycleCount > 0
            ? L10n.Quota.Forecast.Metric.comparableCycles(count: diagnostics.comparableCycleCount)
            : L10n.Quota.Forecast.Metric.cyclesPending
        let activityDetail = diagnostics.activityCoveragePercent > 0
            ? L10n.Quota.Forecast.Metric.activityWeighted
            : L10n.Quota.Forecast.Metric.activityFallback
        let trendValue = diagnostics.hasActivityTrendBaseline
            ? L10n.Quota.Forecast.Metric.trendMultiplier(
                multiplier: diagnostics.activityTrendMultiplier.formatted(
                    .number.precision(.fractionLength(2)).locale(AppLocale.current)
                )
            )
            : L10n.Quota.Forecast.Metric.trendMissing
        let trendDetail = diagnostics.hasActivityTrendBaseline
            ? L10n.Quota.Forecast.Metric.trendDetail
            : L10n.Quota.Forecast.Metric.trendDetailMissing
        let range = mode == .used
            ? forecast.projectedUsedLowerPercent...forecast.projectedUsedUpperPercent
            : forecast.projectedRemainingRange
        let unused = whole(forecast.potentialUnusedPercent)

        return [
            ForecastMetric(
                id: "time",
                label: L10n.Quota.Forecast.Metric.timePace,
                value: timePaceValue,
                detail: timePaceDetail
            ),
            ForecastMetric(
                id: "plan",
                label: L10n.Quota.Forecast.Metric.plan,
                value: quotaValue(fromUsed: forecast.plannedUsedPercent),
                detail: L10n.Quota.Forecast.Metric.planDetail(
                    target: whole(forecast.targetRemainingPercent)
                )
            ),
            ForecastMetric(
                id: "recent",
                label: L10n.Quota.Forecast.Metric.recentBurn,
                value: recentValue,
                detail: recentDetail
            ),
            ForecastMetric(
                id: "history",
                label: L10n.ResetHistory.cardTitle,
                value: historyValue,
                detail: historyDetail
            ),
            ForecastMetric(
                id: "activity",
                label: L10n.Quota.Forecast.Metric.activityTiming,
                value: L10n.Quota.Forecast.Metric.elapsed(
                    percent: whole(diagnostics.behavioralProgressPercent)
                ),
                detail: activityDetail
            ),
            ForecastMetric(
                id: "trend",
                label: L10n.Quota.Forecast.Metric.recentTrend,
                value: trendValue,
                detail: trendDetail
            ),
            ForecastMetric(
                id: "forecast",
                label: endsAtExpiry ? L10n.Quota.Forecast.Metric.forecastAtExpiry : L10n.Quota.Forecast.Metric.forecastAtReset,
                value: quotaValue(fromUsed: forecast.projectedUsedPercent),
                detail: mode == .used
                    ? L10n.Quota.Forecast.Metric.expectedLeft(
                        percent: whole(forecast.projectedRemainingPercent)
                    )
                    : L10n.Quota.Forecast.Metric.expectedUsed(
                        percent: whole(forecast.projectedUsedPercent)
                    )
            ),
            ForecastMetric(
                id: "range",
                label: L10n.Quota.Forecast.Metric.forecastRange,
                value: mode == .used
                    ? L10n.Quota.Forecast.Metric.rangeUsed(
                        lower: whole(range.lowerBound), upper: whole(range.upperBound)
                    )
                    : L10n.Quota.Forecast.Metric.rangeLeft(
                        lower: whole(range.lowerBound), upper: whole(range.upperBound)
                    ),
                detail: L10n.Quota.Forecast.Metric.uncertaintyInterval
            ),
            ForecastMetric(
                id: "target",
                label: L10n.Quota.Forecast.Metric.safetyTarget,
                value: mode == .remaining
                    ? L10n.Quota.remainingPercent(
                        percent: whole(forecast.targetRemainingPercent)
                    )
                    : L10n.Quota.usedPercent(
                        percent: whole(100 - forecast.targetRemainingPercent)
                    ),
                detail: unused >= 3
                    ? L10n.Quota.Forecast.Metric.aboveTarget(percent: unused)
                    : L10n.Quota.Forecast.Metric.insideTarget
            ),
            ForecastMetric(
                id: "evidence",
                label: L10n.Quota.Forecast.Metric.evidence,
                value: L10n.Quota.Forecast.Metric.evidenceValue(
                    observations: forecast.currentObservationCount,
                    cycles: forecast.completedCycleCount
                ),
                detail: L10n.Quota.Forecast.Metric.evidenceDetail(
                    confidence: forecast.confidenceLabel,
                    score: whole(forecast.confidenceScore * 100)
                )
            ),
            ForecastMetric(
                id: "coverage",
                label: L10n.Quota.Forecast.Metric.coverage,
                value: L10n.Quota.Forecast.Metric.coverageValue(
                    observations: whole(diagnostics.observationCoveragePercent),
                    history: whole(diagnostics.historyCoveragePercent)
                ),
                detail: L10n.Quota.Forecast.Metric.coverageDetail(
                    fresh: whole(diagnostics.freshnessPercent),
                    habits: whole(diagnostics.activityCoveragePercent)
                )
            ),
            ForecastMetric(
                id: "behavior",
                label: L10n.Quota.Forecast.Metric.behaviorFallback,
                value: atEnd(
                    quotaValue(fromUsed: diagnostics.behavioralProjectionUsedPercent)
                ),
                detail: L10n.Quota.Forecast.Metric.behaviorDetail
            ),
        ].filter { !omitted.contains($0.id) }
    }

    // MARK: - Formatting

    private func whole(_ value: Double) -> Int {
        Int(value.rounded())
    }

    private func displayedPercent(fromUsed used: Double) -> Double {
        switch mode {
        case .used: used
        case .remaining: max(0, 100 - used)
        }
    }

    private func quotaValue(fromUsed used: Double) -> String {
        modeValue(percent: whole(displayedPercent(fromUsed: used)))
    }

    /// "42% used" / "42% left", in whichever direction the card is showing.
    private func modeValue(percent: Int) -> String {
        switch mode {
        case .used: L10n.Quota.usedPercent(percent: percent)
        case .remaining: L10n.Quota.remainingPercent(percent: percent)
        }
    }

    private func atNow(_ value: String) -> String {
        L10n.Quota.Forecast.Value.expectedNow(value: value)
    }

    private func historySeries(for item: QuotaGroupModule.Row) -> FillTimelineSeries? {
        guard let accountId = item.accountId else { return nil }
        return FillTimelineSeries(tool: item.tool, accountId: accountId, bucket: item.bucket)
    }

    private func displayedTarget(_ forecast: QuotaPaceForecast) -> Double {
        switch mode {
        case .used: 100 - forecast.targetRemainingPercent
        case .remaining: forecast.targetRemainingPercent
        }
    }

    private func percentLabel(used: Double) -> String {
        modeValue(percent: whole(displayedPercent(fromUsed: used)))
    }

    private func etaText(pace: UsagePace) -> String {
        if pace.willLastToReset { return L10n.Quota.Pace.lastsUntilReset }
        guard let etaSeconds = pace.etaSeconds, etaSeconds > 0 else { return "—" }
        let target = now.addingTimeInterval(etaSeconds)
        return ResetCountdownFormatter.string(from: target, now: now)
            .map { L10n.Quota.Pace.runsOutIn(countdown: $0) } ?? "—"
    }
}

