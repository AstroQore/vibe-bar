import Foundation

/// One retrieved chunk, ready to show an agent or the Workbench.
public struct MemorySearchItem: Hashable, Sendable, Encodable {
    public let id: String
    public let title: String
    public let path: String
    public let kind: String?
    public let scope: String
    public let status: String
    public let heading: String
    public let text: String
    public let trust: String
    public let link: String
    /// `stale` (volatile, verified > 30 days ago), `candidate`, `superseded`,
    /// `pinned`, `hub`, `graph` (added by graph expansion), `archive` (a
    /// cold-folder note: older source material).
    public let flags: [String]
    public let score: Double
    /// The query terms this note matched (§ 6), adjacent CJK pieces merged
    /// back into the words they came from. Empty for items not found by
    /// the query (a section's preferences, the project hub).
    public var matched: [String] = []

    /// The same item with another text (an excerpt).
    func withText(_ text: String) -> MemorySearchItem {
        var copy = MemorySearchItem(
            id: id, title: title, path: path, kind: kind, scope: scope, status: status, heading: heading,
            text: text, trust: trust, link: link, flags: flags, score: score
        )
        copy.matched = matched
        return copy
    }

    /// The same item as a one-line headline (no text): what `memory.context`
    /// shows of an item its budget cannot hold whole, so the agent still
    /// learns it exists and can `memory.read` its id.
    func headline() -> MemorySearchItem {
        var copy = MemorySearchItem(
            id: id, title: title, path: path, kind: kind, scope: scope, status: status, heading: "",
            text: "", trust: trust, link: link, flags: flags.contains("headline") ? flags : flags + ["headline"], score: score
        )
        copy.matched = matched
        return copy
    }

    var isHeadline: Bool { flags.contains("headline") }

    /// The same item with another score.
    func rescored(_ score: Double) -> MemorySearchItem {
        var copy = MemorySearchItem(
            id: id, title: title, path: path, kind: kind, scope: scope, status: status, heading: heading,
            text: text, trust: trust, link: link, flags: flags, score: score
        )
        copy.matched = matched
        return copy
    }
}

public struct MemorySearchResult: Sendable, Encodable {
    public let items: [MemorySearchItem]
    /// Relevant notes missing from the ranked list (budget or limit).
    public let omitted: Int
    public let notice: String?
    public var retryHint: String? = nil
    public var weakCandidates: [MemorySearchItem]? = nil
    /// Budgeted text for the first line; JSON keeps the original metadata.
    var firstListLine: String? = nil

    private enum CodingKeys: String, CodingKey {
        case items, omitted, notice, retryHint, weakCandidates
    }
}

public struct MemoryReadResult: Sendable, Encodable {
    public let id: String
    public let title: String
    public let path: String
    public let kind: String?
    public let scope: String
    public let status: String
    public let trust: String
    public let link: String
    public let section: String?
    public let text: String
    public let truncated: Bool
    public let totalCharacters: Int
    public let supersededBy: [String]
    /// Why the note was archived (`archived_reason`), when `memory.forget`
    /// recorded one.
    public var archivedReason: String? = nil
    /// The note an archived note's content now lives in (`merged_into`).
    public var mergedInto: String? = nil
}

public struct MemoryContextSection: Sendable, Encodable {
    public let title: String
    public let items: [MemorySearchItem]
}

public struct MemoryContextHub: Sendable, Encodable {
    public let title: String
    public let alias: String?
    public let id: String

    var line: String {
        "- " + MemoryFormatting.singleLine(title)
            + (alias.map { " · " + MemoryFormatting.singleLine($0) } ?? "") + " · id " + id
    }
}

struct MemoryCorrectionSection {
    static let heading = "## Recent corrections on this connection"
    let items: [MemorySessionCorrection]
    let omitted: Int
    let cost: Int

