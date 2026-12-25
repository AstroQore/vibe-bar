import Foundation

package enum APICreditCopy {
    package static func title(for kind: APICreditGrant.Kind) -> String {
        switch kind {
        case .promotional: L10n.Quota.Grant.promotional
        case .subscriptionGrant: L10n.Quota.Grant.subscription
        case .purchased: L10n.Quota.Grant.purchased
        case .monthly: L10n.Quota.Grant.monthly
        case .other: L10n.Quota.Grant.other
        }
    }

    package static func forecast(_ forecast: APICreditDisplayCache.Forecast, hidesMoney: Bool) -> String {
        if forecast.runsOutBeforeExpiry {
            return forecast.runsOutDate.map { runsOutOn(date: $0) } ?? runsOut
        }
        let balance = hidesMoney ? L10n.Quota.remainingPercent(percent: forecast.remainingPercent) : forecast.remaining
        return remaining(remaining: balance)
    }

    // These four fallbacks mirror PR #56. Use L10n.Quota.Grant.Forecast
    // accessors here once the app pins the released catalog.
    package static var collecting: String {
        isChinese ? "正在收集读数，稍后给出预测" : "Collecting readings for a forecast"
    }

    private static var runsOut: String {
        isChinese ? "预计会在到期前用完" : "Projected to run out before expiry"
    }

    private static func runsOutOn(date: String) -> String {
        isChinese ? "预计在 \(date) 前后用完" : "Projected to run out around \(date)"
    }

    private static func remaining(remaining: String) -> String {
        isChinese ? "预计到期时剩余 \(remaining)" : "Projected to have \(remaining) at expiry"
    }

    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }
}
