import Foundation

/// A credit with a known total, in the terms every quota row already takes: a
/// bucket whose reset is the credit's expiry. What a bucket cannot say, the
/// kind that names the credit and a forecast made from its own balances,
/// travels beside it.
package struct CreditQuotaRow: Identifiable, Sendable {
    package let id: String
    package let bucket: QuotaBucket
    package let forecast: QuotaPaceForecast?
    private let kind: APICreditGrant.Kind?
    private let isPending: Bool

    /// Resolved on each draw, so it follows the language.
    package var title: String { kind?.localizedTitle ?? bucket.title }

    /// What the row draws where a quota window says when it resets.
    package func deadline(now: Date) -> QuotaWindowStart.Caption {
        if isPending { return .reset(.init(isExpired: false, label: L10n.Quota.Window.notStartedShort)) }
        guard let status = ResetCountdownFormatter.expiryStatus(expiresAt: bucket.resetAt, now: now) else { return .none }
        return .reset(status)
    }

    /// `tracksForecast` is off where a row shows no pace or forecast: the
    /// bucket then has no window, and the shared row draws the plain bar.
    init?(
        id: String, grant: APICreditGrant, unit: String, isPending: Bool,
        forecast: QuotaPaceForecast?, tracksForecast: Bool
    ) {
        guard var bucket = Self.bucket(id: id, grant: grant, unit: unit) else { return nil }
        if !tracksForecast { bucket.rawWindowSeconds = nil }
        self.init(id: id, bucket: bucket, kind: grant.kind, isPending: isPending,
                  forecast: tracksForecast ? forecast : nil)
    }

    /// Claude Cloud: a one-off balance whose start the provider leaves out.
    package init?(cloud promotion: SubscriptionCredits.Promotion) {
        guard promotion.kind == .cloud, let amount = promotion.amount else { return nil }
        let bucket = QuotaBucket(
            id: "claude_cloud", title: "Claude Cloud", shortLabel: "Claude Cloud",
            usedPercent: amount.used / amount.limit * 100, resetAt: promotion.expiresAt, amount: amount
        )
        self.init(id: bucket.id, bucket: bucket, kind: nil, isPending: false, forecast: nil)
    }

    private init(id: String, bucket: QuotaBucket, kind: APICreditGrant.Kind?, isPending: Bool, forecast: QuotaPaceForecast?) {
        self.id = id
        self.bucket = bucket
        self.kind = kind
        self.isPending = isPending
        self.forecast = forecast
    }

    /// `nil` for a grant without a total: there is nothing to draw a bar of.
    static func bucket(id: String, grant: APICreditGrant, unit: String) -> QuotaBucket? {
        guard let limit = grant.limit, limit > 0, !limit.isNaN else { return nil }
        let window = (grant.startsAt ?? grant.issuedAt).flatMap { start in
            grant.expiresAt.map { $0.timeIntervalSince(start) }
        }
        return QuotaBucket(
            id: "api-credit:" + id, title: "", shortLabel: "",
            usedPercent: 100 - grant.remainingPercent(of: limit),
            resetAt: grant.expiresAt,
            rawWindowSeconds: window.flatMap { $0 >= 1 ? Int($0) : nil },
            amount: QuotaAmount(
                remaining: NSDecimalNumber(decimal: grant.remaining).doubleValue,
                limit: NSDecimalNumber(decimal: limit).doubleValue,
                currencyCode: unit == APICreditWallet.creditsUnit ? nil : unit
            )
        )
    }

    /// Without the figure of a unit `QuotaAmountText` would not take for money.
    func hidingAmount() -> Self {
        var bucket = bucket
        bucket.amount = nil
        return Self(id: id, bucket: bucket, kind: kind, isPending: isPending, forecast: forecast)
    }
}

extension APICreditWallet {
    /// A provider's own unit rather than a currency code.
    package static let creditsUnit = "credits"
}

extension APICreditGrant {
    func remainingPercent(of limit: Decimal) -> Double {
        let share = min(limit, max(0, remaining.isNaN ? 0 : remaining)) / limit
        return NSDecimalNumber(decimal: share).doubleValue * 100
    }
}
