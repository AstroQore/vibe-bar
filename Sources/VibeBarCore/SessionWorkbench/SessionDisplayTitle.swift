import Foundation

/// The words a session is listed under, before the "Untitled session"
/// fallback the caller localizes.
///
/// The chain: the session's own title, then what the structure parse found
/// (its title, its first prompt), then the index's summary line. A title
/// that is really an identifier is skipped at every step — the bare id, and
/// the stand-in a kit adapter writes when the store gave it nothing
/// (AntiGravity's `Conversation 6529ee47…`, Cursor's `Agent ef677032…`),
/// which the kit itself recognises (`SessionSummary.placeholderTitle`). The
/// id is one click away in the header.
public enum SessionDisplayTitle {
    public static func resolve(summary: SessionSummary, listingTitle: String?) -> String? {
        if !summary.hasPlaceholderTitle, let title = cleaned(summary.title), !isPlaceholder(title, for: summary) {
            return title
        }
        if let title = cleaned(listingTitle), !isPlaceholder(title, for: summary) {
            return title
        }
        if let text = cleaned(summary.summary), !isPlaceholder(text, for: summary) {
            return text
        }
        return nil
    }

    /// Whether `title` only restates the session's id: the bare id, or the
    /// adapter's placeholder for it. The session's own `title` is first
    /// checked with the kit's `hasPlaceholderTitle`; this covers words that
    /// came from elsewhere (the structure parse, the summary line) by the
    /// same kit rule.
    public static func isPlaceholder(_ title: String, for summary: SessionSummary) -> Bool {
        if title == summary.sessionID { return true }
        return title == SessionSummary.placeholderTitle(provider: summary.provider, sessionID: summary.sessionID)
    }

    private static func cleaned(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
