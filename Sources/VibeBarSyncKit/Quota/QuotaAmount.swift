import Foundation

/// The absolute figures behind a bucket's percentage, when the provider
/// reports them: requests, credits or tokens as a plain number, money with
/// its currency.
///
/// The percentage remains the provider's reading for pace, forecast and
/// history. Sync can project a separately timed, eligible amount beside it.
public struct QuotaAmount: Codable, Hashable, Sendable {
    public enum Unit: Codable, Hashable, Sendable {
        case currency(String)
        case credits
        case other
    }

    /// Missing provenance in older caches makes the amount display-only.
    public let unit: Unit?
    public let observedAt: Date?
    private let rejectedForPublication: Bool?

    public var isPublishableReading: Bool {
        !isEstimated && rejectedForPublication == nil
            && used.isFinite && limit.isFinite && used >= 0 && used <= limit
    }

    /// Not capped at `limit`: an overage is a real reading.
    public let used: Double
    public let limit: Double
    /// ISO 4217 code for money; nil for a count.
    public let currencyCode: String?
    /// True when a count was derived from a rounded percentage.
    public let isEstimated: Bool

    /// Nil unless both figures are usable. A missing `used` is unknown, not
    /// zero, so callers pass the optional through rather than defaulting it.
    public init?(used: Double?, limit: Double?, currencyCode: String? = nil, isEstimated: Bool = false) {
        self.init(used: used, limit: limit, currencyCode: currencyCode, isEstimated: isEstimated, unit: nil, observedAt: nil)
    }

    public init?(used: Double?, limit: Double?, currencyCode: String? = nil, isEstimated: Bool = false,
                 unit: Unit?, observedAt: Date?, isProviderReading: Bool = true) {
        guard let used, let limit, used.isFinite, limit.isFinite, limit > 0 else { return nil }
        self.used = max(0, used)
        self.limit = limit
        self.currencyCode = currencyCode
        self.isEstimated = isEstimated
        self.unit = unit
        self.observedAt = observedAt
        self.rejectedForPublication = used < 0 || !isProviderReading ? true : nil
    }

    public init?(used: Int?, limit: Int?, isEstimated: Bool = false) {
        self.init(used: used, limit: limit, isEstimated: isEstimated, unit: nil, observedAt: nil)
    }

    public init?(used: Int?, limit: Int?, isEstimated: Bool = false, unit: Unit?, observedAt: Date?) {
        self.init(used: used.map(Double.init), limit: limit.map(Double.init), isEstimated: isEstimated,
                  unit: unit, observedAt: observedAt)
    }

    public init?(remaining: Double?, limit: Double?, currencyCode: String? = nil) {
        self.init(remaining: remaining, limit: limit, currencyCode: currencyCode, unit: nil, observedAt: nil)
    }

    public init?(remaining: Double?, limit: Double?, currencyCode: String? = nil,
                 unit: Unit?, observedAt: Date?, isProviderReading: Bool = true) {
        self.init(used: remaining.flatMap { left in limit.map { $0 - left } }, limit: limit, currencyCode: currencyCode,
                  unit: unit, observedAt: observedAt,
                  isProviderReading: isProviderReading && remaining.map { $0 >= 0 && $0 <= (limit ?? 0) } == true)
    }

    public var remaining: Double { max(0, limit - used) }

    public func value(_ mode: DisplayMode) -> Double {
        switch mode {
        case .used: return used
        case .remaining: return remaining
        }
    }
}

/// Several adapters write their figures into the group title: "12 / 100
/// credits", "$3.00 left", "900/1500 · 5 hours".
public enum QuotaFigureTitle {
    private static let separator = " · "

    /// True when the title opens with figures, or names a sum of money
    /// anywhere, rather than being the name of a model group.
    public static func carriesFigures(_ title: String) -> Bool {
        let first = title.components(separatedBy: separator)[0].trimmingCharacters(in: .whitespaces)
        let digits = first.drop { $0.isCurrencySymbol }
        return holdsMoney(title)
            || (digits.first.map { $0.isASCII && $0.isNumber } == true && (first.contains("/") || first.hasSuffix(" left")))
    }

    /// `title` without the leading part that only repeats `amount`, which the
    /// caption above it already says, and with `hidesMoney` without any part
    /// that names a sum of money. What the title adds ("… · 5 hours") is kept.
    public static func detail(_ title: String, repeating amount: QuotaAmount?, hidesMoney: Bool) -> String? {
        var parts = title.components(separatedBy: separator)
        if let amount, repeats(parts[0], amount)
            || (hidesMoney && amount.currencyCode != nil && carriesFigures(parts[0])) {
            parts.removeFirst()
        }
        if hidesMoney { parts.removeAll(where: holdsMoney) }
        return parts.isEmpty ? nil : parts.joined(separator: separator)
    }

    private static func holdsMoney(_ text: String) -> Bool { text.contains(where: \.isCurrencySymbol) }

    private static func repeats(_ part: String, _ amount: QuotaAmount) -> Bool {
        guard part.contains("/") || part.hasSuffix(" left") else { return false }
        let numbers = part.split { !($0.isASCII && $0.isNumber) && $0 != "." }.compactMap { Double($0) }
        let known = [amount.used, amount.remaining, amount.limit]
        return !numbers.isEmpty && numbers.allSatisfy { number in known.contains { abs($0 - number) < 0.0051 } }
    }
}

extension QuotaBucket {
    /// An equal remote percentage cannot validate the local figures
    /// (50 of 100 and 100 of 200 are both 50%). Clear them and use the
    /// published title when the local title contains figures.
    public mutating func dropLocalFigures(publishedGroupTitle: String?) {
        showsAnotherDevicesReading = true
        amount = nil
        quantity = nil
        if let title = groupTitle, QuotaFigureTitle.carriesFigures(title) { groupTitle = publishedGroupTitle }
    }

    /// This Mac's own reading came back through sync: its amount stays only
    /// while it is the reading `measured` holds. Wire percentages are rounded
    /// to four places and dates to seconds.
    public mutating func reconcileAmount(with measured: QuotaBucket) {
        guard amount != nil else { return }
        let sameReset = resetAt.map { floor($0.timeIntervalSince1970) }
            == measured.resetAt.map { floor($0.timeIntervalSince1970) }
        if !sameReset || abs(usedPercent - measured.usedPercent) > 0.000051 { amount = nil }
    }
}
