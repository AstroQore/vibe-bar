import SwiftUI
import VibeBarCore

enum ResetJournalKind: String, CaseIterable, Identifiable {
    case normal, earlyRestarted, earlyUnchanged, earlyUnclear, credit, creditGranted, unknown
    var id: String { rawValue }
    init(_ sample: SubscriptionWindowSample) {
        self.init(sample.resetPresentation)
    }
    /// A refill keeps its own kind; a standalone credit line is a credit
    /// used (no refill matched) or a credit received.
    init(_ item: ResetJournalItem) {
        switch item {
        case let .cycle(sample): self.init(sample)
        case let .credit(credit): self = credit.entry.kind == .used ? .credit : .creditGranted
        }
    }
    init(_ presentation: SubscriptionWindowSample.ResetPresentation) {
        self = switch presentation {
        case .scheduled: .normal
        case .earlyRestarted: .earlyRestarted
        case .earlyUnchanged: .earlyUnchanged
        case .earlyUnclear: .earlyUnclear
        case .redeemed: .credit
        case .unconfirmed: .unknown
        }
    }
    var title: String {
        switch self {
        case .normal: L10n.ResetJournal.normal
        case .earlyRestarted: L10n.ResetJournal.earlyRestarted
        case .earlyUnchanged: L10n.ResetJournal.earlyUnchanged
        case .earlyUnclear: L10n.ResetHistory.Reset.earlyUnclear
        case .credit: L10n.ResetJournal.credit
        case .creditGranted: L10n.ResetJournal.creditGranted
        case .unknown: L10n.ResetJournal.unknown
        }
    }
    var symbol: String {
        switch self {
        case .normal: "clock"
        case .earlyRestarted, .earlyUnclear: "arrow.clockwise"
        case .earlyUnchanged: "plus.circle"
        case .credit: "ticket"
        case .creditGranted: "plus.circle"
        case .unknown: "questionmark"
        }
    }
    var color: Color {
        switch self {
        case .normal, .unknown: .secondary
        case .earlyRestarted, .earlyUnclear: .teal
        case .earlyUnchanged: .orange
        case .credit: .blue
        case .creditGranted: .green
        }
    }
    func drawMarker(_ context: inout GraphicsContext, in bounds: CGRect) {
        let glyph = Text(Image(systemName: symbol))
            .font(.system(size: max(8, bounds.height * 0.8), weight: .medium)).foregroundColor(color)
        context.draw(context.resolve(glyph), at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center)
    }

}

/// One shared entry point. A bucket strip scopes it to that bucket; the
/// comparison card opens the same complete retained history for its providers.
struct ResetJournalButton: View {
    var tools: [ToolType]?
    var accountId: String?
    var bucketId: String?
    @State private var presented = false
    var body: some View {
        Button { presented = true } label: {
            Label(L10n.ResetJournal.open, systemImage: "list.bullet.rectangle")
        }
        .buttonStyle(.borderless)
        .popover(isPresented: $presented, arrowEdge: .trailing) {
            QuotaResetJournalView(tools: tools, accountId: accountId, bucketId: bucketId)
                .vibeBarNoInitialFocus()
        }
    }
}

struct QuotaResetJournalView: View {
    var tools: [ToolType]?
    var accountId: String?
    var bucketId: String?
    @EnvironmentObject private var quotaService: QuotaService
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var selection: ResetJournalKind?
    @State private var visibleLimit = 100

    @State private var items: [ResetJournalItem] = []
    @State private var itemsByKind: [ResetJournalKind: [ResetJournalItem]] = [:]

    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var expandedID: String?

