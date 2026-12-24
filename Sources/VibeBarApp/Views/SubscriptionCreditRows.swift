import SwiftUI
import VibeBarCore

/// Shared by wallet-only balances and the credit rows in Misc Providers.
struct CreditAmountRow: View {
    let label: String
    let value: String
    let density: Theme.Density
    var isCompact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
                .fontWeight(.semibold)
                .monospacedDigit()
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
        if !settingsStore.settings.costData.privacyModeEnabled,
           let extras = quota.providerExtras, extras.tool == quota.tool {
            switch (quota.tool, extras.subscriptionCredits) {
            case (.codex, .codex(let balance)):
                CreditAmountRow(label: L10n.Quota.Misc.creditBalance,
                                value: balance.formatted(.number.precision(.fractionLength(0...2)).locale(AppLocale.current)),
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
                if let prepaid {
                    CreditAmountRow(label: L10n.Quota.Misc.creditBalance, value: usd(prepaid), density: density)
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

/// "Remaining / total" under a quota bar, for a bucket whose provider reports
/// absolute figures; nothing for a percentage-only one. The sentence is
/// prepared when the reading is stored (`QuotaAmountText`).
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
           case let .claude(_, promotions) = quotaService.cachedQuota(for: accountId)?.providerExtras?.subscriptionCredits,
           let credit = SubscriptionCredits.currentPromotions(promotions, at: now)
               .first(where: { $0.matches(bucket) }) {
            HStack(spacing: 4) {
                if let amount = QuotaAmount(remaining: credit.remainingUSD, limit: credit.limitUSD, currencyCode: "USD") {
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

private func usd(_ value: Double) -> String {
    AppLocale.currency(value, code: "USD")
}
