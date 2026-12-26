import SwiftUI
import VibeBarCore

/// The balances that travel with a subscription's quota, once per account:
/// the subscription's own credits, then any API balance read with it.
/// Recurring allowances travel with their quota buckets.
struct SubscriptionCreditRows<Row: View>: View {
    let quota: AccountQuota
    let density: Theme.Density
    let now: Date
    /// Off when no quota row stands above these.
    var showsFirstSeparator = true
    /// The card's own quota row, for a credit with a total.
    @ViewBuilder let row: (CreditQuotaRow) -> Row
    @EnvironmentObject private var settingsStore: SettingsStore

    private enum Line {
        case amount(label: String, value: String)
        case quota(CreditQuotaRow)
        case note(String)
        case failure(String)
    }

    var body: some View {
        let lines = subscriptionLines
        if !lines.isEmpty {
            QuotaGroupSection(title: L10n.Quota.Credits.subscription, density: density,
                              showsSeparator: showsFirstSeparator, parentSpacing: density.cardSpacing) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    switch line {
                    case let .amount(label, value):
                        CreditAmountRow(label: label, value: value, density: density)
                    case .quota(let credit):
                        row(credit)
                    case .note(let text):
                        CreditCaption(text: text, density: density)
                    case .failure(let reason):
                        // The usage windows did refresh, so the failure stays
                        // beside the one figure it concerns, in the wording of
                        // the card's own error line.
                        Text(L10n.Quota.Update.failed(reason: reason))
                            .font(.system(size: density.subtitleFontSize))
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        if let credits = quota.apiCredits {
            APICreditGroups(credits: credits, density: density, tracksForecast: true,
                            showsFirstSeparator: showsFirstSeparator || !lines.isEmpty,
                            parentSpacing: density.cardSpacing, now: now, row: row)
        }
    }

    /// A handful of lines from values already in hand; an empty list draws no
    /// heading.
    private var subscriptionLines: [Line] {
        guard let extras = quota.providerExtras, extras.tool == quota.tool else { return [] }
        let hidesMoney = settingsStore.settings.costData.privacyModeEnabled
        var lines: [Line] = []
        switch (quota.tool, extras.subscriptionCredits) {
        case (.codex, .codex(let balance)):
            if !hidesMoney { lines.append(balanceLine(credits(balance))) }
        case (.claude, .claude(let prepaid, let promotions)):
            if !hidesMoney { lines += prepaidLines(prepaid) }
            if let cloud = promotions.first(where: { $0.kind == .cloud && $0.isCurrent(at: now) }),
               let credit = CreditQuotaRow(cloud: cloud) {
                lines.append(.quota(credit))
            }
        default:
            break
        }
        if !hidesMoney, quota.tool == .claude, extras.extraUsageEnabled, let spend = extras.extraUsageSpendUSD {
            let cap = extras.extraUsageLimitUSD.map { " / " + usd($0) } ?? ""
            lines.append(.amount(label: L10n.Quota.Misc.monthlyCreditsUsed, value: usd(spend) + cap))
        }
        return lines
    }

    private func balanceLine(_ value: String) -> Line {
        .amount(label: L10n.Quota.Misc.creditBalance, value: value)
    }

    private func prepaidLines(_ prepaid: PrepaidCredits) -> [Line] {
        // An empty wallet has no currency, so its 0 is drawn plain.
        func balance(_ value: Double) -> Line { balanceLine(value > 0 ? usd(value) : credits(0)) }
        switch prepaid {
        case .available(let value):
            return [balance(value)]
        case .empty:
            return [balance(0)]
        case .unread(let reason, let last):
            var lines: [Line] = []
            if let last {
                lines = [balance(last.usd), .note(L10n.Quota.Freshness.staleUpdatedAgo(
                    age: QuotaFreshnessLabel.compactAge(max(0, now.timeIntervalSince(last.readAt)))))]
            }
            return lines + (reason.failureText.map { [.failure($0)] } ?? [])
        }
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
