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
                ForEach(rows.initial) { row in
                    creditRow(row, hidesMoney: hidesMoney)
                }
                if expanded {
                    ForEach(rows.more) { row in
                        creditRow(row, hidesMoney: hidesMoney)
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
                    caption(L10n.Quota.ResetCredits.expiresAt(when: expiry))
                }
                if row.model.isPending { caption(L10n.Quota.Window.notStartedShort) }
            }
        }
    }

    private func grantBar(_ row: APICreditDisplayCache.Row, percent: Double, hidesMoney: Bool) -> some View {
        let mode = settingsStore.displayMode
        return VStack(alignment: .leading, spacing: 3) {
            CreditAmountRow(
                label: title(for: row), value: L10n.Common.percent(value: row.wholePercent(for: mode)),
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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { grantDetails(row, hidesMoney: hidesMoney) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 2) { grantDetails(row, hidesMoney: hidesMoney) }
            }
            if let forecast = row.forecast {
                caption(APICreditCopy.forecast(forecast, hidesMoney: hidesMoney),
                        color: QuotaForecastPalette.color(for: forecast.runsOutBeforeExpiry ? .atRisk : .enough))
            } else if row.model.isPending {
                caption(L10n.Quota.Window.notStartedShort)
            } else if row.expiry != nil {
                caption(row.model.canTrackForecast
                        ? L10n.Quota.Forecast.Confidence.learning
                        : L10n.Quota.Forecast.Metric.unavailable)
            }
        }
    }

    @ViewBuilder
    private func grantDetails(_ row: APICreditDisplayCache.Row, hidesMoney: Bool) -> some View {
        if !hidesMoney, let total = row.total {
            caption(L10n.Quota.Amount.remaining(amount: row.amount, total: total))
        }
        if let expiry = row.expiry {
            caption(L10n.Quota.ResetCredits.expiresAt(when: expiry),
                    color: row.model.expiresSoon ? .orange : .secondary)
        }
    }

    private func caption(_ value: String, color: Color = .secondary) -> Text {
        Text(value)
            .font(.system(size: density.resetCountdownFontSize).monospacedDigit())
            .foregroundColor(color)
    }

    private func title(for row: APICreditDisplayCache.Row) -> String {
        let label = row.model.grant.map { APICreditCopy.title(for: $0.kind) } ?? L10n.Quota.Wallet.apiBalance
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
