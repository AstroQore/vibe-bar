import SwiftUI
import VibeBarCore

/// Render once per source account. These amounts never enter window forecasts.
struct SubscriptionCreditRows: View {
    let quota: AccountQuota
    let mode: DisplayMode
    let density: Theme.Density
    let now: Date
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        if !settingsStore.settings.costData.privacyModeEnabled,
           let extras = quota.providerExtras, extras.tool == quota.tool {
            switch (quota.tool, extras.subscriptionCredits) {
            case (.codex, .codex(let balance)):
                amount("Codex · " + L10n.Quota.Misc.creditBalance,
                       balance.formatted(.number.precision(.fractionLength(0...2)).locale(AppLocale.current)))
            case (.claude, .claude(let prepaid, let promotions)):
                ForEach(SubscriptionCredits.currentPromotions(promotions, at: now), id: \.kind) { promo in
                    promotion(promo)
                }
                if let prepaid {
                    amount(L10n.Quota.Misc.creditBalance, usd(prepaid))
                }
            default:
                EmptyView()
            }
            if quota.tool == .claude, extras.extraUsageEnabled, let spend = extras.extraUsageSpendUSD {
                let cap = extras.extraUsageLimitUSD.map { " / " + usd($0) } ?? ""
                amount(L10n.Quota.Misc.monthlyCreditsUsed, usd(spend) + cap)
            }
        }
    }

    private func usd(_ value: Double) -> String {
        value.formatted(.currency(code: "USD").locale(AppLocale.current))
    }

    private func amount(_ title: String, _ value: String, exhausted: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(title)
                .font(.system(size: density.bucketTitleFontSize, weight: .semibold))
            Spacer(minLength: 2)
            Text(value)
                .font(.system(size: density.bucketTitleFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(exhausted ? Color.red : Color.primary)
                .lineLimit(1).minimumScaleFactor(0.8)
                .layoutPriority(1)
        }
    }

    private func promotion(_ promo: SubscriptionCredits.Promotion) -> some View {
        let title = switch promo.kind {
        case .duetWeekly: "Claude Duet · " + L10n.Quota.Group.weeklyCredits
        case .duetDaily: "↳ " + L10n.Usage.Filters.range24h
        case .cloud: "Claude Cloud"
        }
        let remaining = mode == .remaining
        let figure = remaining ? promo.remainingUSD : promo.limitUSD - promo.remainingUSD
        let caption = remaining ? L10n.Quota.Mode.remaining : L10n.Quota.Mode.used
        return VStack(alignment: .leading, spacing: 4) {
            amount(title, caption + " · " + usd(figure) + " / " + usd(promo.limitUSD),
                   exhausted: promo.remainingUSD == 0)
            QuotaBarShape(percent: figure / promo.limitUSD * 100, mode: mode, height: 6)
            Group {
                if let expiry = promo.expiresAt, expiry <= (promo.resetsAt ?? .distantFuture) {
                    Text(L10n.Quota.ResetCredits.expiresAt(when: AppLocale.string(expiry, template: "MMMdHHmm")))
                } else if let reset = promo.resetsAt,
                          let time = ResetCountdownFormatter.stringWithAbsoluteTime(from: reset, now: now) {
                    Text(L10n.Quota.Reset.in(when: time))
                }
            }
            .font(.system(size: density.resetCountdownFontSize).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.leading, promo.kind == .duetDaily ? 12 : 0)
    }
}
