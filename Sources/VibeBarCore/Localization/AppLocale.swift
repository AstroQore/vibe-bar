import Foundation

/// The `Locale` every user-visible date, time and number is formatted in.
///
/// `AppSettings.language` decides what language Vibe Bar renders in, and
/// `Locale.current` does not know about it: a user reading the app in
/// Simplified Chinese on an English macOS gets `Locale.current == en_US`,
/// so `date.formatted(...)` drops "Aug 17, 2026" into the middle of a
/// Chinese sentence. Everything the user reads therefore formats against
/// this, not against the process locale.
///
/// **This is only for display.** Wire formats, parsed API payloads, cache
/// keys and backup filenames must stay pinned to `en_US_POSIX` — they are
/// data, and a date that changes shape with the user's language is a
/// corrupt file, not a translated one. Core's adapters and stores already
/// pin it and must keep doing so.
///
/// **Formatters are memoized on the language, not stored.** A
/// `static let formatter = { … }()` is built once for the lifetime of the
/// process and would keep the old language after a change — the same
/// staleness that made `ResetHistoryComparison.verdict` a computed
/// property. Keying the cache on the resolved language means a change is
/// simply a miss, with no invalidation to remember.
public enum AppLocale {
    /// The app's locale, following `AppSettings.language`.
    public static var current: Locale { Locale(identifier: AppLocalization.resolvedLanguageCode) }

    // MARK: - Dates

    /// A formatter for a CLDR skeleton — "MMMd", "EEEMMMdHHmm" — rendered
    /// the way the app's language spells it.
    ///
    /// A skeleton rather than a fixed `dateFormat` is the whole point:
    /// `"MMM d"` hardcodes an English word order and an English month
    /// name, while `"MMMd"` becomes "Aug 17" in English and "8月17日" in
    /// Chinese from the same call.
    public static func dateFormatter(
        template: String, timeZone: TimeZone? = nil
    ) -> DateFormatter {
        formatter(key: "t:\(template):\(timeZone?.identifier ?? "-")") {
            let formatter = DateFormatter()
            formatter.locale = current
            formatter.setLocalizedDateFormatFromTemplate(template)
            if let timeZone { formatter.timeZone = timeZone }
            return formatter
        }
    }

    /// A formatter for the system's own date/time styles.
    public static func dateFormatter(
        dateStyle: DateFormatter.Style, timeStyle: DateFormatter.Style
    ) -> DateFormatter {
        formatter(key: "s:\(dateStyle.rawValue):\(timeStyle.rawValue)") {
            let formatter = DateFormatter()
            formatter.locale = current
            formatter.dateStyle = dateStyle
            formatter.timeStyle = timeStyle
            return formatter
        }
    }

    /// A fixed numeric pattern — "yyyy-MM-dd", "HH:mm" — that still needs
    /// the app's locale for its calendar and numbering system.
    ///
    /// Use this only when the pattern contains no month or weekday name;
    /// anything with `MMM`, `EEE` or `a` in it belongs in a template, or
    /// it renders an English word inside a Chinese line.
    public static func dateFormatter(
        numericFormat: String, timeZone: TimeZone? = nil
    ) -> DateFormatter {
        formatter(key: "n:\(numericFormat):\(timeZone?.identifier ?? "-")") {
            let formatter = DateFormatter()
            formatter.locale = current
            formatter.dateFormat = numericFormat
            if let timeZone { formatter.timeZone = timeZone }
            return formatter
        }
    }

    public static func string(_ date: Date, template: String) -> String {
        dateFormatter(template: template).string(from: date)
    }

    public static func string(
        _ date: Date, dateStyle: DateFormatter.Style, timeStyle: DateFormatter.Style
    ) -> String {
        dateFormatter(dateStyle: dateStyle, timeStyle: timeStyle).string(from: date)
    }

