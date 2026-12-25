import Foundation

/// Shares formatted values and projected rows across cards. Localized
/// sentences are assembled by the view from these cached values.
@MainActor
package final class APICreditDisplayCache {
    package struct Row: Identifiable {
        package let model: APICreditCardProjection.Row
        package var id: String { model.id }
        package let amount: String
        package let total: String?
        package let expiry: String?
        package let compactExpiry: String?
        package let walletNumber: String?
        package let paid: String?
        package let granted: String?
        package let remainingPercent: Double?
        let wholeRemainingPercent: Int
        let wholeUsedPercent: Int
        package let forecast: Forecast?

        package func wholePercent(for mode: DisplayMode) -> Int {
            mode == .remaining ? wholeRemainingPercent : wholeUsedPercent
        }

        package func percent(for mode: DisplayMode) -> Double? {
            remainingPercent.map { mode == .remaining ? $0 : 100 - $0 }
        }
    }

    package struct Forecast {
        package let remaining: String
        package let remainingPercent: String
        package let runsOutBeforeExpiry: Bool
        package let runsOutDate: String?
        let used: QuotaForecastBarProjection
        let left: QuotaForecastBarProjection

        package func projection(for mode: DisplayMode) -> QuotaForecastBarProjection {
            mode == .remaining ? left : used
        }
    }

    package final class Reading {
        package let rows: [APICreditCardProjection.Row]
        package let nextChangeAt: Date?
        private let regular: Rows
        private let privateRows: Rows

        package func displayed(hidesMoney: Bool) -> Rows {
            hidesMoney ? privateRows : regular
        }

        fileprivate init(
            projection: APICreditCardProjection, forecasts: [String: APICreditForecast],
            locale: Locale, now: Date, nextChangeAt: Date?
        ) {
            rows = projection.rows
            self.nextChangeAt = nextChangeAt
            let style = Decimal.FormatStyle.number.precision(.fractionLength(0...9)).locale(locale)
            let estimateStyle = style.precision(.fractionLength(0...2))
            let units = Set(rows.map(\.unit)).subtracting(["credits"])
            let currencyStyles = Dictionary(uniqueKeysWithValues: units.map { unit in
                let formatter = NumberFormatter()
                formatter.locale = locale
                formatter.numberStyle = .currency
                formatter.currencyCode = unit
                return (unit, style.precision(.fractionLength(formatter.maximumFractionDigits)))
            })
            let dateStyle = Date.FormatStyle(locale: locale).year().month(.abbreviated).day()
            let compactDateStyle = Date.FormatStyle(locale: locale).month(.abbreviated).day()
            let percentStyle = FloatingPointFormatStyle<Double>.Percent(locale: locale).precision(.fractionLength(0))
            let numberStyle = IntegerFormatStyle<Int>.number.locale(locale)
            let formatted = rows.map { model in
                func amount(_ value: Decimal, style: Decimal.FormatStyle) -> String {
                    guard let currencyStyle = currencyStyles[model.unit] else { return value.formatted(style) }
                    return value.formatted(currencyStyle) + " " + model.unit
                }
                let expiry = model.grant?.expiresAt
                let limit = model.limit
                let remainingPercent = limit.map { limit in
                    let balance = NSDecimalNumber(decimal: min(limit, max(0, model.amount))).doubleValue
                    return 100 * balance / NSDecimalNumber(decimal: limit).doubleValue
                }
                let forecast = model.grant.flatMap { forecasts[$0.id] }.map { forecast in
                    let projected = min(100, max(0, forecast.usedPercentAtExpiry))
                    func bar(_ mode: DisplayMode) -> QuotaForecastBarProjection {
                        QuotaForecastBarProjection(
                            projectedUsedLowerPercent: projected, projectedUsedUpperPercent: projected,
                            projectedUsedMedianPercent: projected, displayMode: mode
                        )
                    }
                    return Forecast(
                        remaining: amount(forecast.remainingAtExpiry, style: estimateStyle),
                        remainingPercent: ((100 - projected) / 100).formatted(percentStyle),
                        runsOutBeforeExpiry: forecast.runsOutBeforeExpiry,
                        runsOutDate: forecast.runsOutAt?.formatted(dateStyle),
                        used: bar(.used), left: bar(.remaining)
                    )
                }
                return Row(model: model, amount: amount(model.amount, style: style), total: limit.map { amount($0, style: style) },
                           expiry: expiry?.formatted(dateStyle),
                           compactExpiry: expiry.flatMap {
                               guard dateStyle.calendar.isDate($0, equalTo: now, toGranularity: .year) else {
                                   return nil
                               }
                               return $0.formatted(compactDateStyle)
                           },
                           walletNumber: model.walletNumber?.formatted(numberStyle),
                           paid: model.breakdown.map { amount($0.paid, style: style) },
                           granted: model.breakdown.map { amount($0.granted, style: style) },
                           remainingPercent: remainingPercent,
                           wholeRemainingPercent: Int((remainingPercent ?? 0).rounded()),
                           wholeUsedPercent: Int((100 - (remainingPercent ?? 100)).rounded()),
                           forecast: forecast)
            }
            regular = Rows(formatted)
            privateRows = Rows(formatted.filter { $0.model.isDisplayed(hidesMoney: true) })
        }
    }

    package struct WalletRows: Identifiable {
        package let id: String
        package let rows: [Row]
    }

    package struct Rows {
        package let initial: [Row]
        package let more: [Row]

        package func wallets(expanded: Bool) -> [WalletRows] {
            let visible = expanded ? initial + more : initial
            let grouped = Dictionary(grouping: visible, by: \.model.walletID)
            var seen = Set<String>()
            return visible.compactMap { row in
                let id = row.model.walletID
                guard seen.insert(id).inserted, let rows = grouped[id] else { return nil }
                return WalletRows(id: id, rows: rows)
            }
        }

        fileprivate init(_ rows: [Row]) {
            let wallets = rows.filter { $0.model.grant == nil }
            let grants = rows.filter { $0.model.grant != nil }
            let limit = APICreditCardProjection.collapsedGrantLimit
            initial = wallets + grants.prefix(limit)
            more = Array(grants.dropFirst(limit))
        }
    }

    private struct Key: Hashable {
        let credits: APICredits
        let locale: Locale
    }

    package static let shared = APICreditDisplayCache()
    private var readings: [Key: Reading] = [:]

    package func preparedReading(for credits: APICredits, locale: Locale, now: Date) async -> Reading {
        let key = Key(credits: credits, locale: locale)
        if let cached = cachedReading(for: key, now: now) { return cached }
        let forecasts = await APICreditForecastStore.shared.forecasts(for: credits, now: now)
        let forecastEnds = credits.wallets
            .filter { wallet in wallet.grants.contains { forecasts[$0.id] != nil } }
            .map { $0.observedAt.addingTimeInterval(APICreditForecast.day) }
            .filter { $0 > now }
            .min()
        return reading(for: credits, locale: locale, now: now, forecasts: forecasts, forecastEnds: forecastEnds)
    }

    package func reading(
        for credits: APICredits, locale: Locale, now: Date,
        forecasts: [String: APICreditForecast] = [:], forecastEnds: Date? = nil
    ) -> Reading {
        let key = Key(credits: credits, locale: locale)
        if let cached = cachedReading(for: key, now: now) { return cached }
        let projection = APICreditCardProjection(credits: credits, now: now)
        let expiry = [projection.nextChangeAt, forecastEnds].compactMap { $0 }.min()
        let result = Reading(projection: projection, forecasts: forecasts, locale: locale, now: now, nextChangeAt: expiry)
        if readings[key] == nil, readings.count >= 64 { readings.removeAll(keepingCapacity: true) }
        readings[key] = result
        return result
    }

    private func cachedReading(for key: Key, now: Date) -> Reading? {
        guard let cached = readings[key], cached.nextChangeAt.map({ $0 > now }) ?? true else { return nil }
        return cached
    }
}
