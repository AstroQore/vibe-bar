import Foundation

/// Shares formatted rows across card reconstructions. An entry is valid until
/// the next grant state or warning transition for that observation.
@MainActor
package final class APICreditDisplayCache {
    package struct Row: Identifiable {
        package let id: String
        package let label: String
        package let value: String
        package let warning: Bool
    }

    package final class Reading {
        package let rows: [Row]
        package let nextChangeAt: Date?

        fileprivate init(rows: [Row], nextChangeAt: Date?) {
            self.rows = rows
            self.nextChangeAt = nextChangeAt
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
        let amountStyle = Decimal.FormatStyle.number.precision(.fractionLength(0...9)).locale(locale)
        let rows = projection.rows.map { row in
            let unit = row.unit == "credits" ? "" : " " + row.unit
            var value = row.amount.formatted(amountStyle)
            if let limit = row.grant?.limit {
                value += " / " + limit.formatted(amountStyle)
            }
            value += unit
            if row.isPending { value += " · " + L10n.Quota.Window.notStartedShort }
            if let expiry = row.grant?.expiresAt {
                value += " · " + L10n.Quota.ResetCredits.expiresAt(when: AppLocale.string(expiry, template: "yMMMd"))
            }
            let label = row.grant?.name
                ?? (credits.source == .consoleSession ? Self.consoleGrantLabel(row.grant?.kind) : nil)
                ?? L10n.Quota.Misc.creditBalance
            return Row(id: row.id, label: label, value: value, warning: row.expiresSoon)
        }
        let result = Reading(rows: rows, nextChangeAt: projection.nextChangeAt)
        if readings[key] == nil, readings.count >= 64 { readings.removeAll(keepingCapacity: true) }
        readings[key] = result
        return result
    }

    private static func consoleGrantLabel(_ kind: APICreditGrant.Kind?) -> String? {
        switch kind {
        case .promotional, .subscriptionGrant: L10n.ResetJournal.creditGranted
        case .purchased: L10n.Quota.Misc.creditBalance + " · " + L10n.Quota.Mode.remaining
        case .monthly: L10n.Quota.Group.monthly
        case .some(.other): L10n.Quota.Group.other
        case nil: nil
        }
    }
}
