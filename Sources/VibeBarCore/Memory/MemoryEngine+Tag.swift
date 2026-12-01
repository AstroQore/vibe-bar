import Foundation

/// What `memory.tag` was asked to change on one note (§ 8).
public struct MemoryTagRequest: Sendable, Equatable {
    public var handle: String
    public var addTags: [String]
    public var removeTags: [String]
    public var addEntities: [String]
    public var removeEntities: [String]
    public var addAliases: [String]
    public var removeAliases: [String]
    public var evidence: [String]

    public init(
        handle: String,
        addTags: [String] = [],
        removeTags: [String] = [],
        addEntities: [String] = [],
        removeEntities: [String] = [],
        addAliases: [String] = [],
        removeAliases: [String] = [],
        evidence: [String] = []
    ) {
        self.handle = handle
        self.addTags = addTags
        self.removeTags = removeTags
        self.addEntities = addEntities
        self.removeEntities = removeEntities
        self.addAliases = addAliases
        self.removeAliases = removeAliases
        self.evidence = evidence
    }

    var isEmpty: Bool {
        (addTags + removeTags + addEntities + removeEntities + addAliases + removeAliases).allSatisfy {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// Tags, entities and aliases: the names recall finds a note by (§ 6).
/// `memory.save` sets them on a new note; `memory.tag` changes them on an
/// existing one, rewriting only those front-matter keys.
extension MemoryEngine {
    /// At most this many values per list in one call.
    static let maxListValues = 8
    /// Longest tag or alias kept.
    static let maxNameLength = 80

    /// Obsidian tags: trimmed, a leading `#` dropped, inner whitespace a
    /// `-` (a tag holds no spaces), deduplicated case-insensitively.
    static func normalisedTags(_ raw: [String], limit: Int = maxListValues) -> [String] {
        let cleaned = raw.map { value -> String in
            var tag = value.trimmingCharacters(in: .whitespacesAndNewlines)
            while tag.hasPrefix("#") { tag.removeFirst() }
            return tag.split(whereSeparator: \.isWhitespace).joined(separator: "-")
        }
        return normalisedNames(cleaned, limit: limit)
    }

    /// Trimmed, non-empty, at most `maxNameLength` characters, deduplicated
    /// case-insensitively (first spelling kept), at most `limit`.
    static func normalisedNames(_ raw: [String], limit: Int = maxListValues) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for value in raw {
            let name = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            out.append(name)
            if out.count == limit { break }
        }
        return out
    }

    /// The hub key an `entities` value links.
    static func entityKey(_ entity: String) -> String {
        MemoryMarkdown.frontMatterLink(entity)?.key ?? MemoryMarkdown.linkKey(entity)
    }

    /// `"[[slug]]"` links for the requested hubs: each must be one current
    /// hub (not cold, not archived or superseded) in `domain`. Nothing is
    /// created; the first slug that fails refuses the call (§ 7).
    func resolveEntityLinks(
        _ raw: [String], domain: String?, excludingPath: String?
    ) -> Result<[String], MemoryVaultWriteError> {
        var links: [String] = []
        var seen = Set<String>()
        for value in raw {
            let given = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !given.isEmpty else { continue }
            let key = Self.entityKey(given.hasPrefix("[[") ? given : "[[\(given)]]")
            guard seen.insert(key).inserted else { continue }
            guard links.count < Self.maxListValues else { break }
            let hubs = index.records(basenameKey: key).filter {
                $0.isHub && ($0.folderClass == .normal || $0.folderClass == .segregated)
            }
            guard let hub = hubs.first else {
                return .failure(MemoryVaultWriteError("Entity '\(given)': no hub named \(key). Entities link existing hubs only; "
                    + "create the hub first with memory.save (kind 'hub', project '\(key)') or leave it out."))
            }
            guard hubs.count == 1 else {
                return .failure(MemoryVaultWriteError("Entity '\(given)': several hubs are named \(key) "
                    + "(\(hubs.map(\.path).joined(separator: ", "))); resolve the duplicate basename first."))
            }
            guard hub.statusValue == .active else {
                return .failure(MemoryVaultWriteError("Entity '\(given)': the hub \(key) is \(hub.statusValue.rawValue); link a current hub."))
            }
            guard hub.domain == domain else {
                let side = domain.map { "the domain '\($0)'" } ?? "outside every domain"
                let hubSide = hub.domain.map { "the domain '\($0)'" } ?? "outside every domain"
                return .failure(MemoryVaultWriteError("Entity '\(given)': the note is \(side) and the hub \(key) is \(hubSide); "
                    + "the engine never links across a domain boundary (docs/memory-engine.md § 7)."))
            }
            guard hub.path != excludingPath else {
                return .failure(MemoryVaultWriteError("Entity '\(given)' is the note itself."))
            }
            links.append("[[\(key)]]")
        }
        return .success(links)
    }

    // MARK: memory.tag

    public func tag(_ request: MemoryTagRequest) async -> MemoryWriteResult {
        await serializedWrite { await self.performTag(request) }
    }

    private func tagRefusal(_ message: String) -> MemoryWriteResult {
        MemoryWriteResult(action: .refused, id: nil, title: nil, path: nil, link: nil, related: [], message: message)
    }

    private func performTag(_ request: MemoryTagRequest) -> MemoryWriteResult {
        guard !request.isEmpty else {
            return tagRefusal("Pass at least one of addTags, removeTags, addEntities, removeEntities, addAliases, removeAliases. "
                + "Evidence alone is added with memory.verify. Nothing was changed.")
        }
        let inputs = request.addTags + request.removeTags + request.addEntities + request.removeEntities
            + request.addAliases + request.removeAliases + request.evidence
        if let kind = MemorySecretScanner.finding(in: inputs) {
            return tagRefusal("A value looks like it contains a credential (\(kind)). Nothing was changed.")
        }
        guard reloadVaultConfig() else { return tagRefusal("The vault is not available.") }
        guard let record = record(handle: request.handle) else {
            return tagRefusal("No note with id '\(request.handle)'. Nothing was changed.")
        }
        guard record.folderClass == .normal || record.folderClass == .segregated else {
            return tagRefusal("\(record.handle) is in a cold folder, which the engine never rewrites. Distill what still matters "
                + "into a new note with memory.save. Nothing was changed.")
        }
        guard record.statusValue != .archived else {
            return tagRefusal("\(record.handle) is archived; tag the current note instead. Nothing was changed.")
        }
        let folder = record.path.split(separator: "/").dropLast().joined(separator: "/")
        if let crossing = crossDomainLink(in: request.evidence, destination: record.domain, scopeHint: false, folder: folder) {
            return tagRefusal(crossing)
        }

        // The lists as they are on disk now (Obsidian or Sync may have changed
        // them since the last index pass), read once; the write below starts
        // from this same text, so nothing added meanwhile is lost.
        let original: String
        do {
            original = try files.read(record.path)
        } catch {
            return tagRefusal("\(record.handle) could not be read (\(error.localizedDescription)). Nothing was changed.")
        }
        let document = MemoryNoteDocument(text: original)
        // A key this call would change must read as a list (or be absent):
        // YAML this reader keeps raw (a wrapped flow list, a block scalar) is
        // never taken for an empty list and rewritten.
        let touched: [(String, Bool)] = [
            ("tags", !(request.addTags + request.removeTags).isEmpty),
            ("aliases", !(request.addAliases + request.removeAliases).isEmpty),
            ("entities", !(request.addEntities + request.removeEntities).isEmpty),
            ("evidence", !request.evidence.isEmpty)
        ]
        for (key, changes) in touched where changes {
            guard let value = document.value(key) else { continue }
            switch value {
            case .list, .null, .string: continue
            default:
                return tagRefusal("'\(key)' in \(record.handle) is written in a form this tool cannot edit safely (for example "
                    + "a list wrapped over several lines); fix it in Obsidian as a one-line [a, b] or a '- item' list. Nothing was changed.")
            }
        }
        func list(_ key: String) -> [String] {
            document.value(key)?.listValue?.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        }
        let currentTags = list("tags")
        let currentAliases = list("aliases")
        let currentEntities = list("entities")

        // Tags.
        let removeTags = Set(Self.normalisedTags(request.removeTags, limit: Int.max).map { $0.lowercased() })
        var tags = currentTags.filter { !removeTags.contains(Self.normalisedTags([$0]).first?.lowercased() ?? $0.lowercased()) }
        let removedTags = currentTags.filter { !tags.contains($0) }
        let presentTags = Set(tags.map { $0.lowercased() })
        let addedTags = Self.normalisedTags(request.addTags).filter { !presentTags.contains($0.lowercased()) }
        tags += addedTags

        // Aliases.
        let removeAliases = Set(Self.normalisedNames(request.removeAliases, limit: Int.max).map { $0.lowercased() })
        var aliases = currentAliases.filter { !removeAliases.contains($0.lowercased()) }
        let removedAliases = currentAliases.filter { !aliases.contains($0) }
        let presentAliases = Set(aliases.map { $0.lowercased() })
        let addedAliases = Self.normalisedNames(request.addAliases).filter { !presentAliases.contains($0.lowercased()) }
        aliases += addedAliases

        // Entities: the scope's own hub link stays (memory.rehome moves it).
        let scopeKey = record.scopeValue.slug.map(MemoryMarkdown.linkKey)
        let removeKeys = Set(request.removeEntities.map { value -> String in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return Self.entityKey(trimmed.hasPrefix("[[") ? trimmed : "[[\(trimmed)]]")
        }.filter { !$0.isEmpty })
        if let scopeKey, removeKeys.contains(scopeKey) {
            return tagRefusal("[[\(scopeKey)]] is the hub of the note's scope (\(record.scope)); memory.rehome files it under "
                + "another hub. Nothing was changed.")
        }
        var entities = currentEntities.filter { !removeKeys.contains(Self.entityKey($0)) }
        let removedEntities = currentEntities.filter { !entities.contains($0) }
        let newLinks: [String]
        switch resolveEntityLinks(request.addEntities, domain: record.domain, excludingPath: record.path) {
        case let .failure(error): return tagRefusal(error.message + " Nothing was changed.")
        case let .success(links): newLinks = links
        }
        let presentKeys = Set(entities.map(Self.entityKey))
        let addedEntities = newLinks.filter { !presentKeys.contains(Self.entityKey($0)) }
        entities += addedEntities

        // Evidence is appended, like a merge.
        let existingEvidence = list("evidence")
        // Evidence is kept whole (paths, commands and URLs run long):
        // trimmed and deduplicated only, as memory.save and memory.verify do.
        var seenEvidence = Set(existingEvidence)
        let addedEvidence = request.evidence
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seenEvidence.insert($0).inserted }

        var updates: [(String, MemoryYAMLValue)] = []
        if tags != currentTags { updates.append(("tags", .list(tags))) }
        if entities != currentEntities { updates.append(("entities", .list(entities))) }
        if aliases != currentAliases { updates.append(("aliases", .list(aliases))) }
        if !addedEvidence.isEmpty { updates.append(("evidence", .list(existingEvidence + addedEvidence))) }
        var changes: [String] = []
        func describe(_ name: String, added: [String], removed: [String]) {
            var parts: [String] = []
            if !added.isEmpty { parts.append("+" + added.joined(separator: ", +")) }
            if !removed.isEmpty { parts.append("−" + removed.joined(separator: ", −")) }
            if !parts.isEmpty { changes.append("\(name) " + parts.joined(separator: ", ")) }
        }
        describe("tags", added: addedTags, removed: removedTags)
        describe("entities", added: addedEntities, removed: removedEntities)
        describe("aliases", added: addedAliases, removed: removedAliases)
        if !addedEvidence.isEmpty { changes.append("evidence +\(addedEvidence.count)") }
        guard !updates.isEmpty else {
            return MemoryWriteResult(
                action: .tagged, id: record.handle, title: record.title, path: record.path, link: link(record.path),
                related: [], message: "Nothing changed: the note already has these tags, entities and aliases."
            )
        }
        updates.append(("updated", .string(clock.timestamp())))
        do {
            try updateFrontMatter(record, updates, from: original)
        } catch {
            return tagRefusal(error.localizedDescription)
        }
        return MemoryWriteResult(
            action: .tagged, id: record.handle, title: record.title, path: record.path, link: link(record.path),
            related: addedEntities.map(Self.entityKey),
            message: "Changed " + changes.joined(separator: "; ") + ". Only those front-matter keys and 'updated' were "
                + "rewritten; every other line is as it was."
        )
    }
}