    /// "3 min ago" / "3 分钟前", in the app's language.
    public static func relativeDateTimeFormatter(
        unitsStyle: RelativeDateTimeFormatter.UnitsStyle = .abbreviated
    ) -> RelativeDateTimeFormatter {
        let code = AppLocalization.resolvedLanguageCode
        return relatives.withLock { cache in
            let key = "\(code):\(unitsStyle.rawValue)"
            if let cached = cache[key] { return cached }
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = current
            formatter.unitsStyle = unitsStyle
            cache[key] = formatter
            return formatter
        }
    }

    /// Abbreviated weekday names, Sunday first, in the app's language —
    /// "Sun" / "周日". The heatmaps index straight into this by a 0-based
    /// weekday, which is the order `DateFormatter` uses.
    public static var shortWeekdaySymbols: [String] {
        dateFormatter(template: "EEE").shortWeekdaySymbols ?? []
    }

    // MARK: - Numbers

    /// A grouped integer — "1,234" / "1,234" — in the app's language.
    public static func number(_ value: some BinaryInteger) -> String {
        Int(value).formatted(.number.grouping(.automatic).locale(current))
    }

    /// A grouped decimal with exactly `fractionDigits` decimals — "1,234.5"
    /// / "1,234.5" — in the app's language.
    public static func decimal(_ value: Double, fractionDigits: Int) -> String {
        value.formatted(
            .number.precision(.fractionLength(max(0, fractionDigits))).grouping(.automatic).locale(current)
        )
    }

    /// An allowance figure: grouped with at most two decimals, and the
    /// language's own short form ("4.1B" / "41亿") from a million up, where
    /// every digit of a token budget no longer fits a card.
    public static func quantity(_ value: Double) -> String {
        let short = abs(value) >= 1_000_000
        return value.formatted(memoized(short ? "short" : "grouped", in: counts) { locale in
            let style = FloatingPointFormatStyle<Double>(locale: locale).precision(.fractionLength(0...2))
            return short ? style.notation(.compactName) : style.grouping(.automatic)
        })
    }

    /// Money in `code`, spelled the way the app's language spells it.
    public static func currency(_ value: Double, code: String) -> String {
        value.formatted(memoized(code, in: currencies) { .init(code: code, locale: $0) })
    }

    /// A percentage with `fractionDigits` decimals.
    public static func percent(_ fraction: Double, fractionDigits: Int = 0) -> String {
        fraction.formatted(
            .percent.precision(.fractionLength(fractionDigits)).locale(current)
        )
    }

    // MARK: - Storage

    private static func formatter(
        key: String, build: () -> DateFormatter
    ) -> DateFormatter {
        let code = AppLocalization.resolvedLanguageCode
        return dates.withLock { cache in
            let full = "\(code)|\(key)"
            if let cached = cache[full] { return cached }
            let formatter = build()
            cache[full] = formatter
            return formatter
        }
    }

    /// Format styles are kept per language like the formatters above: the
    /// style is reused, the text it makes never is.
    private static func memoized<Style>(
        _ key: String, in box: FormatterBox<[String: Style]>, build: (Locale) -> Style
    ) -> Style {
        let code = AppLocalization.resolvedLanguageCode
        return box.withLock { cache in
            let full = "\(code)|\(key)"
            if let cached = cache[full] { return cached }
            let style = build(Locale(identifier: code))
            cache[full] = style
            return style
        }
    }

    private static let counts = FormatterBox([String: FloatingPointFormatStyle<Double>]())
    private static let currencies = FormatterBox([String: FloatingPointFormatStyle<Double>.Currency]())
    private static let dates = FormatterBox([String: DateFormatter]())
    private static let relatives = FormatterBox([String: RelativeDateTimeFormatter]())
}

/// `DateFormatter` is not `Sendable`, and these are shared across the
/// surfaces that render dates. Access stays behind a lock; every use is a
/// synchronous `string(from:)` on the caller's thread.
private final class FormatterBox<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