    var body: some View {
        let all = items
        let filtered = selection.map { itemsByKind[$0] ?? [] } ?? all
        let density = Theme.overviewDensity(for: settingsStore.settings.popoverDensity)
        DetailPopoverShell(title: L10n.ResetJournal.title, density: density,
                           detail: AppLocale.number(filtered.count),
                           height: CGFloat(min(640, max(280, 110 + min(filtered.count, 10) * 54 + (expandedID == nil ? 0 : 180))))) {
            HStack {
                Picker(L10n.ResetJournal.title, selection: $selection) {
                    Text(L10n.Common.all).tag(Optional<ResetJournalKind>.none)
                    ForEach(ResetJournalKind.allCases) { kind in
                        Text(kind.title).tag(Optional(kind))
                    }
                }.labelsHidden().controlSize(.small).fixedSize()
                Spacer()
                Image(systemName: "info.circle").foregroundStyle(.tertiary)
                    .help(L10n.ResetJournal.explanation)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if filtered.isEmpty {
                        Text(L10n.ResetJournal.empty).font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 40)
                    }
                    ForEach(Array(filtered.prefix(visibleLimit))) { item in
                        switch item {
                        case let .cycle(sample): eventRow(sample)
                        case let .credit(credit): creditRow(credit)
                        }
                        Divider().padding(.leading, 24)
                    }
                    if filtered.count > visibleLimit {
                        Button(L10n.ResetJournal.more) { visibleLimit += 100 }.padding(.vertical, 10)
                    }
                }
            }
        }
        .onChange(of: JournalInput(revision: quotaService.resetJournalRevision, tools: tools,
                                   accountId: accountId, bucketId: bucketId,
                                   visibility: settingsStore.displayVisibility), initial: true) { _, input in
            let visibility = input.visibility
            let timeline = ResetJournalTimeline.items(
                cycles: quotaService.historyByAccountBucket.values.flatMap { $0 }
                    .filter { visibility.showsCompany(of: $0.tool) && visibility.showsBucket(tool: $0.tool, id: $0.bucketId) },
                featureResets: quotaService.featureResetHistory
                    .filter { visibility.showsCompany(of: $0.tool) && visibility.showsBucket(tool: $0.tool, id: $0.bucketId) },
                redemptions: quotaService.resetRedemptions.filter { visibility.showsCompany(of: $0.resolvedTool) && visibility.showsMainQuota($0.resolvedTool) },
                grants: quotaService.resetCreditGrants.filter { visibility.showsCompany(of: $0.resolvedTool) && visibility.showsMainQuota($0.resolvedTool) },
                tools: input.tools,
                accountId: input.accountId,
                bucketId: input.bucketId
            )
            items = timeline
            itemsByKind = Dictionary(grouping: timeline, by: ResetJournalKind.init)
        }
    }

    private struct JournalInput: Equatable {
        let revision: Int
        let tools: [ToolType]?
        let accountId: String?
        let bucketId: String?
        let visibility: DisplayVisibility
    }

    /// A credit line: received (+1), or spent (−1) with no refill matched to
    /// it. "≈" marks a use inferred from a falling count, not a receipt.
    private func creditRow(_ credit: ResetJournalCreditEntry) -> some View {
        let kind: ResetJournalKind = credit.entry.kind == .used ? .credit : .creditGranted
        let inferred = credit.entry.event.isInferred
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind.symbol).foregroundStyle(kind.color).frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                Text(credit.tool.vendorName + " · " + credit.tool.nativeQuotaProductName())
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                if inferred {
                    Text(L10n.ResetJournal.creditInferred).font(.caption).foregroundStyle(.secondary)
                } else if kind == .credit {
                    Text(L10n.ResetJournal.creditOnly).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 4) {
                Text((inferred ? "≈ " : "") + shortDate(credit.entry.event.occurredAt))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Text(kind == .credit ? "−1" : "+1").font(.system(size: 11, weight: .medium)).foregroundStyle(.primary)
            }.monospacedDigit()
            // Keeps the figures in line with the refill rows' disclosure chevron.
            Color.clear.frame(width: 8, height: 8)
        }
        .padding(.vertical, 11)
    }

    private func eventRow(_ sample: SubscriptionWindowSample) -> some View {
        let kind = ResetJournalKind(sample)
        let expanded = expandedID == sample.journalID
        return VStack(alignment: .leading, spacing: 0) {
            Button { expandedID = expanded ? nil : sample.journalID } label: {
                HStack(alignment: .top, spacing: 8) {
                    Group {
                        if sample.hasObservationGap == true {
                            Image(systemName: "questionmark").foregroundStyle(.secondary)
                        } else if sample.resetPresentation.showsMarker {
                            Image(systemName: kind.symbol).foregroundStyle(kind.color)
                        } else { Color.clear }
                    }.frame(width: 16, height: 16)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(kind.title).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                        Text(lane(sample)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 12)
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(shortDate(sample.completedAt)).font(.system(size: 10)).foregroundStyle(.secondary)
                        if let details = sample.resetDetails {
                            Text(change(details)).font(.system(size: 11, weight: .medium)).foregroundStyle(.primary)
                        }
                    }.monospacedDigit()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 8)
                }
                .padding(.vertical, 11).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 7) {
                    if let details = sample.resetDetails {
                        field(L10n.ResetJournal.beforeReset, date(details.previousResetAt))
                        field(L10n.ResetJournal.afterReset, date(details.nextResetAt))
                        field(L10n.ResetJournal.observationRange, date(details.observedAfter) + " → " + date(details.observedBefore))
                        if let redeemed = sample.creditRedemptionDate {
                            creditFields(sample, redeemed: redeemed)
                        } else if sample.resetPresentation.isConfirmedEarly {
                            Text(L10n.ResetJournal.sourceUnknown).font(.caption).foregroundStyle(.secondary)
                        }
                        if let plan = ProviderPlanDisplay.displayName(for: sample.tool, rawPlan: details.plan, format: settingsStore.settings.subscriptionNameFormat) {
                            Text(plan).font(.caption).foregroundStyle(.tertiary)
                        }
                    } else {
                        if let redeemed = sample.creditRedemptionDate {
                            creditFields(sample, redeemed: redeemed)
                        }
                        Text(L10n.ResetJournal.missingDetails).font(.caption).foregroundStyle(.secondary)
                    }
                }.font(.system(size: 10)).padding(.leading, 24).padding(.bottom, 12)
            }
        }
    }

    /// A receipt gives the redemption time and says so; an inferred credit
    /// (Claude, Grok: the count fell while the credit was still valid) has
    /// only the reads around it, which the observation range already shows.
    @ViewBuilder
    private func creditFields(_ sample: SubscriptionWindowSample, redeemed: Date) -> some View {
        if sample.creditRedemptionInferred {
            if sample.resetDetails == nil {
                field(L10n.ResetJournal.observationRange, date(sample.lastSeenAt) + " → " + date(redeemed))
            }
        } else {
            field(L10n.ResetJournal.redeemedAt, date(redeemed))
            Text(L10n.ResetJournal.creditConfirmed).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func change(_ details: QuotaResetDetails) -> String {
        if let before = details.previousRemaining, let after = details.nextRemaining {
            return AppLocale.number(before) + " → " + AppLocale.number(after)
        }
        return AppLocale.percent((100 - details.previousUsedPercent) / 100, fractionDigits: 1)
            + " → " + AppLocale.percent((100 - details.nextUsedPercent) / 100, fractionDigits: 1)
    }

    private func shortDate(_ value: Date?) -> String {
        guard let value else { return "—" }
        return AppLocale.dateFormatter(template: "yyMMMdHHmm", timeZone: .current).string(from: value)
    }

    private func field(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 14)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }
    private func lane(_ sample: SubscriptionWindowSample) -> String {
        let bucket = environment.displayedQuota(accountID: sample.accountId)?.bucket(id: sample.bucketId)
        let title = bucket?.title ?? ResetHistoryLanes.retiredBucketTitle(
            tool: sample.tool, bucketId: sample.bucketId, registry: quotaService.fieldRegistry)
        return sample.tool.vendorName + " · " + sample.tool.nativeQuotaProductName(bucketID: sample.bucketId)
            + " · " + QuotaGroupLabelLocalizer.displayComposed(title)
    }
    private func date(_ value: Date?) -> String {
        guard let value else { return "—" }
        return AppLocale.dateFormatter(template: "yyyyMMMdEEEHHmmssz", timeZone: .current).string(from: value)
    }
}

