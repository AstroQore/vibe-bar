import Foundation

/// PENDING CATALOGUE KEYS (vibe-bar-i18n `feat/credit-rows-keys`).
///
/// A credit grant expires where a quota window resets. These four words are
/// not in the pinned catalogue yet. Each entry names the key that replaces
/// it; when the pin carries them, call the keys directly and delete this
/// file. Until then an entry says less rather than something untrue: a
/// shorter existing label, or `nil`, which leaves the line out.
package enum GrantForecastCopy {
    /// `quota.forecast.metric.forecastAtExpiry`
    package static var forecastAtExpiry: String { L10n.MenuBar.Composer.Colour.forecast }

    /// `quota.forecast.value.atExpiry`
    package static func atExpiry(_ value: String) -> String { value }

    /// `quota.forecast.useUp.lastsUntilExpiry`
    package static var lastsUntilExpiry: String? { nil }

    /// `quota.forecast.useUp.uncertainBeforeExpiry`
    package static var uncertainBeforeExpiry: String? { nil }
}
