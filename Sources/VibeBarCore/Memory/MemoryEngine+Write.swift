import Foundation

public struct MemorySaveRequest: Sendable, Equatable {
    public var text: String
    public var title: String?
    public var kind: MemoryNoteKind?
    public var project: String?
    public var evidence: [String]
    public var source: MemorySource?
    public var why: String?
    /// A segregated domain (`company`) or a front-matter scope (`global`,
    /// `project:<slug>`, …). Names the note's domain explicitly (§ 7).
    public var scope: String?
    /// The caller's working directory: a project hub inside a segregated
    /// domain puts the note in that domain when `scope` is absent.
    public var cwd: String?
    /// The MCP client name (`initialize` → `clientInfo.name`), or `unknown`.
    public var author: String

    public init(
        text: String,
        title: String? = nil,
        kind: MemoryNoteKind? = nil,
        project: String? = nil,
        evidence: [String] = [],
        source: MemorySource? = nil,
        why: String? = nil,
        scope: String? = nil,
        cwd: String? = nil,
        author: String = "unknown"
    ) {
        self.scope = scope
        self.cwd = cwd
        self.text = text
        self.title = title
        self.kind = kind
        self.project = project
        self.evidence = evidence
        self.source = source
        self.why = why
        self.author = author
    }
}

/// The write pipeline (§ 9) and the three single-note tools (§ 8).
extension MemoryEngine {
    static let neighbourLimit = 5

    // MARK: Single writer

    /// Runs `operation` after every write queued before it. The actor alone
    /// is not enough: a write awaits the judge, and an actor is re-entrant
    /// across an `await`, so two saves could otherwise interleave between
    /// "find neighbours" and "write".
    func serializedWrite<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async -> T {
        let previous = writeTail
        let task = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        writeTail = Task { _ = await task.value }
        return await task.value
    }

    // MARK: memory.save

    public func save(_ request: MemorySaveRequest) async -> MemoryWriteResult {
        await serializedWrite { await self.performSave(request) }
    }

    private func performSave(_ request: MemorySaveRequest) async -> MemoryWriteResult {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return refusal("'text' is empty; nothing to remember.") }
        // 1. Refuse secrets.
        if let kind = MemorySecretScanner.finding(in: [text, request.title ?? "", request.why ?? ""] + request.evidence) {
            return refusal("The text looks like it contains a credential (\(kind)). Nothing was stored; save the fact without the secret.")
        }
        guard reloadVaultConfig() else { return refusal("The vault is not available (no format 2 _system/memory.json).") }

        // 2. Classify.
        let judge = configuration.judge
        let hints = MemoryClassificationHints(kind: request.kind, project: request.project, title: request.title)
        var classification: MemoryClassification
        do {
            classification = try await judge.classify(text, hints: hints)
        } catch {
            classification = (try? await MemoryRuleJudge().classify(text, hints: hints))
                ?? MemoryClassification(kind: .fact, scope: .global, volatility: .slow)
        }
        if let kind = request.kind { classification.kind = kind }
        // Domain attribution (§ 7): an explicit scope wins; then the judge,
        // when it is sure; then the cwd's project; otherwise outside.
        let domains = vaultConfig.restricted
        let scopeArgument = request.scope?.trimmingCharacters(in: .whitespaces)
        let cwdHub = request.cwd.flatMap { projectHub(forWorkingDirectory: $0) }
        var domain: String?
        var frontMatterScope: MemoryScope?
        if let scopeArgument, !scopeArgument.isEmpty {
            if domains.contains(scopeArgument) {
                domain = scopeArgument
            } else if MemoryScope(raw: scopeArgument).isValid, scopeArgument != MemoryScope.company.raw {
                frontMatterScope = MemoryScope(raw: scopeArgument)
            } else {
                return refusal("'scope' must be global, project:<slug>, host:<slug>, service:<slug>, harness:<slug> or one of the vault's segregated domains (\(domains.joined(separator: ", "))).")
            }
        } else {
            var verdict = MemoryDomainVerdict.uncertain
            if judge.isModelBacked, !domains.isEmpty {
                verdict = (try? await judge.domainCheck(text, domains: domains)) ?? .uncertain
            }
            switch verdict {
            case let .domain(name) where domains.contains(name): domain = name
            case .outside: domain = nil
            default: domain = cwdHub?.domain
            }
        }
        if let project = request.project, MemoryVaultPaths.kebab(project) != "note" {
            classification.scope = .project(MemoryVaultPaths.kebab(project))
        } else if let frontMatterScope {
            classification.scope = frontMatterScope
        } else if let cwdHub, cwdHub.domain == domain {
            classification.scope = .project(cwdHub.basename.lowercased())
        } else if domain != nil, classification.scope.slug == nil {
            classification.scope = domain == MemoryScope.company.raw ? .company : .global
        }
        guard classification.worthKeeping else {
            return MemoryWriteResult(
                action: .notKept, id: nil, title: nil, path: nil, link: nil, related: [],
                message: classification.reason ?? "The decision model judged this not worth keeping."
            )
        }

