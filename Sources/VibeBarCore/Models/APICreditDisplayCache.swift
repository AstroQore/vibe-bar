import Foundation

/// Shares projected balance groups across cards. Only data is kept: names,
/// amounts and dates are put into words by the row that draws them.
@MainActor
package final class APICreditDisplayCache {
    /// A figure with no total behind it, drawn as a label and a value.
    package struct AmountRow: Sendable {
        /// `nil` for the wallet's own balance.
        package let kind: APICreditGrant.Kind?
        package let amount: Decimal
        package let unit: String
        /// Set when the account holds several currencies, to tell them apart.
        package let currency: String?
        package let breakdown: APICreditCardProjection.WalletBreakdown?
        package let expiresAt: Date?
        package let isPending: Bool
    }

    package struct Row: Identifiable, Sendable {
        package enum Content: Sendable {
            case amount(AmountRow)
            case quota(CreditQuotaRow)
        }

        package let id: String
        package let accountNumber: Int?
        package let content: Content
    }

    /// The rows of one account or organization, under one heading. Its
    /// currencies share the heading; the rows name them.
    package struct Group: Identifiable, Sendable {
        package var id: Int { accountNumber ?? 0 }
        /// Set when the reading covers several accounts.
        package let accountNumber: Int?
        package let rows: [Row]
    }

    /// What stands in for the groups when there is none to draw.
    package enum EmptyState: Equatable, Sendable {
        case nothing, noData
        /// The rows are withheld, but not how the last read went.
        case notesOnly
    }

    package struct Rows: Sendable {
        package func emptyState(hidesMoney: Bool, source: APICredits.Source, hasNotes: Bool) -> EmptyState? {
            guard collapsed.isEmpty else { return nil }
            if !hidesMoney, source == .consoleSession { return .noData }
            return hasNotes ? .notesOnly : .nothing
        }

        package let initial: [Row]
        package let more: [Row]
        package let collapsed: [Group]
        package let expanded: [Group]

        fileprivate init(_ rows: [(isGrant: Bool, row: Row)]) {
            let wallets = rows.filter { !$0.isGrant }.map(\.row)
            let grants = rows.filter(\.isGrant).map(\.row)
            let limit = APICreditCardProjection.collapsedGrantLimit
            initial = wallets + grants.prefix(limit)
            more = Array(grants.dropFirst(limit))
            // A number tells accounts apart; with one account shown it says nothing.
            let numbered = Set((initial + more).map(\.accountNumber)).count > 1
            collapsed = Self.groups(initial, numbered: numbered)
            expanded = Self.groups(initial + more, numbered: numbered)
        }

        private static func groups(_ rows: [Row], numbered: Bool) -> [Group] {
            let grouped = Dictionary(grouping: rows, by: \.accountNumber)
            var seen = Set<Int?>()
            return rows.compactMap { row in
                guard seen.insert(row.accountNumber).inserted else { return nil }
                return Group(accountNumber: numbered ? row.accountNumber : nil, rows: grouped[row.accountNumber] ?? [])
            }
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
            projection: APICreditCardProjection, forecasts: [String: QuotaPaceForecast], nextChangeAt: Date?
        ) {
            rows = projection.rows
            self.nextChangeAt = nextChangeAt
            let units = Dictionary(grouping: rows, by: \.walletNumber).mapValues { Set($0.map(\.unit)) }
            var regular: [(Bool, Row)] = []
            var hidden: [(Bool, Row)] = []
            for model in rows {
                let isGrant = model.grant != nil
                func row(_ content: Row.Content) -> Row {
                    Row(id: model.id, accountNumber: model.walletNumber, content: content)
                }
                if let grant = model.grant, let quota = CreditQuotaRow(
                    id: model.id, grant: grant, unit: model.unit, isPending: model.isPending,
                    forecast: forecasts[grant.id]
                ) {
                    regular.append((isGrant, row(.quota(quota))))
                    // A percentage names no sum of money.
                    hidden.append((isGrant, row(.quota(quota.hidingAmount()))))
                } else {
                    let severalUnits = (units[model.walletNumber]?.count ?? 0) > 1
                    regular.append((isGrant, row(.amount(AmountRow(
                        kind: model.grant?.kind, amount: model.amount, unit: model.unit,
                        currency: severalUnits ? model.unit : nil, breakdown: model.breakdown,
                        expiresAt: model.grant?.expiresAt, isPending: model.isPending
                    )))))
                }
            }
            self.regular = Rows(regular)
            privateRows = Rows(hidden)
        }
    }

    private struct Key: Hashable {
        let credits: APICredits
        let tracksForecast: Bool
    }

    package static let shared = APICreditDisplayCache()
    /// The forecast also moves with the clock, a little over days or months.
    private static let forecastInterval: TimeInterval = 1_800
    private var readings: [Key: Reading] = [:]

    /// What an earlier card already prepared, for a first frame with content.
    package func preparedReading(for credits: APICredits, tracksForecast: Bool) -> Reading? {
        cachedReading(for: Key(credits: credits, tracksForecast: tracksForecast), now: Date())
    }

    package func prepareReading(for credits: APICredits, tracksForecast: Bool, now: Date) async -> Reading {
        if let cached = cachedReading(for: Key(credits: credits, tracksForecast: tracksForecast), now: now) { return cached }
        let forecasts = tracksForecast ? await APICreditForecastStore.shared.forecasts(for: credits, now: now) : [:]
        return reading(for: credits, tracksForecast: tracksForecast, now: now, forecasts: forecasts)
    }

    package func reading(
        for credits: APICredits, tracksForecast: Bool, now: Date, forecasts: [String: QuotaPaceForecast] = [:]
    ) -> Reading {
        let key = Key(credits: credits, tracksForecast: tracksForecast)
        if let cached = cachedReading(for: key, now: now) { return cached }
        let projection = APICreditCardProjection(credits: credits, now: now)
        // The next recalculation, or sooner, the moment a balance is too old
        // to forecast from.
        let forecastEnds = forecasts.isEmpty ? nil : (credits.wallets
            .map { $0.observedAt.addingTimeInterval(APICreditForecast.day) }
            .filter { $0 > now } + [now.addingTimeInterval(Self.forecastInterval)]).min()
        let result = Reading(projection: projection, forecasts: forecasts,
                             nextChangeAt: [projection.nextChangeAt, forecastEnds].compactMap { $0 }.min())
        if readings[key] == nil, readings.count >= 64 { readings.removeAll(keepingCapacity: true) }
        readings[key] = result
        return result
    }

    private func cachedReading(for key: Key, now: Date) -> Reading? {
        guard let cached = readings[key], cached.nextChangeAt.map({ $0 > now }) ?? true else { return nil }
        return cached
    }
}