    init?(_ corrections: [MemorySessionCorrection], maxChars: Int) {
        guard !corrections.isEmpty else { return nil }
        // Heading, blank line, and the separator from the next section.
        var remaining = maxChars - Self.heading.count - 3
        var shown: [MemorySessionCorrection] = []
        for (offset, correction) in corrections.enumerated() {
            let lineCost = correction.line.count + 1
            let left = corrections.count - offset - 1
            let noticeCost = left > 0 ? Self.omission(left).count + 1 : 0
            guard lineCost + noticeCost <= remaining else { break }
            shown.append(correction)
            remaining -= lineCost
        }
        let omitted = corrections.count - shown.count
        self.items = shown
        self.omitted = omitted
        cost = Self.text(shown, omitted: omitted).count + 2
    }

    static func text(_ items: [MemorySessionCorrection], omitted: Int) -> String {
        var lines = items.map(\.line)
        if omitted > 0 { lines.append(omission(omitted)) }
        return heading + "\n\n" + lines.joined(separator: "\n")
    }

    private static func omission(_ count: Int) -> String {
        "-- \(count) more correction\(count == 1 ? "" : "s") did not fit; memory.wrapup lists those not saved yet."
    }

}

public struct MemoryContextResult: Sendable, Encodable {
    public let project: String?
    public let sections: [MemoryContextSection]
    var corrections: [MemorySessionCorrection]? = nil
    var correctionsOmitted: Int? = nil
    public var relatedHubs: [MemoryContextHub] = []
    public var relatedSkills: [String] = []
    public let omitted: Int
    public let notice: String?
}

struct MemoryWrapupResult: Sendable, Encodable {
    let entries: [MemoryWrapupEntry]
    var pendingCorrections: [MemorySessionCorrection]? = nil
    var correctionNext: String? = nil

    var text: String {
        let points = entries.map(\.line).joined(separator: "\n")
        guard let pendingCorrections, let correctionNext else { return points }
        return points + "\n\n## Corrections to review\n\n"
            + pendingCorrections.map(\.line).joined(separator: "\n") + "\n\n" + correctionNext
    }
}

struct MemoryWrapupEntry: Sendable, Encodable {
    enum Outcome: String, Sendable, Encodable {
        case alreadyKnown = "already-known"
        case possiblyKnown = "possibly-known"
        case new, conflict, credential, error
    }

    struct Related: Sendable, Encodable {
        let id: String
        let title: String
    }

    let point: Int
    let outcome: Outcome
    var id: String? = nil
    var title: String? = nil
    var related: [Related] = []
    var message: String? = nil

    var next: String {
        switch outcome {
        case .alreadyKnown, .credential: "No save needed"
        case .possiblyKnown: "Compare with memory.read. If it agrees, skip saving. If the note needs correction, use memory.supersede."
        case .new: "memory.save"
        case .error: "Correct this point or its scope before saving"
        case .conflict: "memory.supersede \(id ?? "") after verifying the correction"
        }
    }

    enum CodingKeys: String, CodingKey { case point, outcome, id, title, related, next, message }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(point, forKey: .point)
        try fields.encode(outcome, forKey: .outcome)
        try fields.encodeIfPresent(id, forKey: .id)
        try fields.encodeIfPresent(title, forKey: .title)
        try fields.encode(related, forKey: .related)
        try fields.encode(next, forKey: .next)
        try fields.encodeIfPresent(message, forKey: .message)
    }

    var line: String {
        let finding = switch outcome {
        case .alreadyKnown: "Already recorded: \(MemoryFormatting.singleLine(title ?? "")) (id \(id ?? ""))"
        case .possiblyKnown: "Possibly already recorded"
        case .new: "New"
        case .conflict: "Conflicts with \(MemoryFormatting.singleLine(title ?? "")) (id \(id ?? ""))"
        case .error: "Could not check: \(message ?? "")"
        case .credential: "Looks like a credential and cannot be stored"
        }
        let header = "\(point). \(finding) · Next: \(next)"
        let notes = related.map { "   - Related: \(MemoryFormatting.singleLine($0.title)) (id \($0.id))" }
        return ([header] + notes).joined(separator: "\n")
    }
}

