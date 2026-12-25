import SwiftUI
import VibeBarCore

/// Every quota this Mac has read, on the Usage page: one card per account or
/// one table row per window.
///
/// This is a quota surface, so its names are company / SubProvider names
/// (`AGENTS.md` § 7.1), never harness names. The three controls — used or
/// remaining, cards or table, masked accounts — are display preferences in
/// `AppSettings.usagePage`, written only when one is clicked. The clock that
/// moves the countdowns is this section's own, a minute apart, and it only
/// runs while the section is built (the page's stack is lazy).
struct UsageQuotaSection: View {
    let density: Theme.Density

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var quotaService: QuotaService

    private var page: UsagePageSettings { settingsStore.settings.usagePage }
    private var mode: DisplayMode { page.displayMode(appDefault: settingsStore.displayMode) }

    var body: some View {
        let accounts = self.accounts
        CardShell(density: density, spacing: 10) {
            UsageCardHeader(density: density, title: L10n.Workbench.Usage.Quota.title) {
                HStack(spacing: 8) {
                    UsagePillPicker(
                        options: DisplayMode.allCases,
                        title: \.label,
                        selection: Binding(
                            get: { mode },
                            set: { value in
                                guard value != mode else { return }
                                settingsStore.settings.usagePage.quotaDisplayMode = value
                            }
                        ),
                        accessibilityLabel: L10n.Workbench.Usage.Quota.modeLabel
                    )
                    UsagePillPicker(
                        options: UsageQuotaLayout.allCases,
                        title: { $0 == .cards ? L10n.Workbench.Usage.Quota.cards : L10n.Settings.Eink.Preset.table },
                        selection: Binding(
                            get: { page.quotaLayout },
                            set: { value in
                                guard value != page.quotaLayout else { return }
                                settingsStore.settings.usagePage.quotaLayout = value
                            }
                        ),
                        accessibilityLabel: L10n.Workbench.Usage.Quota.layoutLabel
                    )
                    Toggle(L10n.Workbench.Usage.Quota.mask, isOn: Binding(
                        get: { page.masksAccountNames },
                        set: { value in
                            guard value != page.masksAccountNames else { return }
                            settingsStore.settings.usagePage.masksAccountNames = value
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
                    .help(L10n.Workbench.Usage.Quota.maskHelp)
                }
            }
            if accounts.isEmpty {
                UsageEmptyMessage(density: density, text: L10n.Workbench.Usage.Quota.empty, systemImage: "gauge.with.dots.needle.33percent")
            } else {
                StableClock(interval: 60) { now in
                    if page.quotaLayout == .table {
                        table(accounts, now: now)
                    } else {
                        cards(accounts, now: now)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: Data

    /// Accounts with at least one window, in the popover's provider order.
    private var accounts: [UsageQuotaTable.Account] {
        var out: [UsageQuotaTable.Account] = []
        for tool in ToolType.dedicatedCardProviders where settingsStore.displayVisibility.showsCompany(of: tool) {
            let list = environment.accountStore.accounts(for: tool)
            for account in list {
                guard let quota = environment.displayedQuota(accountID: account.id), !quota.buckets.isEmpty else { continue }
                out.append(UsageQuotaTable.Account(
                    tool: tool,
                    accountId: account.id,
                    label: account.displayLabel,
                    plan: settingsStore.settings.planBadgeLabel(for: tool, quotaPlan: quota.plan),
                    buckets: quota.buckets
                ))
            }
        }
        // The X Subscription pool once, not once per account that reads it.
        return UsageQuotaTable.foldingSharedPool(
            out,
            pool: settingsStore.displayVisibility.showsQuota(.grok) ? SharedPoolSummary.resolve(environment: environment) : nil,
            grokAccountId: environment.account(for: .grok)?.id,
            cursorAccountId: environment.account(for: .cursor)?.id,
            subsumesCursorAccount: environment.isXSubscriptionUnified
        )
    }

    // MARK: Cards

    private func cards(_ accounts: [UsageQuotaTable.Account], now: Date) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 260), spacing: 12, alignment: .top)],
            alignment: .leading,
            spacing: 12
        ) {
            ForEach(accounts, id: \.accountId) { account in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Theme.providerAccent(for: account.tool))
                            .frame(width: 6, height: 6)
                        Text(account.name)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        if let plan = account.plan {
                            Text(plan)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if let label = UsageAccountLabel.display(account.label, masked: page.masksAccountNames) {
                            Text(label)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    let split = QuotaBucketGroups.split(account.buckets, title: QuotaGroupLabelLocalizer.display)
                    ForEach(split.primary) { bucket in
                        ProviderBucketRow(
                            tool: account.tool, accountId: account.accountId, bucket: bucket,
                            mode: mode, density: density, now: now
                        )
                    }
                    ForEach(split.groups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.title)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .textCase(.uppercase)
                                .tracking(0.4)
                                .lineLimit(1)
                            ForEach(group.buckets) { bucket in
                                ProviderBucketRow(
                                    tool: account.tool, accountId: account.accountId, bucket: bucket,
                                    mode: mode, density: density, now: now
                                )
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
            }
        }
    }

    // MARK: Table

    private func table(_ accounts: [UsageQuotaTable.Account], now: Date) -> some View {
        let rows = UsageQuotaTable.rows(
            accounts, mode: mode, masked: page.masksAccountNames,
            groupTitle: QuotaGroupLabelLocalizer.display
        )
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(L10n.Common.provider).frame(width: 130, alignment: .leading)
                Text(L10n.Workbench.Usage.Quota.Column.account).frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.Workbench.Usage.Quota.Column.window).frame(width: 150, alignment: .leading)
                Text(mode.label).frame(width: 110, alignment: .trailing)
                Text(L10n.Workbench.Usage.Quota.Column.resets).frame(width: 90, alignment: .trailing)
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    HStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Theme.providerAccent(for: row.tool))
                                .frame(width: 6, height: 6)
                            Text(row.providerName).lineLimit(1)
                        }
                        .frame(width: 130, alignment: .leading)
                        Text(row.accountLabel ?? "—")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(windowTitle(row))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(width: 150, alignment: .leading)
                            .help(windowTitle(row))
                        amountCell(row)
                            .frame(width: 110, alignment: .trailing)
                        resetCell(row, now: now)
                            .frame(width: 90, alignment: .trailing)
                    }
                    .font(.system(size: 11, design: .rounded).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    /// The window with its group, so Claude's per-model "Weekly" rows read
    /// "Sonnet · Weekly" rather than four identical "Weekly"s.
    private func windowTitle(_ row: UsageQuotaTableRow) -> String {
        let window = QuotaGroupLabelLocalizer.display(row.bucketTitle)
        guard let group = row.groupTitle, !group.isEmpty, group != window else { return window }
        return "\(group) · \(window)"
    }

    @ViewBuilder
    private func amountCell(_ row: UsageQuotaTableRow) -> some View {
        switch row.amount {
        case .percent(let percent):
            HStack(spacing: 6) {
                UsageShareBar(
                    fraction: percent / 100,
                    tint: Theme.barColor(percent: percent, mode: mode),
                    height: 5
                )
                .frame(width: 54)
                Text(L10n.Common.percent(value: Int(percent.rounded())))
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.barColor(percent: percent, mode: mode))
            }
        case let .count(value, side, partial, estimated):
            let number = (estimated ? "≈" : "") + AppLocale.number(value)
            let base = side == .used ? PendingCatalogCopy.quotaCountUsed(count: number) : PendingCatalogCopy.quotaCountLeft(count: number)
            Text(partial ? "\(base) · \(L10n.Workbench.Usage.Quota.countPartial)" : base)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .help(L10n.Workbench.Usage.Quota.countHelp)
        case .unknown:
            Text(L10n.Workbench.Usage.Quota.unknown)
                .foregroundStyle(.tertiary)
                .help(L10n.Workbench.Usage.Quota.countHelp)
        }
    }

    @ViewBuilder
    private func resetCell(_ row: UsageQuotaTableRow, now: Date) -> some View {
        if row.notStarted {
            Text(L10n.Quota.Window.notStarted)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .help(L10n.Quota.Window.notStartedHelp)
        } else {
            Text(row.resetAt.flatMap { ResetCountdownFormatter.string(from: $0, now: now) } ?? "—")
                .foregroundStyle(.secondary)
        }
    }
}
