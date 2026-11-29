import Foundation

/// Request minimisation for the model applications: every piece of text an
/// application puts in a `DecisionRequest` goes through here first.
///
/// Credential-shaped values (`VisibleSecretRedactor`), email addresses
/// (`EmailMasker`) and long opaque runs (`SafeLog.sanitize`) are masked,
/// whitespace is collapsed, and the result is cut to `limit` characters. The
/// home directory is written as `~`, so a path says where in the user's tree
/// something is without saying whose tree it is.
public enum InsightText {
    public enum Keep: Sendable {
        /// The beginning of the text (titles, descriptions).
        case head
        /// The end of the text (the last thing an agent said).
        case tail
    }

    public static func excerpt(
        _ raw: String?,
        limit: Int,
        keep: Keep = .head,
        homeDirectory: String? = nil
    ) -> String? {
        guard var text = raw, limit > 0 else { return nil }
        if let home = homeDirectory?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !home.isEmpty {
            text = text.replacingOccurrences(of: "/" + home, with: "~")
        }
        text = VisibleSecretRedactor.redact(text) ?? text
        text = ProviderDiagnosticRedactor.maskEmails(in: text)
        text = SafeLog.sanitize(text)
        text = collapseWhitespace(text)
        guard !text.isEmpty else { return nil }
        guard text.count > limit else { return text }
        switch keep {
        case .head:
            return String(text.prefix(max(1, limit - 1))) + "…"
        case .tail:
            return "…" + String(text.suffix(max(1, limit - 1)))
        }
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Lowercased words of at least `minimumLength` letters or digits —
    /// what the rules match keywords and project names against.
    public static func words(_ text: String?, minimumLength: Int = 2) -> [String] {
        guard let text else { return [] }
        return text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-_.")) }
            .filter { $0.count >= minimumLength }
    }
}
