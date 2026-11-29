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
            UsageCardHeader(density: density, title: UsagePageStrings.quotaTitle) {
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
                        accessibilityLabel: UsagePageStrings.quotaModeLabel
                    )
                    UsagePillPicker(
                        options: UsageQuotaLayout.allCases,
                        title: { $0 == .cards ? UsagePageStrings.quotaCards : UsagePageStrings.quotaTable },
                        selection: Binding(
                            get: { page.quotaLayout },
                            set: { value in
                                guard value != page.quotaLayout else { return }
                                settingsStore.settings.usagePage.quotaLayout = value
                            }
                        ),
                        accessibilityLabel: UsagePageStrings.quotaLayoutLabel
                    )
                    Toggle(UsagePageStrings.quotaMask, isOn: Binding(
                        get: { page.masksAccountNames },
                        set: { value in
                            guard value != page.masksAccountNames else { return }
                            settingsStore.settings.usagePage.masksAccountNames = value
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
                    .help(UsagePageStrings.quotaMaskHelp)
                }
            }
            if accounts.isEmpty {
                UsageEmptyMessage(density: density, text: UsagePageStrings.quotaEmpty, systemImage: "gauge.with.dots.needle.33percent")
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
        for tool in ToolType.dedicatedCardProviders {
            let list = environment.accountStore.accounts(for: tool)
            for account in list {
                guard let quota = quotaService.cachedQuota(for: account.id), !quota.buckets.isEmpty else { continue }
                out.append(UsageQuotaTable.Account(
                    tool: tool,
                    accountId: account.id,
                    label: account.displayLabel,
                    plan: settingsStore.settings.planBadgeLabel(for: tool, quotaPlan: quota.plan),
                    buckets: quota.buckets
                ))
            }
        }
        return out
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
                        Text(account.tool.displayName)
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
                    ForEach(account.buckets) { bucket in
                        ProviderBucketRow(
                            tool: account.tool, accountId: account.accountId, bucket: bucket,
                            mode: mode, density: density, now: now
                        )
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
            }
        }
    }

    // MARK: Table

    private func table(_ accounts: [UsageQuotaTable.Account], now: Date) -> some View {
        let rows = UsageQuotaTable.rows(accounts, mode: mode, masked: page.masksAccountNames)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(L10n.Common.provider).frame(width: 130, alignment: .leading)
                Text(UsagePageStrings.quotaColumnAccount).frame(maxWidth: .infinity, alignment: .leading)
                Text(UsagePageStrings.quotaColumnWindow).frame(width: 150, alignment: .leading)
                Text(mode.label).frame(width: 110, alignment: .trailing)
                Text(UsagePageStrings.quotaColumnResets).frame(width: 90, alignment: .trailing)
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
                            Text(row.tool.displayName).lineLimit(1)
                        }
                        .frame(width: 130, alignment: .leading)
                        Text(row.accountLabel ?? "—")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(QuotaGroupLabelLocalizer.display(row.bucketTitle))
                            .lineLimit(1)
                            .frame(width: 150, alignment: .leading)
                        HStack(spacing: 6) {
                            UsageShareBar(
                                fraction: row.shownPercent / 100,
                                tint: Theme.barColor(percent: row.shownPercent, mode: mode),
                                height: 5
                            )
                            .frame(width: 54)
                            Text(L10n.Common.percent(value: Int(row.shownPercent.rounded())))
                                .fontWeight(.semibold)
                                .foregroundStyle(Theme.barColor(percent: row.shownPercent, mode: mode))
                        }
                        .frame(width: 110, alignment: .trailing)
                        Text(row.resetAt.flatMap { ResetCountdownFormatter.string(from: $0, now: now) } ?? "—")
                            .foregroundStyle(.secondary)
                            .frame(width: 90, alignment: .trailing)
                    }
                    .font(.system(size: 11, design: .rounded).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
    }
}
