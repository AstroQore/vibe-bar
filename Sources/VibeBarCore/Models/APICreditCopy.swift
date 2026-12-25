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
        // Switch to Quota.Grant.Forecast.remaining and .runsOut after the
        // credit-grant catalog ships. The 0.40 fallback avoids reset dates.
        let remaining = hidesMoney ? L10n.Quota.remainingPercent(percent: forecast.remainingPercent) : forecast.remaining
        let estimate = L10n.Quota.Forecast.Legend.item(label: L10n.MenuBar.Composer.Colour.forecast, value: remaining)
        return forecast.runsOutBeforeExpiry ? estimate + " · " + L10n.Quota.Forecast.Verdict.atRisk : estimate
    }
}
