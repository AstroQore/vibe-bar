import VibeBarCore

/// Copy the pinned `vibe-bar-i18n` 0.32.0 has no fitting key for yet. The
/// catalogue's `quota.chat.used` / `quota.chat.remaining` take an `int`, but
/// the Usage quota table passes a grouped number that may carry a leading
/// "≈" for an estimate, which an `int` placeholder cannot hold. Replace
/// these with string-typed catalogue keys once they are tagged, then delete
/// this file. Kept out of `Scripts/lint_localization.py`'s manifest for the
/// same reason; it holds nothing else.
enum PendingCatalogCopy {
    private static var isChinese: Bool { AppLocalization.resolvedLanguageCode == "zh-Hans" }

    private static func pick(_ english: String, _ chinese: String) -> String {
        isChinese ? chinese : english
    }

    /// Wanted key: a string-typed "{count} used" (workbench.usage.quota.countUsed).
    static func quotaCountUsed(count: String) -> String { pick("\(count) used", "已用 \(count)") }
    /// Wanted key: a string-typed "{count} left" (workbench.usage.quota.countLeft).
    static func quotaCountLeft(count: String) -> String { pick("\(count) left", "剩余 \(count)") }
}
