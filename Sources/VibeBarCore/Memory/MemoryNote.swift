import Foundation

/// A note as the index sees it: front matter interpreted, body split, links
/// collected, problems listed. Built from whatever is on disk — a note the
/// engine did not write is indexed exactly as it is, and its problems are
/// reported rather than repaired.
public struct MemoryParsedNote: Sendable, Equatable {
    /// Vault-relative, `/`-separated.
    public let relativePath: String
    public let basename: String
    public let folderClass: MemoryFolderClass
    public let id: String?
    public let kindRaw: String?
    public let title: String
    public let statusRaw: String?
    public let scopeRaw: String?
    public let entities: [String]
    public let origin: String?
    public let author: String?
    public let created: String?
    public let updated: String?
    public let verified: String?
    public let volatilityRaw: String?
    public let confidence: String?
    public let sourceRaw: String?
    public let supersedes: [String]
    public let supersededBy: [String]
    public let contradicts: [String]
    public let evidence: [String]
    public let pinned: Bool
    public let tags: [String]
    public let body: String
    public let headings: [MemoryHeading]
    public let links: [MemoryWikilink]
    public let issues: [MemoryNoteIssue]
    public let characterCount: Int

    public var kind: MemoryNoteKind? { kindRaw.flatMap(MemoryNoteKind.init(rawValue:)) }
    /// A note without a valid status counts as active: it is the user's.
    public var status: MemoryNoteStatus { statusRaw.flatMap(MemoryNoteStatus.init(rawValue:)) ?? .active }
    public var scope: MemoryScope { MemoryScope(raw: scopeRaw ?? "global") }
    public var volatility: MemoryVolatility? { volatilityRaw.flatMap(MemoryVolatility.init(rawValue:)) }
    public var source: MemorySource? { sourceRaw.flatMap(MemorySource.init(rawValue:)) }
    /// A hub by kind, or by living in `hubs/`.
    public var isHub: Bool {
        kind == .hub || relativePath.hasPrefix("hubs/") || relativePath.contains("/hubs/")
    }
}

public enum MemoryNoteParser {
    /// Keys § 4 marks required.
    public static let requiredKeys = [
        "id", "kind", "title", "status", "scope", "origin", "author",
        "created", "updated", "volatility", "confidence", "source"
    ]

    public static func parse(
        relativePath: String,
        text: String,
        folderClass: MemoryFolderClass
    ) -> MemoryParsedNote {
        let document = MemoryNoteDocument(text: text)
        let basename = MemoryVaultPaths.basename(of: relativePath)
        var issues: [MemoryNoteIssue] = []

        if !document.hasFrontMatter {
            issues.append(MemoryNoteIssue(.noFrontMatter, "no YAML front matter"))
        } else {
            if document.unparsedLineCount > 0 {
                issues.append(MemoryNoteIssue(
                    .unparsedFrontMatter, "\(document.unparsedLineCount) front-matter line(s) not understood"
                ))
            }
            for key in requiredKeys where document.value(key) == nil {
                issues.append(MemoryNoteIssue(.missingKey, key))
            }
        }

        func string(_ key: String) -> String? {
            guard let value = document.string(key)?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
                return nil
            }
            return value
        }
        func list(_ key: String) -> [String] {
            document.value(key)?.listValue?.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        }
        func checkEnum<T: RawRepresentable>(_ key: String, _ type: T.Type) where T.RawValue == String {
            if let raw = string(key), T(rawValue: raw) == nil {
                issues.append(MemoryNoteIssue(.invalidValue, "\(key): \(raw)"))
            }
        }

        let id = string("id")
        if let id, !MemoryULID.isValid(id) {
            issues.append(MemoryNoteIssue(.invalidID, "id is not a 26-character ULID"))
        }
        checkEnum("kind", MemoryNoteKind.self)
        checkEnum("status", MemoryNoteStatus.self)
        checkEnum("origin", MemoryOrigin.self)
        checkEnum("volatility", MemoryVolatility.self)
        checkEnum("confidence", MemoryConfidence.self)
        checkEnum("source", MemorySource.self)
        if let scope = string("scope"), !MemoryScope(raw: scope).isValid {
            issues.append(MemoryNoteIssue(.invalidValue, "scope: \(scope)"))
        }

