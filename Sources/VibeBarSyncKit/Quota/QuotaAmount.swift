import Foundation

/// The absolute figures behind a bucket's percentage, when the provider
/// reports them: requests, credits or tokens as a plain number, money with
/// its currency.
///
/// Display only. The percentage stays the provider's own reading, so an
/// amount never feeds pace, forecast, history or the sync wire, and a bucket
/// whose provider reports only a percentage simply has none.
public struct QuotaAmount: Codable, Hashable, Sendable {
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
        guard let used, let limit, used.isFinite, limit.isFinite, limit > 0 else { return nil }
        self.used = max(0, used)
        self.limit = limit
        self.currencyCode = currencyCode
        self.isEstimated = isEstimated
    }

    public init?(used: Int?, limit: Int?, isEstimated: Bool = false) {
        self.init(used: used.map(Double.init), limit: limit.map(Double.init), isEstimated: isEstimated)
    }

    public init?(remaining: Double?, limit: Double?, currencyCode: String? = nil) {
        self.init(used: remaining.flatMap { left in limit.map { $0 - left } }, limit: limit, currencyCode: currencyCode)
    }

    public var remaining: Double { max(0, limit - used) }

    public func value(_ mode: DisplayMode) -> Double {
        switch mode {
        case .used: return used
        case .remaining: return remaining
        }
    }

    /// `groupTitle` without a leading part that only repeats these figures.
    /// Several adapters write "12 / 100 credits" or "$3.00 left" there, which
    /// would sit right under the caption saying the same thing; anything the
    /// title adds ("… · 5 hours") is kept.
    public func detail(from groupTitle: String) -> String? {
        var parts = groupTitle.components(separatedBy: " · ")
        let first = parts[0]
        guard first.contains("/") || first.hasSuffix(" left") else { return groupTitle }
        let numbers = first.split { !($0.isASCII && $0.isNumber) && $0 != "." }.compactMap { Double($0) }
        let known = [used, remaining, limit]
        guard !numbers.isEmpty,
              numbers.allSatisfy({ number in known.contains { abs($0 - number) < 0.0051 } })
        else { return groupTitle }
        parts.removeFirst()
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension QuotaBucket {
    /// `amount`, or the same figures from a counted `quantity`. A partial
    /// count, or one whose total is still unknown, has none.
    public var absoluteAmount: QuotaAmount? {
        if let amount { return amount }
        guard let quantity, quantity.coverageComplete, let limit = quantity.limit else { return nil }
        return QuotaAmount(used: quantity.used ?? quantity.remaining.map { limit - $0 }, limit: limit,
                           isEstimated: quantity.isEstimated)
    }
}

extension QuotaBucket {
    /// Drop the amount once the bucket shows another device's reading: the
    /// wire carries only the percentage, so this Mac's figures survive only
    /// while that reading is the same one. Wire percentages are rounded to
    /// four places and dates to seconds.
    public mutating func reconcileAmount(with measured: QuotaBucket) {
        guard amount != nil else { return }
        let sameReset = resetAt.map { floor($0.timeIntervalSince1970) }
            == measured.resetAt.map { floor($0.timeIntervalSince1970) }
        if !sameReset || abs(usedPercent - measured.usedPercent) > 0.000051 { amount = nil }
    }
}
