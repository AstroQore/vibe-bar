import Foundation

/// The "remaining / total" sentence under a quota bar, and the group line below
/// it.
///
/// The sentence is never stored. `QuotaBucket.amount` already is the settled
/// data behind it, and the words are derived from that on each read with the
/// format styles `AppLocale` keeps per language, so a language change needs
/// nothing here. What is remembered is the title work: a pure function of the
/// provider's own text, the same in every language, which `QuotaService`
/// prepares as a reading is stored or another device's replaces it.
public enum QuotaAmountText {
    /// `hidesMoney` is the cost-privacy switch: it withholds currency
    /// amounts, never request or token counts.
    public static func caption(for bucket: QuotaBucket, mode: DisplayMode, hidesMoney: Bool) -> String? {
        guard let amount = bucket.amount, !(hidesMoney && amount.currencyCode != nil) else { return nil }
        return text(amount, mode: mode)
    }

    public static func text(_ amount: QuotaAmount, mode: DisplayMode) -> String {
        func figure(_ value: Double) -> String {
            amount.currencyCode.map { AppLocale.currency(value, code: $0) } ?? AppLocale.quantity(value)
        }
        let value = (amount.isEstimated ? "≈" : "") + figure(amount.value(mode)) + " / " + figure(amount.limit)
        // The catalogue's string-typed "{label} {value} remaining" is the
        // closest existing sentence, and both languages stay in their own
        // word order when it has no label. `quota.amount.*` should replace it.
        let sentence = mode == .used
            ? L10n.MenuBar.Spoken.used(label: "", value: value)
            : L10n.MenuBar.Spoken.remaining(label: "", value: value)
        return sentence.trimmingCharacters(in: .whitespaces)
    }

    /// The bucket's group title once the figures the caption already shows,
    /// and with `hidesMoney` any sum of money, are taken out of it.
    public static func groupDetail(for bucket: QuotaBucket, hidesMoney: Bool) -> String? {
        bucket.groupTitle.flatMap { detail($0, repeating: bucket.amount, hidesMoney: hidesMoney) }
    }

    /// A provider's plan label without the parts that name a sum of money
    /// (Kilo's "Auto top-up: $50") when `hidesMoney`.
    public static func planLabel(_ plan: String?, hidesMoney: Bool) -> String? {
        guard hidesMoney, let plan else { return plan }
        return detail(plan, repeating: nil, hidesMoney: true)
    }

    /// Work out the title details ahead of the first draw.
    public static func prepare(_ quota: AccountQuota) {
        for bucket in quota.buckets {
            for hidesMoney in [false, true] { _ = groupDetail(for: bucket, hidesMoney: hidesMoney) }
        }
        _ = planLabel(quota.plan, hidesMoney: true)
    }

    private static func detail(_ title: String, repeating amount: QuotaAmount?, hidesMoney: Bool) -> String? {
        let key = DetailKey(title: title, amount: amount, hidesMoney: hidesMoney)
        return details.withLock { known in
            known.value(for: key) {
                QuotaFigureTitle.detail(title, repeating: amount, hidesMoney: hidesMoney)
            }
        }
    }

    // MARK: - Storage

    private struct DetailKey: Hashable {
        let title: String
        let amount: QuotaAmount?
        let hidesMoney: Bool
    }

    private final class Box: @unchecked Sendable {
        private var details = RecentValues<DetailKey, String?>(limit: 1_024)
        private let lock = NSLock()
        func withLock<R>(_ body: (inout RecentValues<DetailKey, String?>) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&details)
        }
    }

    private static let details = Box()
}

/// A bounded memo in two generations. When the recent one fills up it becomes
/// the older one, and only what nothing asked for during a whole generation is
/// forgotten; a value still on screen moves along with each lookup.
struct RecentValues<Key: Hashable, Value> {
    let limit: Int
    private var recent: [Key: Value] = [:]
    private var older: [Key: Value] = [:]

    init(limit: Int) { self.limit = limit }

    mutating func value(for key: Key, make: () -> Value) -> Value {
        if let known = recent[key] { return known }
        let value = older[key] ?? make()
        if recent.count >= limit {
            older = recent
            recent = [:]
        }
        recent[key] = value
        return value
    }
}
