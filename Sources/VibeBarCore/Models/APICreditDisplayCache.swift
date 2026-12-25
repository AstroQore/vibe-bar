import Foundation

/// Shares projected rows and number styles across card reconstructions.
/// A reading expires at its next grant state or warning transition.
@MainActor
package final class APICreditDisplayCache {
    package final class Reading {
        package let rows: [APICreditCardProjection.Row]
        package let nextChangeAt: Date?
        package let amountStyle: Decimal.FormatStyle

        fileprivate init(projection: APICreditCardProjection, locale: Locale) {
            rows = projection.rows
            nextChangeAt = projection.nextChangeAt
            amountStyle = .number.precision(.fractionLength(0...9)).locale(locale)
        }
    }

    private struct Key: Hashable {
        let credits: APICredits
        let locale: Locale
    }

    package static let shared = APICreditDisplayCache()
    private var readings: [Key: Reading] = [:]

    package func reading(for credits: APICredits, locale: Locale, now: Date) -> Reading {
        let key = Key(credits: credits, locale: locale)
        if let cached = readings[key], cached.nextChangeAt.map({ $0 > now }) ?? true {
            return cached
        }
        let projection = APICreditCardProjection(credits: credits, now: now)
        let result = Reading(projection: projection, locale: locale)
        if readings[key] == nil, readings.count >= 64 { readings.removeAll(keepingCapacity: true) }
        readings[key] = result
        return result
    }
}
