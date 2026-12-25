import SwiftUI
import VibeBarCore

/// Shared by wallet-only balances and the credit rows in Misc Providers.
struct CreditAmountRow: View {
    let label: String
    let value: String
    let density: Theme.Density
    var isCompact = false
    var isWarning = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(isWarning ? Color.orange : Color.primary)
        }
        .font(.system(size: density.bucketTitleFontSize - (isCompact ? 2 : 1)))
    }
}

/// Once per account. Recurring allowances travel with their quota buckets.
struct SubscriptionCreditRows: View {
    let quota: AccountQuota
    let density: Theme.Density
    let now: Date
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if let credits = quota.apiCredits {
            APICreditRows(credits: credits, density: density)
        }
        if !settingsStore.settings.costData.privacyModeEnabled,
           let extras = quota.providerExtras, extras.tool == quota.tool {
            switch (quota.tool, extras.subscriptionCredits) {
            case (.codex, .codex(let balance)):
                CreditAmountRow(label: SourceSwitchCopy.subscriptionCredits,
                                value: credits(balance),
                                density: density)
            case (.claude, .claude(let prepaid, let promotions)):
                if let cloud = promotions.first(where: { $0.kind == .cloud && $0.isCurrent(at: now) }) {
                    CreditAmountRow(label: "Claude Cloud", value: usd(cloud.remainingUSD) + " / " + usd(cloud.limitUSD),
                                    density: density)
                    if let expiry = cloud.expiresAt {
                        Text(L10n.Quota.ResetCredits.expiresAt(when: AppLocale.string(expiry, template: "MMMdHHmm")))
                            .font(.system(size: density.resetCountdownFontSize))
                            .foregroundStyle(.secondary)
                    }
                }
                switch prepaid {
                case .available(let balance):
                    prepaidRow(balance)
                case .empty:
                    prepaidRow(0)
                case .unread(let reason, let last?):
                    prepaidRow(last.usd)
                    Text(L10n.Quota.Freshness.staleUpdatedAgo(
                        age: QuotaFreshnessLabel.compactAge(max(0, now.timeIntervalSince(last.readAt)))))
                        .font(.system(size: density.resetCountdownFontSize))
                        .foregroundStyle(.secondary)
                    if let failure = reason.failureText { failureLine(failure) }
                case .unread(let reason, nil):
                    if let failure = reason.failureText {
                        HStack(alignment: .firstTextBaseline) {
                            Text(SourceSwitchCopy.subscriptionCredits)
                                .font(.system(size: density.bucketTitleFontSize - 1))
                            Spacer(minLength: 8)
                            failureLine(failure).multilineTextAlignment(.trailing)
                        }
                    }
                }
            default:
                EmptyView()
            }
            if quota.tool == .claude, extras.extraUsageEnabled, let spend = extras.extraUsageSpendUSD {
                let cap = extras.extraUsageLimitUSD.map { " / " + usd($0) } ?? ""
                CreditAmountRow(label: L10n.Quota.Misc.monthlyCreditsUsed, value: usd(spend) + cap, density: density)
            }
        }
    }
}

private extension SubscriptionCreditRows {
    /// An empty wallet has no currency, so its 0 is drawn plain.
    func prepaidRow(_ balance: Double) -> some View {
        CreditAmountRow(label: SourceSwitchCopy.subscriptionCredits,
                        value: balance > 0 ? usd(balance) : credits(0), density: density)
    }

    /// The usage windows did refresh, so the failure stays beside the one
    /// figure it concerns, in the wording of the card's own error line.
    func failureLine(_ reason: String) -> some View {
        Text(L10n.Quota.Update.failed(reason: reason))
            .font(.system(size: density.subtitleFontSize))
            .foregroundStyle(.orange)
    }
}

/// "Remaining / total" under a quota bar, for a bucket whose provider reports
/// absolute figures; nothing for a percentage-only one. The sentence
/// is derived on each draw (`QuotaAmountText`), so it follows the language.
struct QuotaAmountCaption: View {
    let bucket: QuotaBucket
    let mode: DisplayMode
    let fontSize: CGFloat
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if let caption = QuotaAmountText.caption(
            for: bucket, mode: mode,
            hidesMoney: settingsStore.settings.costData.privacyModeEnabled
        ) {
            Text(caption)
                .font(.system(size: fontSize).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

/// The provider's actual dollar figures occupy the usual secondary caption.
struct QuotaCreditCaption: View {
    let accountId: String?
    let bucket: QuotaBucket
    let mode: DisplayMode
    let now: Date
    let fontSize: CGFloat
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var quotaService: QuotaService

    var body: some View {
        if !settingsStore.settings.costData.privacyModeEnabled, let accountId,
           let quota = quotaService.cachedQuota(for: accountId),
           let credit = settingsStore.displayVisibility.project(quota).providerExtras?.subscriptionCredits?
               .promotion(for: bucket, at: now) {
            HStack(spacing: 4) {
                if let amount = credit.amount {
                    Text(QuotaAmountText.text(amount, mode: mode))
                }
                if bucket.resetAt == nil, let expiry = credit.expiresAt {
                    Text(L10n.Quota.ResetCredits.expiresAt(when: AppLocale.string(expiry, template: "MMMdHHmm")))
                }
            }
            .font(.system(size: fontSize).monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private func credits(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...2)).locale(AppLocale.current))
}

private func usd(_ value: Double) -> String {
    AppLocale.currency(value, code: "USD")
}