        let body = document.body
        let entities = list("entities")
        let scope = MemoryScope(raw: string("scope") ?? "global")
        if let slug = scope.slug {
            let linked = entities.compactMap { MemoryMarkdown.frontMatterLink($0)?.key ?? MemoryMarkdown.linkKey($0) }
            if !linked.contains(slug.lowercased()) {
                issues.append(MemoryNoteIssue(.scopeWithoutHub, "scope \(scope.raw) does not link [[\(slug)]] in entities"))
            }
        }
        let supersededBy = list("superseded_by")
        if string("status") == MemoryNoteStatus.superseded.rawValue, supersededBy.isEmpty {
            issues.append(MemoryNoteIssue(.supersededWithoutLink, "status superseded without superseded_by"))
        }
        let characters = text.count
        if characters > MemoryNoteSize.warnAbove {
            issues.append(MemoryNoteIssue(.oversized, "\(characters) characters; consider splitting"))
        }
        if MemoryVaultPaths.isSyncConflictCopy(relativePath) {
            issues.append(MemoryNoteIssue(.syncConflictCopy, "looks like a sync conflict copy"))
        }

        let headings = MemoryMarkdown.headings(in: body)
        let title = string("title")
            ?? headings.first(where: { $0.level == 1 })?.text
            ?? basename

        var links = MemoryMarkdown.wikilinks(in: body)
        for entity in entities {
            if let link = MemoryMarkdown.frontMatterLink(entity) { links.append(link) }
        }

        return MemoryParsedNote(
            relativePath: relativePath,
            basename: basename,
            folderClass: folderClass,
            id: id,
            kindRaw: string("kind"),
            title: title,
            statusRaw: string("status"),
            scopeRaw: string("scope"),
            entities: entities,
            origin: string("origin"),
            author: string("author"),
            created: string("created"),
            updated: string("updated"),
            verified: string("verified"),
            volatilityRaw: string("volatility"),
            confidence: string("confidence"),
            sourceRaw: string("source"),
            supersedes: list("supersedes"),
            supersededBy: supersededBy,
            contradicts: list("contradicts"),
            evidence: list("evidence"),
            pinned: document.value("pinned")?.boolValue ?? false,
            tags: list("tags"),
            body: body,
            headings: headings,
            links: links,
            issues: issues,
            characterCount: characters
        )
    }
}

// MARK: - ULID

/// 26-character Crockford base32 ULIDs: 48 bits of milliseconds, 80 random.
public enum MemoryULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func make(date: Date = Date()) -> String {
        var generator = SystemRandomNumberGenerator()
        return make(date: date, using: &generator)
    }

    public static func make<G: RandomNumberGenerator>(date: Date, using generator: inout G) -> String {
        let millis = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        var chars: [Character] = []
        var time = millis
        var timeChars: [Character] = []
        for _ in 0..<10 {
            timeChars.append(alphabet[Int(time & 31)])
            time >>= 5
        }
        chars.append(contentsOf: timeChars.reversed())
        for _ in 0..<16 {
            chars.append(alphabet[Int(generator.next() & 31)])
        }
        return String(chars)
    }

    public static func isValid(_ text: String) -> Bool {
        guard text.count == 26 else { return false }
        let upper = text.uppercased()
        guard let first = upper.first, "01234567".contains(first) else { return false }
        return upper.allSatisfy { alphabet.contains($0) }
    }
}

// MARK: - Time

/// Timestamps and dates in the vault's timezone (`memory.json` `timezone`),
/// always written with an explicit offset (§ 4).
public struct MemoryClock: Sendable {
    public let timeZone: TimeZone
    public let now: @Sendable () -> Date

    public init(timeZone: TimeZone = .current, now: @escaping @Sendable () -> Date = { Date() }) {
        self.timeZone = timeZone
        self.now = now
    }

    /// `2026-11-30T14:05:09+08:00`.
    public func timestamp(_ date: Date? = nil) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date ?? now())
    }

    /// `2026-11-30`.
    public func day(_ date: Date? = nil) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date ?? now())
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public func year(_ date: Date? = nil) -> String { String(day(date).prefix(4)) }

    /// Reads a front-matter date or timestamp (`2026-11-30`, an ISO 8601
    /// timestamp with or without fractional seconds).
    public func parse(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime]
        if let date = full.date(from: raw) { return date }
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = full.date(from: raw) { return date }
        let dayOnly = DateFormatter()
        dayOnly.calendar = Calendar(identifier: .gregorian)
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.timeZone = timeZone
        dayOnly.dateFormat = "yyyy-MM-dd"
        return dayOnly.date(from: String(raw.prefix(10)))
    }
}