        // 3. Find neighbours in the same scope and the same domain.
        let neighbours = neighbourRecords(for: text, scope: classification.scope.raw, domain: domain)

        // 4. Relate.
        let candidates = neighbours.map { record in
            MemoryJudgeCandidate(
                handle: record.handle, title: record.title, kind: record.kind,
                scope: record.scope, text: statementText(record)
            )
        }
        var relations: [MemoryRelation] = []
        if !candidates.isEmpty {
            relations = (try? await judge.relate(text, to: candidates)) ?? []
            if relations.isEmpty { relations = (try? await MemoryRuleJudge().relate(text, to: candidates)) ?? [] }
        }
        func neighbour(_ relation: MemoryRelation) -> MemoryNoteRecord? {
            for (offset, value) in relations.enumerated() where value == relation && offset < neighbours.count {
                return neighbours[offset]
            }
            return nil
        }

        // 5. Trust.
        var source = request.source ?? .unverified
        var trustNote = ""
        if (source == .verified || source == .userStated) && request.evidence.isEmpty {
            source = .unverified
            trustNote = " Recorded as unverified: claiming '\(request.source!.rawValue)' needs evidence."
        }

        if let same = neighbour(.same) {
            let existingList = same.evidenceList(in: self)
            let existing = Set(existingList)
            let added = request.evidence.filter { !existing.contains($0) }
            guard !added.isEmpty else {
                return MemoryWriteResult(
                    action: .alreadyKnown, id: same.handle, title: same.title, path: same.path,
                    link: link(same.path), related: [],
                    message: "The vault already records this fact; nothing new to add."
                )
            }
            do {
                try updateFrontMatter(same, [
                    ("evidence", .list(existingList + added)),
                    ("updated", .string(clock.timestamp()))
                ])
            } catch {
                return refusal(error.localizedDescription)
            }
            return MemoryWriteResult(
                action: .merged, id: same.handle, title: same.title, path: same.path,
                link: link(same.path), related: [],
                message: "Same fact as an existing note: added \(added.count) evidence item(s) to it instead of creating a new note."
            )
        }

        let updated = neighbour(.update)
        let contradicted = relations.enumerated()
            .filter { $0.element == .contradicts && $0.offset < neighbours.count }
            .map { neighbours[$0.offset] }