public struct MemoryReviewEntry: Hashable, Sendable, Encodable {
    public enum Category: String, Sendable, Encodable, CaseIterable {
        case candidate, conflict, stale, oversized, nonconforming, duplicate, proposal, pending
        /// An active note outside every domain and cold folder, scoped
        /// `global`, with no tags, entities or aliases: recall can find it
        /// only by its body. Listed by the `memory.review` tool, not in the
        /// Workbench queue or its counts (it is upkeep, not a problem).
        case weaklyLinked = "weakly-linked"
        /// A recent zero or weak task query. Only shown by memory.review.
        case queryMiss = "query-miss"
        case missingAlias = "missing-alias"
    }

    public let category: Category
    public let id: String
    public let title: String
    public let path: String
    public let reason: String
    public let link: String
}

public struct MemoryReviewResult: Sendable, Encodable {
    public let entries: [MemoryReviewEntry]
    public let counts: [String: Int]
    public let omitted: Int
    /// One line per category present in `entries`: the next action an agent
    /// can take on it with the tools (`MemoryReviewEntry.Category.nextAction`).
    public var next: [String: String] = [:]
}

extension MemoryReviewEntry.Category {
    /// The next step for an entry of this category, in one short line. A
    /// gardener agent acts on it without asking the owner.
    public var nextAction: String {
        switch self {
        case .candidate:
            "memory.verify with evidence promotes it; memory.forget with 'why' drops it."
        case .conflict:
            "keep the true side: memory.supersede the wrong one (several ids allowed) or memory.forget it."
        case .stale:
            "re-check, then memory.verify with evidence; pass volatility 'stable' for a record of what happened."
        case .oversized:
            "no tool splits a body (a maintenance script does); memory.rehome or memory.supersede if it is misfiled or outdated."
        case .nonconforming:
            "fix the named keys in Obsidian; memory.rehome sets scope and hub, memory.verify sets volatility."
        case .duplicate:
            "memory.supersede the copies with one current note (ids: [...]), or memory.forget with mergedInto."
        case .proposal:
            "optional: act on the suggestion or leave it."
        case .pending:
            "open the file in Obsidian; a candidate replacement is finished by memory.verify with evidence."
        case .queryMiss:
            "find the note that should have matched, then use memory.tag with addAliases to add the user's words."
        case .missingAlias:
            "Use memory.tag with addAliases to add the names the user normally calls it."
        case .weaklyLinked:
            "memory.tag adds tags, entities (existing hub slugs) and aliases (other-language names, abbreviations) so recall finds it."
        }
    }
}

/// What a write tool did (§ 8: "answers with what it did … and why").
public struct MemoryWriteResult: Sendable, Encodable, Equatable {
    public enum Action: String, Sendable, Encodable, CaseIterable {
        case created
        case merged
        case alreadyKnown = "already-known"
        case superseded
        case candidate
        case notKept = "not-kept"
        case refused
        /// A multi-step write stopped part-way; the message says what is on
        /// disk and how to finish it.
        case incomplete
        case verified
        case archived
        /// `memory.rehome` moved the note to another hub.
        case rehomed
        /// `memory.save` with kind `hub` and `replaceLead` replaced a hub's
        /// lead paragraph.
        case updated
        /// `memory.tag` changed a note's tags, entities or aliases.
        case tagged
    }

    public let action: Action
    public let id: String?
    public let title: String?
    public let path: String?
    public let link: String?
    public let related: [String]
    public let message: String
    public var findabilityHint: String? = nil
    var correctionNotice: String? = nil
}

