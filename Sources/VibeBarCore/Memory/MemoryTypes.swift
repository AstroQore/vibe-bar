import Foundation

// The vocabulary of vault format 2 (`docs/memory-engine.md` § 4). Raw values
// are the exact spellings written into front matter, so they are part of the
// on-disk contract: renaming a case renames a word in every user's notes.

public enum MemoryNoteKind: String, Sendable, CaseIterable, Codable {
    case hub, fact, decision, incident, runbook, preference, capability, workstream, reference
}

public enum MemoryNoteStatus: String, Sendable, CaseIterable, Codable {
    case active, candidate, superseded, archived
}

public enum MemoryOrigin: String, Sendable, CaseIterable, Codable {
    case user, agent, distilled, imported
}

public enum MemoryVolatility: String, Sendable, CaseIterable, Codable {
    case stable, slow, volatile
}

public enum MemoryConfidence: String, Sendable, CaseIterable, Codable {
    case high, medium, low
}

public enum MemorySource: String, Sendable, CaseIterable, Codable {
    case verified
    case userStated = "user-stated"
    case inferred
    case unverified
}

/// Where a note sits relative to `_system/memory.json`'s folder lists. The
/// class is decided by the note's first path component only, so a rename in
/// Obsidian moves a note between classes exactly as the user would expect.
public enum MemoryFolderClass: String, Sendable, Codable {
    /// Ordinary notes, hubs, `user/`.
    case normal
    /// Segregated domains: the folders `memory.json` lists under `restricted`
    /// (default `company`). Searched like any note and tagged with their
    /// domain; the engine never cross-references them (§ 7).
    case segregated
    /// `cold` folders (default `archive`): searched only with `includeCold`,
    /// never rewritten (§ 2, § 3).
    case cold
    /// `_system/`: the marker, the brief and the views. Never a search result.
    case system
}

/// A note scope (`global`, `project:<slug>`, …, `company`).
public struct MemoryScope: Hashable, Sendable, CustomStringConvertible {
    public enum Prefix: String, Sendable, CaseIterable {
        case project, host, service, harness
    }

    public let raw: String

    public init(raw: String) { self.raw = raw.trimmingCharacters(in: .whitespaces) }

    public static let global = MemoryScope(raw: "global")
    public static let company = MemoryScope(raw: "company")

    public static func project(_ slug: String) -> MemoryScope { MemoryScope(raw: "project:\(slug)") }

    public var description: String { raw }

    /// The `project`/`host`/`service`/`harness` part, when there is one.
    public var prefix: Prefix? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        return Prefix(rawValue: String(raw[..<colon]))
    }

    /// The slug after the colon, which names the scope's hub.
    public var slug: String? {
        guard prefix != nil, let colon = raw.firstIndex(of: ":") else { return nil }
        let slug = String(raw[raw.index(after: colon)...])
        return slug.isEmpty ? nil : slug
    }

    public var isValid: Bool {
        raw == "global" || raw == "company" || (prefix != nil && slug != nil)
    }
}

/// A problem with a note the engine did not write. Reported in
/// `memory.review`, never fixed (§ 4: "reports (never fixes)").
public struct MemoryNoteIssue: Hashable, Sendable, Codable {
    public enum Code: String, Sendable, Codable {
        case noFrontMatter
        case unparsedFrontMatter
        case missingKey
        case invalidValue
        case invalidID
        case oversized
        case scopeWithoutHub
        case supersededWithoutLink
        case duplicateBasename
        case syncConflictCopy
    }

    public let code: Code
    public let detail: String

    public init(_ code: Code, _ detail: String) {
        self.code = code
        self.detail = detail
    }

    public var text: String { "\(code.rawValue): \(detail)" }
}

/// Size thresholds from § 4.
public enum MemoryNoteSize {
    /// Soft target for an atomic note.
    public static let softTarget = 4_000
    /// Above this the engine warns and suggests a split.
    public static let warnAbove = 12_000
}

/// Age thresholds from § 6 and § 10.
public enum MemoryLifecyclePolicy {
    /// A `candidate` untouched this long becomes `archived`.
    public static let candidateMaxAge: TimeInterval = 30 * 86_400
    /// A `volatile` note verified longer ago than this is flagged.
    public static let volatileStaleAfter: TimeInterval = 30 * 86_400
    /// Retrievals that make a runbook a skill proposal.
    public static let runbookSkillProposalHits = 5
}