        // 6. Write.
        let status: MemoryNoteStatus = contradicted.isEmpty ? .active : .candidate
        let confidence: MemoryConfidence = switch source {
        case .verified, .userStated: .high
        case .inferred: .medium
        case .unverified: .low
        }
        let draft = NoteDraft(
            title: request.title ?? Self.derivedTitle(text),
            kind: classification.kind,
            status: status,
            scope: classification.scope,
            entities: entityLinks(for: classification.scope, domain: domain),
            author: request.author,
            volatility: classification.volatility,
            confidence: confidence,
            source: source,
            supersedes: updated.map { [$0.handle] } ?? [],
            contradicts: contradicted.map(\.handle),
            evidence: request.evidence,
            text: text,
            why: request.why,
            domain: domain
        )
        let created: MemoryNoteRecord
        do {
            created = try createNote(draft)
        } catch {
            return refusal(error.localizedDescription)
        }
        if let updated {
            try? markSuperseded(updated, by: created.handle)
            return MemoryWriteResult(
                action: .superseded, id: created.handle, title: created.title, path: created.path,
                link: link(created.path), related: [updated.handle],
                message: "Recorded as an update: the new note supersedes \(updated.handle), which stays in the vault marked superseded.\(trustNote)"
            )
        }
        if !contradicted.isEmpty {
            return MemoryWriteResult(
                action: .candidate, id: created.handle, title: created.title, path: created.path,
                link: link(created.path), related: contradicted.map(\.handle),
                message: "Held as a candidate: it contradicts \(contradicted.count) existing note(s); both are in memory.review.\(trustNote)"
            )
        }
        let why = judge.isModelBacked ? "" : " No near-duplicate in the same scope."
        return MemoryWriteResult(
            action: .created, id: created.handle, title: created.title, path: created.path,
            link: link(created.path), related: [],
            message: "Created a new \(draft.kind.rawValue) note in \(draft.scope.raw).\(why)\(trustNote)"
        )
    }

    private func refusal(_ message: String) -> MemoryWriteResult {
        MemoryWriteResult(action: .refused, id: nil, title: nil, path: nil, link: nil, related: [], message: message)
    }

    /// The notes lexically closest to `text` in the same scope.
    func neighbourRecords(for text: String, scope: String, domain: String?) -> [MemoryNoteRecord] {
        let terms = Array(Set(MemoryIndexDatabase.ftsTerms(text))).sorted { $0.count > $1.count }.prefix(16)
        let classes: Set<MemoryFolderClass> = domain == nil ? [.normal] : [.segregated]
        var hits = terms.isEmpty ? [] : index.lexical(query: terms.joined(separator: " "), classes: classes, limit: 40)
        if hits.isEmpty { hits = titleAndTagMatches(text, classes: classes, limit: 20) }
        var result: [MemoryNoteRecord] = []
        var seen = Set<String>()
        for hit in hits where !seen.contains(hit.path) {
            seen.insert(hit.path)
            guard let record = index.record(path: hit.path),
                  record.scope == scope,
                  record.domain == domain,
                  record.statusValue != .archived, record.statusValue != .superseded,
                  !record.isHub
            else { continue }
            result.append(record)
            if result.count == Self.neighbourLimit { break }
        }
        return result
    }

    /// The statement a note makes: its body without the leading H1 and
    /// without the engine's own `## Why` / `## Evidence` sections.
    func statementText(_ record: MemoryNoteRecord) -> String {
        guard let text = try? files.read(record.path) else { return record.title }
        var body = MemoryNoteDocument(text: text).body
        for marker in ["\n## Why", "\n## Evidence"] {
            if let range = body.range(of: marker) { body = String(body[..<range.lowerBound]) }
        }
        let lines = body.components(separatedBy: "\n")
        let kept = lines.drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        let withoutTitle = kept.first?.hasPrefix("# ") == true ? kept.dropFirst() : kept
        return withoutTitle.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func derivedTitle(_ text: String) -> String {
        let firstLine = text.components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? text
        var title = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "#-* \t"))
        if title.count > 80 {
            let cut = title.prefix(80)
            if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > 40 {
                title = String(cut[..<space]) + "…"
            } else {
                title = String(cut) + "…"
            }
        }
        return title.isEmpty ? "Untitled" : title
    }

    // MARK: Creating notes

    struct NoteDraft {
        var title: String
        var kind: MemoryNoteKind
        var status: MemoryNoteStatus
        var scope: MemoryScope
        var entities: [String]
        var author: String
        var volatility: MemoryVolatility
        var confidence: MemoryConfidence
        var source: MemorySource
        var supersedes: [String]
        var contradicts: [String]
        var evidence: [String]
        var text: String
        var why: String?
        /// The segregated domain the note is written into, or `nil`.
        var domain: String?
    }

    /// `[[slug]]` for a scoped note — unless that hub lives in another
    /// domain: the engine never links across a domain boundary (§ 7).
    func entityLinks(for scope: MemoryScope, domain: String?) -> [String] {
        guard let slug = scope.slug else { return [] }
        let hubs = index.records(basenameKey: slug.lowercased())
        if !hubs.isEmpty, !hubs.contains(where: { $0.domain == domain }) { return [] }
        return ["[[\(slug)]]"]
    }

    /// One new file, named `<yyyy-mm-dd>-<kebab-title>-<4 hex>.md`, written
    /// to a temporary name and renamed without replacing anything (§ 9).
    func createNote(_ draft: NoteDraft) throws -> MemoryNoteRecord {
        let now = configuration.now()
        let id = MemoryULID.make(date: now)
        let timestamp = clock.timestamp(now)
        var fields: [(String, MemoryYAMLValue)] = [
            ("id", .string(id)),
            ("kind", .string(draft.kind.rawValue)),
            ("title", .string(draft.title)),
            ("status", .string(draft.status.rawValue)),
            ("scope", .string(draft.scope.raw))
        ]
        if !draft.entities.isEmpty { fields.append(("entities", .list(draft.entities))) }
        fields += [
            ("origin", .string(MemoryOrigin.agent.rawValue)),
            ("author", .string(Self.cleanAuthor(draft.author))),
            ("created", .string(timestamp)),
            ("updated", .string(timestamp))
        ]
        if draft.source == .verified { fields.append(("verified", .string(clock.day(now)))) }
        fields += [
            ("volatility", .string(draft.volatility.rawValue)),
            ("confidence", .string(draft.confidence.rawValue)),
            ("source", .string(draft.source.rawValue))
        ]
        if !draft.supersedes.isEmpty { fields.append(("supersedes", .list(draft.supersedes))) }
        if !draft.contradicts.isEmpty { fields.append(("contradicts", .list(draft.contradicts))) }
        if !draft.evidence.isEmpty { fields.append(("evidence", .list(draft.evidence))) }

        var body = "# \(draft.title)\n\n\(draft.text)\n"
        if let why = draft.why?.trimmingCharacters(in: .whitespacesAndNewlines), !why.isEmpty {
            body += "\n## Why\n\n\(why)\n"
        }
        let contents = MemoryNoteDocument.compose(fields: fields, body: body)
        let root = draft.domain.map { $0 + "/" + MemoryVaultPaths.notesFolder } ?? MemoryVaultPaths.notesFolder
        let folder = root + "/" + clock.year(now)
        var lastError: Error = MemoryVaultWriteError("Could not choose a unique file name.")
        for _ in 0..<8 {
            let name = MemoryVaultPaths.noteFileName(day: clock.day(now), title: draft.title, suffix: MemoryVaultPaths.randomSuffix())
            let path = folder + "/" + name
            // Basenames are unique vault-wide (§ 3).
            guard index.records(basenameKey: MemoryMarkdown.linkKey(name)).isEmpty else { continue }
            updateState { $0.pendingWrites.append(path) }
            defer { updateState { $0.pendingWrites.removeAll { $0 == path } } }
            do {
                try files.write(Data(contents.utf8), to: path, target: .newNote, config: vaultConfig, exclusive: true)
            } catch let error as MemoryVaultWriteError where error.message.contains("already exists") {
                lastError = error
                continue
            }
            reindex(path: path)
            SafeLog.info("Memory: created a \(draft.kind.rawValue) note (\(contents.count) characters)")
            guard let record = index.record(path: path) else {
                throw MemoryVaultWriteError("The note was written but could not be indexed.")
            }
            return record
        }
        throw lastError
    }

    static func cleanAuthor(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        return String(trimmed.prefix(80))
    }

    // MARK: Front-matter updates

    /// Re-reads the note, changes only the named keys, and writes the whole
    /// file back atomically (§ 12: "from the copy read just before the write").
    func updateFrontMatter(_ record: MemoryNoteRecord, _ updates: [(String, MemoryYAMLValue)]) throws {
        let text = try files.read(record.path)
        let updated = MemoryNoteDocument(text: text).setting(updates).render()
        guard updated != text else { return }
        updateState { $0.pendingWrites.append(record.path) }
        defer { updateState { $0.pendingWrites.removeAll { $0 == record.path } } }
        try files.write(Data(updated.utf8), to: record.path, target: .frontMatter, config: vaultConfig, exclusive: false)
        reindex(path: record.path)
        SafeLog.info("Memory: updated \(updates.map(\.0).joined(separator: ", ")) on one note")
    }

    func markSuperseded(_ old: MemoryNoteRecord, by newHandle: String) throws {
        try updateFrontMatter(old, [
            ("status", .string(MemoryNoteStatus.superseded.rawValue)),
            ("superseded_by", .list(Array(Set(old.supersededBy + [newHandle])).sorted())),
            ("updated", .string(clock.timestamp()))
        ])
    }

    /// The note may be written by a tool call: it exists and is not in a
    /// cold folder.
    private func writableRecord(_ handle: String) -> Result<MemoryNoteRecord, MemoryVaultWriteError> {
        guard reloadVaultConfig() else { return .failure(MemoryVaultWriteError("The vault is not available.")) }
        guard let record = record(handle: handle) else {
            return .failure(MemoryVaultWriteError("No note with id '\(handle)'."))
        }
        if record.folderClass == .cold {
            return .failure(MemoryVaultWriteError("\(record.handle) is in a cold folder, which the engine never rewrites."))
        }
        return .success(record)
    }

    // MARK: memory.verify

    public func verify(handle: String, evidence: [String]) async -> MemoryWriteResult {
        await serializedWrite { await self.performVerify(handle: handle, evidence: evidence) }
    }

    private func performVerify(handle: String, evidence: [String]) -> MemoryWriteResult {
        if let kind = MemorySecretScanner.finding(in: evidence) {
            return refusal("The evidence looks like it contains a credential (\(kind)). Nothing was changed.")
        }
        let record: MemoryNoteRecord
        switch writableRecord(handle) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): record = found
        }
        var updates: [(String, MemoryYAMLValue)] = [
            ("verified", .string(clock.day())),
            ("source", .string(MemorySource.verified.rawValue)),
            ("updated", .string(clock.timestamp()))
        ]
        let existing = record.evidenceList(in: self)
        let added = evidence.filter { !existing.contains($0) }
        if !added.isEmpty { updates.append(("evidence", .list(existing + added))) }
        do {
            try updateFrontMatter(record, updates)
        } catch {
            return refusal(error.localizedDescription)
        }
        return MemoryWriteResult(
            action: .verified, id: record.handle, title: record.title, path: record.path,
            link: link(record.path), related: [],
            message: "Marked verified on \(clock.day())" + (added.isEmpty ? "." : " with \(added.count) new evidence item(s).")
        )
    }

    // MARK: memory.supersede

    public func supersede(
        handle: String, text: String, evidence: [String], why: String, author: String
    ) async -> MemoryWriteResult {
        await serializedWrite {
            await self.performSupersede(handle: handle, text: text, evidence: evidence, why: why, author: author)
        }
    }

    private func performSupersede(
        handle: String, text: String, evidence: [String], why: String, author: String
    ) -> MemoryWriteResult {
        let statement = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !statement.isEmpty else { return refusal("'text' is empty.") }
        if let kind = MemorySecretScanner.finding(in: [statement, why] + evidence) {
            return refusal("The text looks like it contains a credential (\(kind)). Nothing was stored.")
        }
        let old: MemoryNoteRecord
        switch writableRecord(handle) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): old = found
        }
        let source: MemorySource = evidence.isEmpty ? .unverified : .verified
        let draft = NoteDraft(
            title: Self.derivedTitle(statement),
            kind: old.kindValue ?? .fact,
            status: .active,
            scope: old.scopeValue,
            entities: old.entities.filter { entity in
                // Keep only links that stay inside the old note's domain.
                let key = MemoryMarkdown.frontMatterLink(entity)?.key ?? MemoryMarkdown.linkKey(entity)
                let hubs = index.records(basenameKey: key)
                return hubs.isEmpty || hubs.contains { $0.domain == old.domain }
            },
            author: author,
            volatility: old.volatility.flatMap(MemoryVolatility.init(rawValue:)) ?? .slow,
            confidence: evidence.isEmpty ? .medium : .high,
            source: source,
            supersedes: [old.handle],
            contradicts: [],
            evidence: evidence,
            text: statement,
            why: why,
            domain: old.domain
        )
        let created: MemoryNoteRecord
        do {
            created = try createNote(draft)
            try markSuperseded(old, by: created.handle)
        } catch {
            return refusal(error.localizedDescription)
        }
        return MemoryWriteResult(
            action: .superseded, id: created.handle, title: created.title, path: created.path,
            link: link(created.path), related: [old.handle],
            message: "Wrote the replacement and linked both notes; \(old.handle) stays in the vault marked superseded."
        )
    }

    // MARK: memory.forget

    public func forget(handle: String, why: String) async -> MemoryWriteResult {
        await serializedWrite { await self.performForget(handle: handle, why: why) }
    }

    private func performForget(handle: String, why: String) -> MemoryWriteResult {
        let record: MemoryNoteRecord
        switch writableRecord(handle) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): record = found
        }
        guard record.statusValue != .archived else {
            return MemoryWriteResult(
                action: .archived, id: record.handle, title: record.title, path: record.path,
                link: link(record.path), related: [], message: "Already archived."
            )
        }
        do {
            // Only the status changes: forgetting archives, nothing is deleted (§ 1).
            try updateFrontMatter(record, [("status", .string(MemoryNoteStatus.archived.rawValue))])
        } catch {
            return refusal(error.localizedDescription)
        }
        return MemoryWriteResult(
            action: .archived, id: record.handle, title: record.title, path: record.path,
            link: link(record.path), related: [],
            message: "Archived. The file stays in the vault; it no longer appears in search or context."
        )
    }
}

extension MemoryNoteRecord {
    /// Evidence as currently on disk (the record caches parsed front matter,
    /// but evidence is re-read so a merge never drops an item added in Obsidian).
    func evidenceList(in engine: isolated MemoryEngine) -> [String] {
        guard let text = try? engine.files.read(path) else { return [] }
        return MemoryNoteDocument(text: text).value("evidence")?.listValue ?? []
    }
}
