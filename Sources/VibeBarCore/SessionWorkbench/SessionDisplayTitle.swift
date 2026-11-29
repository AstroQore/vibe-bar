import Foundation

/// The words a session is listed under, before the "Untitled session"
/// fallback the caller localizes.
///
/// The chain: the session's own title, then what the structure parse found
/// (its title, its first prompt), then the index's summary line. A title
/// that is really an identifier is skipped at every step — the bare id, and
/// the placeholder the kit's AntiGravity adapter writes when neither side
/// store nor the first steps gave it a title (`Conversation 6529ee47…`, the
/// head of the conversation UUID). The id is one click away in the header.
public enum SessionDisplayTitle {
    public static func resolve(summary: SessionSummary, listingTitle: String?) -> String? {
        if let title = cleaned(summary.title), !isPlaceholder(title, for: summary) {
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

    /// Whether `title` only restates the session's id.
    public static func isPlaceholder(_ title: String, for summary: SessionSummary) -> Bool {
        if title == summary.sessionID { return true }
        if summary.provider == .antigravity, title == antigravityFallbackTitle(sessionID: summary.sessionID) {
            return true
        }
        return false
    }

    /// The kit's `AntigravitySessionAdapter.fallbackTitle(sessionID:)`,
    /// which is internal to the kit: "Conversation " + the first eight
    /// characters of the id's first dash-separated group + "…".
    public static func antigravityFallbackTitle(sessionID: String) -> String {
        let head = sessionID.split(separator: "-").first.map(String.init) ?? sessionID
        return "Conversation \(String(head.prefix(8)))…"
    }

    private static func cleaned(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
