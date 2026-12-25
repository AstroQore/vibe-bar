import Foundation

/// Every string of the exit region guard, in one place.
///
/// Stop-gap copy: the sentences written for this feature are in
/// `vibe-bar-i18n` but not in the release this build pins, so each entry
/// below names the key that replaces it and until then reuses the nearest
/// existing string. The entries that return nil have no honest stand-in.
public enum ExitRegionCopy {
    /// `error.exitRegion.blocked(country:allowed:)`, or
    /// `error.exitRegion.unknown(allowed:)` when no country came back.
    public static func blocked(country: String?, allowed: [String]) -> String {
        L10n.Error.networkWithReason(reason: "\(country ?? "?") ≠ \(list(allowed))")
    }

    /// `settings.exitRegion.title`
    public static var title: String { L10n.Settings.Misc.region }

    /// `settings.exitRegion.help`
    public static var help: String? { nil }

    /// `settings.exitRegion.unverifiable(company:)`
    public static func unverifiable(company: String) -> String? { nil }

    /// `settings.exitRegion.checkNow`
    public static func checkNow(company: String) -> String { L10n.Settings.checkConnections(company: company) }

    /// `settings.exitRegion.invalidCodes(codes:)`
    public static func invalidCodes(_ codes: [String]) -> String { "✕ " + list(codes) }

    public static func answer(_ answer: ExitRegionHostResult.Answer) -> String {
        switch answer {
        // An ISO code, shown as the person types it.
        case let .country(code): code
        // `settings.exitRegion.noAnswer`
        case .noAnswer: L10n.Error.network
        // `settings.exitRegion.cannotVerify`
        case .cannotVerify: L10n.Settings.notChecked
        case .notChecked: "—"
        }
    }

    public static func list(_ codes: [String]) -> String { codes.joined(separator: ", ") }
}