/// Rendering rules shared by every surface: trust tags (§ 6), Obsidian links
/// (§ 11), and the compact text form of a result.
public enum MemoryFormatting {
    /// `obsidian://open?vault=<id>&file=<path>`, both percent-encoded.
    public static func obsidianLink(vaultID: String, path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let vault = vaultID.addingPercentEncoding(withAllowedCharacters: allowed) ?? vaultID
        let file = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return "obsidian://open?vault=\(vault)&file=\(file)"
    }

    /// The tag an agent can act on, and whether the note is stale.
    public static func trust(for record: MemoryNoteRecord, clock: MemoryClock) -> (tag: String, stale: Bool) {
        let tag = warmTrust(for: record, clock: clock)
        // A cold-folder note is older source material: said first (§ 6).
        guard record.folderClass == .cold, tag.tag.hasPrefix("[") else { return tag }
        return ("[archive · " + tag.tag.dropFirst(), tag.stale)
    }

    private static func warmTrust(for record: MemoryNoteRecord, clock: MemoryClock) -> (tag: String, stale: Bool) {
        let status = record.statusValue
        if status == .superseded {
            let by = record.supersededBy.first.map { " by \($0)" } ?? ""
            return ("[\(record.domain.map { "\($0) · " } ?? "")superseded\(by) · do not rely on it]", false)
        }
        let domain = record.domain.map { "\($0) · " } ?? ""
        let candidate = domain + (status == .candidate ? "candidate · " : "")
        let verifiedDate = clock.parse(record.verified)
        let verifiedDay = verifiedDate.map { clock.day($0) }
        if record.volatility == MemoryVolatility.volatile.rawValue {
            if let verifiedDate, let verifiedDay {
                if clock.now().timeIntervalSince(verifiedDate) > MemoryLifecyclePolicy.volatileStaleAfter {
                    return ("[\(candidate)volatile · verified \(verifiedDay) · re-check before relying on it]", true)
                }
                return ("[\(candidate)volatile · verified \(verifiedDay)]", false)
            }
            return ("[\(candidate)volatile · unverified · re-check before relying on it]", true)
        }
        switch record.source.flatMap(MemorySource.init(rawValue:)) {
        case .verified?:
            return (verifiedDay.map { "[\(candidate)verified \($0)]" } ?? "[\(candidate)verified]", false)
        case .userStated?:
            return ("[\(candidate)user-stated]", false)
        case .inferred?:
            return ("[\(candidate)inferred]", false)
        case .unverified?, nil:
            return ("[\(candidate)unverified]", false)
        }
    }

    // MARK: Compact text

    public static func text(_ item: MemorySearchItem, index: Int? = nil) -> String {
        var header = index.map { "[\($0)] " } ?? "- "
        header += item.title
        var facets: [String] = []
        if let kind = item.kind { facets.append(kind) }
        facets.append(item.scope)
        header += " · " + facets.joined(separator: " · ") + " " + item.trust
        var lines = [header, "  id \(item.id) · \(item.link)"]
        if !item.matched.isEmpty { lines.append("  matched: " + item.matched.joined(separator: ", ")) }
        if !item.heading.isEmpty { lines.append("  § " + item.heading) }
        lines.append(item.text)
        return lines.joined(separator: "\n")
    }

    /// An item as `memory.context` shows it: like `text(_:index:)` without
    /// the `obsidian://` link (the id is what `memory.read` takes, and the
    /// link cost a brief 100+ characters per item); a headline item is one
    /// line.
    public static func contextText(_ item: MemorySearchItem) -> String {
        var header = "- " + item.title
        var facets: [String] = []
        if let kind = item.kind { facets.append(kind) }
        facets.append(item.scope)
        header += " · " + facets.joined(separator: " · ") + " " + item.trust
        if item.isHeadline {
            header += " · id \(item.id)"
            if !item.matched.isEmpty { header += " · matched: " + item.matched.joined(separator: ", ") }
            return header
        }
        var lines = [header, "  id \(item.id)"]
        if !item.matched.isEmpty { lines.append("  matched: " + item.matched.joined(separator: ", ")) }
        if !item.heading.isEmpty { lines.append("  § " + item.heading) }
        lines.append(item.text)
        return lines.joined(separator: "\n")
    }

