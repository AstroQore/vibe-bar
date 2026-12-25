import SwiftUI
import VibeBarCore

struct APICreditRows: View {
    let credits: APICredits
    let density: Theme.Density
    var isCompact = false

    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var reading: APICreditDisplayCache.Reading?
    @State private var expanded = false

    private struct RefreshKey: Equatable {
        let credits: APICredits
        let locale: Locale
    }

    var body: some View {
        let locale = AppLocale.current
        VStack(alignment: .leading, spacing: max(4, density.bucketRowSpacing - 2)) {
            if let reading {
                let hidesMoney = settingsStore.settings.costData.privacyModeEnabled
                let rows = reading.displayed(hidesMoney: hidesMoney)
                if !hidesMoney, reading.rows.isEmpty, credits.source == .consoleSession {
                    caption(L10n.Common.noData)
                }
                let wallets = rows.wallets(expanded: expanded)
                ForEach(wallets) { wallet in
                    if wallet.id != wallets.first?.id { Divider().opacity(0.4) }
                    VStack(alignment: .leading, spacing: max(4, density.bucketRowSpacing - 2)) {
                        ForEach(wallet.rows) { row in
                            creditRow(row, hidesMoney: hidesMoney)
                        }
                    }
                }
                if !rows.more.isEmpty {
                    Button(expanded ? L10n.Workbench.Sessions.Message.showLess : L10n.Quota.Grant.more(count: rows.more.count)) {
                        expanded.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: density.resetCountdownFontSize))
                }
            }
        }
        .task(id: RefreshKey(credits: credits, locale: locale)) { await updateRows(locale: locale) }
    }

    @ViewBuilder
    private func creditRow(_ row: APICreditDisplayCache.Row, hidesMoney: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let percent = row.percent(for: settingsStore.displayMode) {
                grantBar(row, percent: percent, hidesMoney: hidesMoney)
            } else {
                CreditAmountRow(label: title(for: row), value: row.amount,
                                density: density, isCompact: isCompact, isWarning: row.model.expiresSoon)
                if let paid = row.paid, let granted = row.granted {
                    caption(L10n.Quota.Wallet.parts(paid: paid, granted: granted))
                }
                if let expiry = row.expiry {
                    caption(L10n.Quota.ResetCredits.expiresAt(when: expiry),
                            color: row.model.expiresSoon ? .orange : .secondary)
                }
                if row.model.isPending { caption(L10n.Quota.Window.notStartedShort) }
            }
        }
    }

    private func grantBar(_ row: APICreditDisplayCache.Row, percent: Double, hidesMoney: Bool) -> some View {
        let mode = settingsStore.displayMode
        let wholePercent = row.wholePercent(for: mode)
        let percentLabel = mode == .remaining
            ? L10n.Quota.remainingPercent(percent: wholePercent)
            : L10n.Quota.usedPercent(percent: wholePercent)
        return VStack(alignment: .leading, spacing: 3) {
            CreditAmountRow(
                label: title(for: row), value: percentLabel,
                density: density, isCompact: isCompact
            )
            if let forecast = row.forecast {
                ForecastQuotaBar(
                    percent: percent, mode: mode, timePacePercent: nil,
                    forecastProjection: forecast.projection(for: mode),
                    forecastColor: QuotaForecastPalette.color(for: forecast.runsOutBeforeExpiry ? .atRisk : .enough),
                    height: density.bucketBarHeight
                )
            } else {
                QuotaBarShape(percent: percent, mode: mode, height: density.bucketBarHeight)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !hidesMoney, let total = row.total {
                    let amount = L10n.Quota.Amount.remaining(amount: row.amount, total: total)
                    detailCaption(amount)
                        .layoutPriority(1)
                }
                Spacer(minLength: 0)
                if let expiry = row.expiry {
                    let full = L10n.Quota.ResetCredits.expiresAt(when: expiry)
                    let label = row.compactExpiry.map { L10n.Quota.ResetCredits.expiresAt(when: $0) } ?? expiry
                    caption(label, color: row.model.expiresSoon ? .orange : .secondary)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                        .help(full)
                        .accessibilityLabel(Text(full))
                }
            }
            if let forecast = row.forecast {
                detailCaption(forecastLabel(forecast, hidesMoney: hidesMoney),
                        color: QuotaForecastPalette.color(for: forecast.runsOutBeforeExpiry ? .atRisk : .enough))
            } else if row.model.isPending {
                caption(L10n.Quota.Window.notStartedShort)
            } else if row.expiry != nil {
                detailCaption(row.model.canTrackForecast
                        ? L10n.Quota.Grant.Forecast.collecting
                        : L10n.Quota.Forecast.Metric.unavailable)
            }
        }
    }

    private func forecastLabel(_ forecast: APICreditDisplayCache.Forecast, hidesMoney: Bool) -> String {
        if forecast.runsOutBeforeExpiry {
            return forecast.runsOutDate.map { L10n.Quota.Grant.Forecast.runsOutOn(date: $0) }
                ?? L10n.Quota.Grant.Forecast.runsOut
        }
        return L10n.Quota.Grant.Forecast.remaining(
            remaining: hidesMoney ? forecast.remainingPercent : forecast.remaining
        )
    }

    private func detailCaption(_ value: String, color: Color = .secondary) -> some View {
        caption(value, color: color)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .help(value)
    }

    private func caption(_ value: String, color: Color = .secondary) -> Text {
        Text(value)
            .font(.system(size: density.resetCountdownFontSize).monospacedDigit())
            .foregroundColor(color)
    }

    private func title(for row: APICreditDisplayCache.Row) -> String {
        let label = row.model.grant?.kind.localizedTitle ?? L10n.Quota.Wallet.apiBalance
        guard let number = row.walletNumber else { return label }
        return L10n.Workbench.Usage.Quota.Column.account + " " + number + " · " + label
    }

    private func updateRows(locale: Locale) async {
        while !Task.isCancelled {
            let updated = await APICreditDisplayCache.shared.preparedReading(for: credits, locale: locale, now: Date())
            guard !Task.isCancelled else { return }
            if reading !== updated { reading = updated }
            guard let nextChange = updated.nextChangeAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextChange.timeIntervalSinceNow)))
            } catch {
                return
            }
        }
    }
}
