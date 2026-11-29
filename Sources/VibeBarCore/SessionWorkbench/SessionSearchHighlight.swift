import Foundation

/// Where a search term occurs in a message, by the index's own rule.
///
/// The session index answers a search with an FTS5 `trigram` phrase match
/// (three characters or more) or a `LIKE` scan (shorter): both are a
/// case-insensitive substring match of the whole trimmed query, with no
/// word splitting — which is what makes CJK text and identifiers findable —
/// and no diacritic folding. The highlight follows that rule exactly, so
/// what is tinted is what was found.
///
/// Bounded twice, because it runs for a message the reader is looking at:
/// at most `limit` ranges, and only the first `scanLimit` UTF-16 units of
/// the text are searched. A multi-megabyte tool result is tinted where it
/// is drawn and no further.
public enum SessionSearchHighlight {
    public static let defaultLimit = 200
    public static let defaultScanLimit = 256 * 1024

    /// The query as the index matches it: trimmed; nil when nothing is left.
    public static func needle(_ query: String?) -> String? {
        guard let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Ranges of `query` in `text`, in order, not overlapping.
    public static func ranges(
        in text: NSString,
        query: String,
        limit: Int = defaultLimit,
        scanLimit: Int = defaultScanLimit
    ) -> [NSRange] {
        guard let needle = needle(query), limit > 0 else { return [] }
        let end = min(text.length, max(0, scanLimit))
        var out: [NSRange] = []
        var location = 0
        while out.count < limit, location < end {
            let found = text.range(
                of: needle,
                options: [.caseInsensitive],
                range: NSRange(location: location, length: end - location)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            out.append(found)
            location = found.location + found.length
        }
        return out
    }

    public static func ranges(
        in text: String,
        query: String,
        limit: Int = defaultLimit,
        scanLimit: Int = defaultScanLimit
    ) -> [Range<String.Index>] {
        ranges(in: text as NSString, query: query, limit: limit, scanLimit: scanLimit)
            .compactMap { Range($0, in: text) }
    }

    public static func contains(_ text: String?, query: String) -> Bool {
        guard let text, let needle = needle(query) else { return false }
        return text.range(of: needle, options: [.caseInsensitive]) != nil
    }
}