    public static func text(_ result: MemorySearchResult) -> String {
        guard !result.items.isEmpty else {
            return result.notice ?? "No memory matched."
        }
        var parts = result.items.enumerated().map { text($1, index: $0 + 1) }
        if result.omitted > 0 {
            parts.append("-- \(result.omitted) more match(es) did not fit maxChars.")
        }
        if let notice = result.notice { parts.append("-- note: " + notice) }
        return parts.joined(separator: "\n\n")
    }

    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func searchListLine(_ item: MemorySearchItem, rank: Int, maxChars: Int? = nil) -> String {
        let title = singleLine(item.title)
        let prefix = "[\(rank)] "
        let id = "id \(singleLine(item.id))"
        let metadata = " · \(item.kind ?? "note") · \(singleLine(item.scope)) \(singleLine(item.trust)) · \(id)"
        let matchedLabel = " · matched: "
        let matched = item.matched.isEmpty ? "—" : singleLine(item.matched.joined(separator: ", "))
        let full = prefix + title + metadata + matchedLabel + matched
        guard let maxChars, full.count > maxChars else { return full }

        func clipped(_ text: String, to length: Int) -> String {
            text.count <= length ? text : String(text.prefix(length - 1)) + "…"
        }

        let titleBudget = maxChars - prefix.count - metadata.count
        guard titleBudget > 0 else { return prefix + id }
        let line = prefix + clipped(title, to: titleBudget) + metadata
        let matchedBudget = maxChars - line.count - matchedLabel.count
        return matchedBudget > 0 ? line + matchedLabel + clipped(matched, to: matchedBudget) : line
    }

    static let searchExcerptHeading = "## Excerpts"
    static let searchWeakHeading = "## Weak matches (below the relevance floor)"

    static func searchExcerpt(_ item: MemorySearchItem, rank: Int) -> String {
        let heading = item.heading.isEmpty ? "" : " § " + singleLine(item.heading)
        return "[\(rank)]\(heading)\n\(item.text)"
    }

    static func searchOmission(_ count: Int) -> String {
        "-- \(count) more match(es) did not fit the ranked list (limit or maxChars)."
    }

    static func rankedSearchText(_ result: MemorySearchResult) -> String {
        var parts: [String] = []
        func listText(_ items: [MemorySearchItem]) -> String {
            items.enumerated().map { offset, item in
                (offset == 0 ? result.firstListLine : nil) ?? searchListLine(item, rank: offset + 1)
            }.joined(separator: "\n")
        }
        if !result.items.isEmpty { parts.append(listText(result.items)) }
        let excerpts = result.items.enumerated().compactMap { offset, item in
            item.isHeadline ? nil : searchExcerpt(item, rank: offset + 1)
        }
        if !excerpts.isEmpty { parts.append(searchExcerptHeading + "\n\n" + excerpts.joined(separator: "\n\n")) }
        if result.omitted > 0 { parts.append(searchOmission(result.omitted)) }
        if let notice = result.notice { parts.append(notice) }
        if let weak = result.weakCandidates { parts.append(searchWeakHeading + "\n\n" + listText(weak)) }
        if let hint = result.retryHint { parts.append(hint) }
        return parts.joined(separator: "\n\n")
    }

