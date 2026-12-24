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
                    CreditAmountRow(label: L10n.Quota.Misc.creditBalance, value: usd(balance), density: density)
                case .empty:
                    CreditAmountRow(label: L10n.Quota.Misc.creditBalance, value: credits(0), density: density)
                case .unread(let reason):
                    if let error = reason.error {
                        unreadRow(error)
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
    /// The usage windows did refresh, so the failure stays beside the one
    /// figure it concerns, in the wording of the card's own error line.
    func unreadRow(_ error: QuotaError) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(L10n.Quota.Misc.creditBalance)
                .font(.system(size: density.bucketTitleFontSize - 1))
            Spacer(minLength: 8)
            Text(L10n.Quota.Update.failed(reason: error.userFacingMessage))
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.orange)
                .multilineTextAlignment(.trailing)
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
            let remaining = mode == .remaining
            let figure = remaining ? credit.remainingUSD : credit.limitUSD - credit.remainingUSD
            let label = remaining ? L10n.Quota.Mode.remaining : L10n.Quota.Mode.used
            HStack(spacing: 4) {
                Text(usd(figure) + " / " + usd(credit.limitUSD))
                Text(label)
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
    value.formatted(.currency(code: "USD").locale(AppLocale.current))
}
