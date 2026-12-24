import Foundation

/// The "remaining / total" sentence under a quota bar, and the group line below
/// it.
///
/// `QuotaService` prepares both as a reading is stored or another device's
/// replaces it, and `SettingsStore` renders the sentences again when the
/// language changes, so a view body does dictionary lookups. A miss — a figure
/// drawn before anything prepared it — is worked out once and remembered.
public enum QuotaAmountText {
    /// `hidesMoney` is the cost-privacy switch: it withholds currency
    /// amounts, never request or token counts.
    public static func caption(for bucket: QuotaBucket, mode: DisplayMode, hidesMoney: Bool) -> String? {
        guard let amount = bucket.amount, !(hidesMoney && amount.currencyCode != nil) else { return nil }
        return text(amount, mode: mode)
    }

    public static func text(_ amount: QuotaAmount, mode: DisplayMode) -> String {
        let key = Key(amount: amount, mode: mode)
        let code = AppLocalization.resolvedLanguageCode
        return cache.withLock { $0.text(key, code: code) }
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

    public static func prepare(_ quota: AccountQuota) {
        for bucket in quota.buckets {
            if let amount = bucket.amount { prepare(amount) }
            for hidesMoney in [false, true] { _ = groupDetail(for: bucket, hidesMoney: hidesMoney) }
        }
        _ = planLabel(quota.plan, hidesMoney: true)
        if case let .claude(_, promotions) = quota.providerExtras?.subscriptionCredits {
            for amount in promotions.compactMap(\.amount) { prepare(amount) }
        }
    }

    private static func prepare(_ amount: QuotaAmount) {
        for mode in DisplayMode.allCases { _ = text(amount, mode: mode) }
    }

    private static func detail(_ title: String, repeating amount: QuotaAmount?, hidesMoney: Bool) -> String? {
        let key = DetailKey(title: title, amount: amount, hidesMoney: hidesMoney)
        return cache.withLock { storage in
            storage.details.value(for: key) {
                QuotaFigureTitle.detail(title, repeating: amount, hidesMoney: hidesMoney)
            }
        }
    }

    /// Re-render every known figure in the language now in force.
    static func languageDidChange() {
        let code = AppLocalization.resolvedLanguageCode
        cache.withLock { $0.adopt(code: code) }
    }

    // MARK: - Rendering

    private static func render(_ key: Key) -> String {
        let amount = key.amount
        func figure(_ value: Double) -> String {
            amount.currencyCode.map { AppLocale.currency(value, code: $0) } ?? AppLocale.quantity(value)
        }
        let value = (amount.isEstimated ? "≈" : "") + figure(amount.value(key.mode)) + " / " + figure(amount.limit)
        // The catalogue's string-typed "{label} {value} remaining" is the
        // closest existing sentence, and both languages stay in their own
        // word order when it has no label. `quota.amount.*` should replace it.
        let sentence = key.mode == .used
            ? L10n.MenuBar.Spoken.used(label: "", value: value)
            : L10n.MenuBar.Spoken.remaining(label: "", value: value)
        return sentence.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Storage

    private struct Key: Hashable {
        let amount: QuotaAmount
        let mode: DisplayMode
    }

    private struct DetailKey: Hashable {
        let title: String
        let amount: QuotaAmount?
        let hidesMoney: Bool
    }

    private struct Storage {
        var code = ""
        var texts = RecentValues<Key, String>(limit: 512)
        var details = RecentValues<DetailKey, String?>(limit: 1_024)

        mutating func adopt(code: String) {
            guard code != self.code else { return }
            self.code = code
            texts.refresh(QuotaAmountText.render)
        }

        mutating func text(_ key: Key, code: String) -> String {
            adopt(code: code)
            return texts.value(for: key) { QuotaAmountText.render(key) }
        }
    }

    private final class Box: @unchecked Sendable {
        private var storage = Storage()
        private let lock = NSLock()
        func withLock<R>(_ body: (inout Storage) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }
    }

    private static let cache = Box()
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

    mutating func refresh(_ make: (Key) -> Value) {
        for key in recent.keys { recent[key] = make(key) }
        for key in older.keys { older[key] = make(key) }
    }
}