    public static func text(_ result: MemoryContextResult) -> String {
        var parts: [String] = []
        if let corrections = result.corrections {
            parts.append(MemoryCorrectionSection.text(corrections, omitted: result.correctionsOmitted ?? 0))
        }
        if let project = result.project { parts.append("Project: \(project)") }
        for section in result.sections where !section.items.isEmpty {
            // Headlines in a row read as a list: one line each.
            var body = ""
            for (offset, item) in section.items.enumerated() {
                if offset > 0 { body += item.isHeadline && section.items[offset - 1].isHeadline ? "\n" : "\n\n" }
                body += contextText(item)
            }
            parts.append("## " + section.title + "\n\n" + body)
        }
        if !result.relatedHubs.isEmpty {
            parts.append(MemoryContextMap.hubHeading + result.relatedHubs.map(\.line).joined(separator: "\n"))
        }
        if !result.relatedSkills.isEmpty {
            parts.append(MemoryContextMap.skillHeading + result.relatedSkills.map { "- " + $0 }.joined(separator: "\n"))
        }
        let shownItems = result.sections.contains { !$0.items.isEmpty }
            || !result.relatedHubs.isEmpty || !result.relatedSkills.isEmpty
        if !shownItems, result.omitted == 0 { parts.append("No memory for this task yet.") }
        if result.omitted > 0 {
            parts.append(shownItems
                ? "-- \(result.omitted) more relevant item(s) did not fit maxChars or a section's cap; memory.search finds them."
                : "-- \(result.omitted) relevant item(s) did not fit maxChars. Omit maxChars (the default is sized for a "
                    + "start-of-task brief) or call memory.search with 2–4 specific keywords.")
        }
        if let notice = result.notice { parts.append("-- note: " + notice) }
        return parts.joined(separator: "\n\n")
    }

    public static func text(_ result: MemoryReadResult) -> String {
        var header = "\(result.title) · \(result.kind ?? "note") · \(result.scope) · \(result.status) \(result.trust)"
        if !result.supersededBy.isEmpty { header += "\nsuperseded by \(result.supersededBy.joined(separator: ", "))" }
        if let reason = result.archivedReason { header += "\narchived because: \(reason)" }
        if let merged = result.mergedInto { header += "\nmerged into \(merged)" }
        var out = header + "\nid \(result.id) · \(result.link)"
        if let section = result.section { out += "\n§ " + section }
        out += "\n\n" + result.text
        if result.truncated {
            out += "\n\n-- truncated at maxChars (\(result.totalCharacters) characters in all); pass 'section' or a larger 'maxChars'."
        }
        return out
    }

    public static func text(_ result: MemoryReviewResult) -> String {
        guard !result.entries.isEmpty else { return "The review queue is empty." }
        let summary = MemoryReviewEntry.Category.allCases.compactMap { category -> String? in
            guard let count = result.counts[category.rawValue], count > 0 else { return nil }
            return "\(category.rawValue) \(count)"
        }.joined(separator: " · ")
        var lines = ["Review queue: " + summary]
        for entry in result.entries {
            if entry.category == .queryMiss {
                lines.append("- [query-miss] \(singleLine(entry.title)) · \(entry.reason)")
            } else {
                lines.append("- [\(entry.category.rawValue)] \(entry.title) (id \(entry.id)): \(entry.reason)\n  \(entry.link)")
            }
        }
        if result.omitted > 0 { lines.append("-- \(result.omitted) more entr(ies) beyond 'limit'.") }
        let shown = MemoryReviewEntry.Category.allCases.filter { category in result.entries.contains { $0.category == category } }
        if !shown.isEmpty {
            lines.append("Next:")
            lines += shown.map { "  \($0.rawValue): \($0.nextAction)" }
        }
        return lines.joined(separator: "\n")
    }

    public static func text(_ result: MemoryWriteResult) -> String {
        var lines = ["\(result.action.rawValue): \(result.message)"]
        if let id = result.id {
            var line = "id \(id)"
            if let title = result.title { line += " · \(title)" }
            lines.append(line)
        }
        if let link = result.link { lines.append(link) }
        if !result.related.isEmpty { lines.append("related: " + result.related.joined(separator: ", ")) }
        if let hint = result.findabilityHint { lines.append(hint) }
        if let notice = result.correctionNotice { lines.append(notice) }
        return lines.joined(separator: "\n")
    }
}
