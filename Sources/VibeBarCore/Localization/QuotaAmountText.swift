import Foundation

/// The "remaining / total" sentence under a quota bar.
///
/// `QuotaService` prepares both modes as a reading is stored and
/// `SettingsStore` prepares them again when the language changes, so a view
/// body does one dictionary lookup. A miss — a figure drawn before anything
/// prepared it — formats once and is remembered.
public enum QuotaAmountText {
    /// `hidesMoney` is the cost-privacy switch: it withholds currency
    /// amounts, never request or token counts.
    public static func caption(for bucket: QuotaBucket, mode: DisplayMode, hidesMoney: Bool) -> String? {
        guard let amount = bucket.absoluteAmount, !(hidesMoney && amount.currencyCode != nil) else { return nil }
        return text(amount, mode: mode)
    }

    public static func text(_ amount: QuotaAmount, mode: DisplayMode) -> String {
        let key = Key(amount: amount, mode: mode)
        let code = AppLocalization.resolvedLanguageCode
        return cache.withLock { $0.text(key, code: code) }
    }

    /// The bucket's group title once the figures the caption already shows
    /// are taken out of it.
    public static func groupDetail(for bucket: QuotaBucket) -> String? {
        guard let group = bucket.groupTitle, let amount = bucket.absoluteAmount else { return bucket.groupTitle }
        return amount.detail(from: group)
    }

    public static func prepare(_ buckets: [QuotaBucket]) {
        for amount in buckets.compactMap(\.absoluteAmount) {
            for mode in DisplayMode.allCases { _ = text(amount, mode: mode) }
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

    private struct Storage {
        var code = ""
        var texts: [Key: String] = [:]

        mutating func adopt(code: String) {
            guard code != self.code else { return }
            self.code = code
            for key in texts.keys { texts[key] = QuotaAmountText.render(key) }
        }

        mutating func text(_ key: Key, code: String) -> String {
            adopt(code: code)
            if let known = texts[key] { return known }
            // Every refresh brings new figures; the old ones are never asked
            // for again.
            if texts.count >= 512 { texts.removeAll(keepingCapacity: true) }
            let text = QuotaAmountText.render(key)
            texts[key] = text
            return text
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
