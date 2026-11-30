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
        // A hub is an entry page, not an atomic note: its own path (§ 3).
        if request.kind == .hub { return await performCreateHub(request, text: text) }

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
        let attribution: DomainAttribution
        switch await attributeDomain(request, text: text) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): attribution = found
        }
        let domain = attribution.domain
        let frontMatterScope = attribution.frontMatterScope
        let cwdHub = attribution.cwdHub
        // Links the caller wrote follow the same boundary as the engine's
        // own (§ 7): refuse, naming the link, rather than rewrite the text.
        if let crossing = crossDomainLink(in: [text, request.title ?? "", request.why ?? ""] + request.evidence, destination: domain) {
            return refusal(crossing)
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
            // The evidence lands in the existing note, so its links resolve
            // from that note's folder, not where a new note would have gone.
            let sameFolder = same.path.split(separator: "/").dropLast().joined(separator: "/")
            if let crossing = crossDomainLink(in: added, destination: same.domain, scopeHint: false, folder: sameFolder) {
                return refusal(crossing)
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
        if let updated {
            switch writeReplacement(draft, superseding: updated) {
            case let .stopped(result): return result
            case let .written(created):
                return MemoryWriteResult(
                    action: .superseded, id: created.handle, title: created.title, path: created.path,
                    link: link(created.path), related: [updated.handle],
                    message: "Recorded as an update: the new note supersedes \(updated.handle), which stays in the vault marked superseded.\(trustNote)"
                )
            }
        }
        let created: MemoryNoteRecord
        do {
            created = try createNote(draft)
        } catch {
            return refusal(error.localizedDescription)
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

    struct DomainAttribution {
        /// The segregated domain the write goes into, or `nil` (outside).
        var domain: String?
        /// The caller's `scope` when it was a front-matter scope.
        var frontMatterScope: MemoryScope?
        /// The active project hub for the caller's `cwd`.
        var cwdHub: MemoryNoteRecord?
    }

    /// Domain attribution (§ 7): an explicit scope wins; then the judge,
    /// when it is sure; then the cwd's project; otherwise outside. Fails
    /// with the refusal text for a `scope` that is neither a domain nor a
    /// valid front-matter scope.
    private func attributeDomain(_ request: MemorySaveRequest, text: String) async -> Result<DomainAttribution, MemoryVaultWriteError> {
        let judge = configuration.judge
        let domains = vaultConfig.restricted
        let scopeArgument = request.scope?.trimmingCharacters(in: .whitespaces)
        let cwdHub = request.cwd.flatMap { projectHub(forWorkingDirectory: $0) }
        // Attribution also counts a retired hub: archiving a domain project's
        // hub does not move that project's new notes out of the domain.
        let cwdDomainHub = cwdHub ?? request.cwd.flatMap { projectHub(forWorkingDirectory: $0, includeRetired: true) }
        var result = DomainAttribution(domain: nil, frontMatterScope: nil, cwdHub: cwdHub)
        if let scopeArgument, !scopeArgument.isEmpty {
            if domains.contains(scopeArgument) {
                result.domain = scopeArgument
            } else if MemoryScope(raw: scopeArgument).isValid, scopeArgument != MemoryScope.company.raw {
                result.frontMatterScope = MemoryScope(raw: scopeArgument)
            } else {
                return .failure(MemoryVaultWriteError("'scope' must be global, project:<slug>, host:<slug>, service:<slug>, harness:<slug> or one of the vault's segregated domains (\(domains.joined(separator: ", ")))."))
            }
        } else {
            var verdict = MemoryDomainVerdict.uncertain
            if judge.isModelBacked, !domains.isEmpty {
                verdict = (try? await judge.domainCheck(text, domains: domains)) ?? .uncertain
            }
            switch verdict {
            case let .domain(name) where domains.contains(name): result.domain = name
            case .outside: result.domain = nil
            default: result.domain = cwdDomainHub?.domain
            }
        }
        return .success(result)
    }

    // MARK: memory.save with kind hub

    /// Creates the entry page for one project: `hubs/<slug>.md`, or
    /// `<domain>/hubs/<slug>.md` when the call's `scope` or `cwd` puts it in
    /// a segregated domain (§ 3, § 7). `text` is the hub's lead paragraph;
    /// the marked state block follows it, which the daily pass rewrites. The
    /// file is written exclusively and never replaces anything; a note that
    /// already has the hub's basename anywhere in the vault refuses the call.
    private func performCreateHub(_ request: MemorySaveRequest, text: String) async -> MemoryWriteResult {
        let project = request.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slug = MemoryVaultPaths.kebab(project)
        guard !project.isEmpty, slug != "note" else {
            return refusal("A hub needs 'project': the slug of the project it is the entry page for (letters or digits; "
                + "the hub is written as hubs/<slug>.md). Nothing was written.")
        }
        let attribution: DomainAttribution
        switch await attributeDomain(request, text: text) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): attribution = found
        }
        // The engine places the one marked block itself; markers in the
        // caller's text would move it.
        let markers = [MemoryMarkdown.managedBlockBegin, MemoryMarkdown.managedBlockEnd]
        if [text, request.why ?? ""].contains(where: { part in markers.contains { part.contains($0) } }) {
            return refusal("The text contains the hub's state-block markers, which the engine places itself. Nothing was written; "
                + "send the lead paragraph without them.")
        }
        let scope = MemoryScope.project(slug)
        if let given = attribution.frontMatterScope, given != scope {
            return refusal("A hub's scope is \(scope.raw); 'scope' may only name a segregated domain "
                + "(\(vaultConfig.restricted.joined(separator: ", "))) or \(scope.raw). Nothing was written.")
        }
        let domain = attribution.domain
        // Basenames are unique vault-wide (§ 3), so [[slug]] keeps resolving
        // to exactly this hub.
        if let existing = index.records(basenameKey: MemoryMarkdown.linkKey(slug)).first {
            return refusal("A note named \(slug) already exists (\(existing.path), id \(existing.handle)); basenames are "
                + "unique vault-wide, so no hub was written. Use that note, or choose another 'project' slug.")
        }
        let folder = domain.map { $0 + "/" + MemoryVaultPaths.hubsFolder } ?? MemoryVaultPaths.hubsFolder
        if let crossing = crossDomainLink(
            in: [text, request.title ?? "", request.why ?? ""] + request.evidence, destination: domain, folder: folder
        ) {
            return refusal(crossing)
        }
        var source = request.source ?? .unverified
        var trustNote = ""
        if (source == .verified || source == .userStated) && request.evidence.isEmpty {
            source = .unverified
            trustNote = " Recorded as unverified: claiming '\(request.source!.rawValue)' needs evidence."
        }
        let confidence: MemoryConfidence = switch source {
        case .verified, .userStated: .high
        case .inferred: .medium
        case .unverified: .low
        }
        let givenTitle = request.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = givenTitle.isEmpty ? project : givenTitle
        let now = configuration.now()
        let timestamp = clock.timestamp(now)
        var fields: [(String, MemoryYAMLValue)] = [
            ("id", .string(MemoryULID.make(date: now))),
            ("kind", .string(MemoryNoteKind.hub.rawValue)),
            ("title", .string(title)),
            ("status", .string(MemoryNoteStatus.active.rawValue)),
            ("scope", .string(scope.raw)),
            // § 4: a project-scoped note links its hub, which is this one.
            ("entities", .list(["[[\(slug)]]"])),
            ("origin", .string(MemoryOrigin.agent.rawValue)),
            ("author", .string(Self.cleanAuthor(request.author))),
            ("created", .string(timestamp)),
            ("updated", .string(timestamp))
        ]
        if source == .verified { fields.append(("verified", .string(clock.day(now)))) }
        fields += [
            ("volatility", .string(MemoryVolatility.slow.rawValue)),
            ("confidence", .string(confidence.rawValue)),
            ("source", .string(source.rawValue))
        ]
        if !request.evidence.isEmpty { fields.append(("evidence", .list(request.evidence))) }
        var body = "# \(title)\n\n\(text)\n\n"
            + MemoryMarkdown.managedBlockBegin + "\n" + hubBlockContent(linked: []) + "\n" + MemoryMarkdown.managedBlockEnd + "\n"
        if let why = request.why?.trimmingCharacters(in: .whitespacesAndNewlines), !why.isEmpty {
            body += "\n## Why\n\n\(why)\n"
        }
        let contents = MemoryNoteDocument.compose(fields: fields, body: body)
        let path = folder + "/" + slug + ".md"
        updateState { $0.pendingWrites.append(path) }
        defer { updateState { $0.pendingWrites.removeAll { $0 == path } } }
        do {
            try files.write(Data(contents.utf8), to: path, target: .newHub, config: vaultConfig, exclusive: true)
        } catch let error as MemoryVaultWriteError where error.message.contains("already exists") {
            return refusal("A note named \(slug) already exists (\(path)); no hub was written. Use that note, or choose another 'project' slug.")
        } catch {
            return refusal(error.localizedDescription)
        }
        reindex(path: path)
        SafeLog.info("Memory: created a hub (\(contents.count) characters)")
        guard let created = index.record(path: path) else {
            return MemoryWriteResult(
                action: .incomplete, id: nil, title: title, path: path, link: link(path), related: [],
                message: "Wrote the hub \(path) but could not index it; it will be picked up on the next scan."
            )
        }
        return MemoryWriteResult(
            action: .created, id: created.handle, title: created.title, path: created.path,
            link: link(created.path), related: [],
            message: "Created the hub \(path) for \(scope.raw). memory.context uses it for a cwd with a folder named \(slug), "
                + "and notes saved with project '\(slug)' link it; its state block is filled by the daily pass.\(trustNote)"
        )
    }

    /// The notes lexically closest to `text` in the same scope.
    func neighbourRecords(for text: String, scope: String, domain: String?) -> [MemoryNoteRecord] {
        let terms = Array(Set(MemoryIndexDatabase.ftsTerms(text))).sorted { $0.count > $1.count }.prefix(16)
        let classes: Set<MemoryFolderClass> = domain == nil ? [.normal] : [.segregated]
        func eligible(_ record: MemoryNoteRecord) -> Bool {
            record.scope == scope && record.domain == domain
                && record.statusValue != .archived && record.statusValue != .superseded
                && !record.isHub
        }
        var result: [MemoryNoteRecord] = []
        var seen = Set<String>()
        func visit(_ hit: MemoryChunkHit) {
            guard result.count < Self.neighbourLimit, !seen.contains(hit.path) else { return }
            seen.insert(hit.path)
            guard let record = index.record(path: hit.path), eligible(record) else { return }
            result.append(record)
        }
        // The scope and domain filters act before the cap, as in search.
        if !terms.isEmpty {
            pagedLexical(
                query: terms.joined(separator: " "), classes: classes, statuses: [.active, .candidate],
                pageSize: 40, maxPages: 10, enough: { result.count >= Self.neighbourLimit }, visit: visit
            )
        }
        if result.isEmpty {
            titleAndTagMatches(text, classes: classes, limit: 20, admit: eligible).forEach(visit)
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

    /// The first link in `texts` that would cross a domain boundary from a
    /// note in `destination` (`nil`: outside every domain), as the refusal
    /// to return; `nil` when every link may stay (§ 7).
    ///
    /// Content inside a segregated domain is not linked from outside it,
    /// and one domain does not link another. A domain note may link notes
    /// outside every domain and notes of its own domain. A link resolves by
    /// an explicit folder (`[[company/hubs/acme]]`, `[x](company/x.md)`) or,
    /// without one, by basename; a basename that matches no note, or matches
    /// at least one note the destination may link, is kept.
    ///
    /// A path is normalised lexically first: every `.` and `..` is resolved,
    /// against the vault root and against the linking note's folder
    /// (`folder`, by default where a new note in `destination` goes), and
    /// a link is refused when either reading lands in a domain it may not
    /// link. A link that climbs above the vault root is refused outright.
    func crossDomainLink(in texts: [String], destination: String?, scopeHint: Bool = true, folder: String? = nil) -> String? {
        let domains = vaultConfig.restricted
        let noteFolder = folder ?? (destination.map { $0 + "/" + MemoryVaultPaths.notesFolder } ?? MemoryVaultPaths.notesFolder)
            + "/" + clock.year(configuration.now())
        func admissible(_ target: String?) -> Bool { target == nil || target == destination }
        func domain(of components: [String]) -> String?? {
            if components.count > 1 {
                let top = components[0].lowercased()
                return .some(domains.first { $0.lowercased() == top })
            }
            guard let name = components.first else { return .some(nil) }
            let matches = index.records(basenameKey: MemoryMarkdown.linkKey(name))
            guard !matches.isEmpty, !matches.contains(where: { admissible($0.domain) }) else { return .some(nil) }
            return .some(matches.compactMap(\.domain).first)
        }
        for text in texts where text.contains("[[") || text.contains("](") || text.contains("]:") {
            // A wikilink path starts at the vault root; a Markdown link path
            // starts at the linking note's folder unless it begins with `/`.
            let targets = MemoryMarkdown.wikilinks(in: text).map { ($0.target, "[[\($0.target)]]", true) }
                + MemoryMarkdown.markdownLinkTargets(in: text).map { ($0, "(\($0))", false) }
                + MemoryMarkdown.referenceDefinitionTargets(in: text).map { ($0, "[…]: \($0)", false) }
            for (target, shown, wikilink) in targets {
                let path = target.trimmingCharacters(in: .whitespaces)
                let rooted = wikilink || path.hasPrefix("/")
                // Both readings are checked, since Obsidian may fall back
                // from one to the other; the one the link resolves by first
                // must stay inside the vault.
                let fromRoot = Self.normalisedLinkPath(path, base: [])
                let fromNote = path.hasPrefix("/") ? nil
                    : Self.normalisedLinkPath(path, base: noteFolder.split(separator: "/").map(String.init))
                if (rooted ? fromRoot : fromNote) == nil {
                    return "Refused: the link \(shown) climbs above the vault root (docs/memory-engine.md § 7). "
                        + "Nothing was stored. Remove the link or point it at a note inside the vault."
                }
                let reached: [String] = [fromRoot, fromNote].compactMap { $0 }.compactMap { domain(of: $0) ?? nil }
                guard let into = reached.first(where: { !admissible($0) }) else { continue }
                let side = destination.map { "this note belongs to the domain '\($0)', and one domain does not link into another" }
                    ?? "this note would be written outside it, and notes outside a domain do not link into it"
                let hint = destination == nil && scopeHint ? ", or pass scope \"\(into)\" if the note belongs there" : ""
                return "Refused: the link \(shown) points into the segregated domain '\(into)'; \(side) "
                    + "(docs/memory-engine.md § 7). Nothing was stored. Remove the link\(hint)."
            }
        }
        return nil
    }

    /// `path`'s components after resolving every `.` and `..` (and empty
    /// segments) on top of `base`; `nil` when a `..` climbs above the root.
    static func normalisedLinkPath(_ path: String, base: [String]) -> [String]? {
        var stack = base
        for part in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            switch part {
            case ".": continue
            case "..":
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            default: stack.append(part)
            }
        }
        return stack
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

    /// Writes `draft` as the replacement of `old` without ever leaving two
    /// active notes for one fact. Everything that can be checked first is
    /// (the old note is readable and writable as a front-matter target); the
    /// new note is then created as `candidate`, the old one marked
    /// superseded, and only then is the new one promoted to its intended
    /// status. A step that fails stops there and says exactly what is on
    /// disk; the new note's `supersedes` already names the old one, so the
    /// pair can be finished later. Nothing is deleted or moved (§ 10).
    enum ReplacementOutcome {
        case written(MemoryNoteRecord)
        /// Refused before anything was written, or stopped part-way.
        case stopped(MemoryWriteResult)
    }

    func writeReplacement(_ draft: NoteDraft, superseding old: MemoryNoteRecord) -> ReplacementOutcome {
        do {
            _ = try files.read(old.path)
            _ = try files.resolveForWrite(old.path, target: .frontMatter, config: vaultConfig)
        } catch {
            return .stopped(refusal("\(old.handle) cannot be marked superseded (\(error.localizedDescription)); nothing was written."))
        }
        var staged = draft
        staged.status = .candidate
        let created: MemoryNoteRecord
        do {
            created = try createNote(staged)
        } catch {
            return .stopped(refusal(error.localizedDescription))
        }
        do {
            try markSuperseded(old, by: created.handle)
        } catch {
            return .stopped(MemoryWriteResult(
                action: .incomplete, id: created.handle, title: created.title, path: created.path,
                link: link(created.path), related: [old.handle],
                message: "Wrote the replacement \(created.handle) but could not mark \(old.handle) superseded "
                    + "(\(error.localizedDescription)). \(old.handle) is unchanged and still current; the replacement is held "
                    + "as a candidate with supersedes: [\(old.handle)], so the two are not both active. It is in memory.review; "
                    + "call memory.supersede on \(old.handle) again, or finish the pair in Obsidian."
            ))
        }
        guard draft.status != .candidate else { return .written(index.record(path: created.path) ?? created) }
        do {
            let current = index.record(path: created.path) ?? created
            try updateFrontMatter(current, [("status", .string(draft.status.rawValue))])
        } catch {
            return .stopped(MemoryWriteResult(
                action: .incomplete, id: created.handle, title: created.title, path: created.path,
                link: link(created.path), related: [old.handle],
                message: "Marked \(old.handle) superseded by \(created.handle), but could not set the replacement to "
                    + "\(draft.status.rawValue) (\(error.localizedDescription)); it stays a candidate in memory.review. "
                    + "Set its status in Obsidian or save it again."
            ))
        }
        return .written(index.record(path: created.path) ?? created)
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
        let recordFolder = record.path.split(separator: "/").dropLast().joined(separator: "/")
        if let crossing = crossDomainLink(in: evidence, destination: record.domain, scopeHint: false, folder: recordFolder) {
            return refusal(crossing)
        }
        var updates: [(String, MemoryYAMLValue)] = [
            ("verified", .string(clock.day())),
            ("source", .string(MemorySource.verified.rawValue)),
            ("updated", .string(clock.timestamp()))
        ]
        let existing = record.evidenceList(in: self)
        let added = evidence.filter { !existing.contains($0) }
        if !added.isEmpty { updates.append(("evidence", .list(existing + added))) }

        // A candidate becomes active once it is verified with evidence
        // (given now, or already on the note). Two guards keep § 9's rule
        // that one fact never has two active notes, and keep a conflict in
        // sight: a candidate whose `supersedes` note is still active stays a
        // candidate (the replacement pair is unfinished), and a promoted
        // candidate that `contradicts` a live note keeps that note in its
        // `contradicts` key, so memory.review still lists the conflict.
        var promotion = MemoryVerifyPromotion.notCandidate
        var related: [String] = []
        if record.statusValue == .candidate {
            let hasEvidence = (existing + evidence).contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let unfinished = record.supersedes.compactMap { self.record(handle: $0) }.filter { $0.statusValue == .active }
            if !unfinished.isEmpty {
                promotion = .replacesActive(unfinished.map(\.handle))
                related = unfinished.map(\.handle)
            } else if !hasEvidence {
                promotion = .needsEvidence
            } else {
                updates.append(("status", .string(MemoryNoteStatus.active.rawValue)))
                let live = record.contradicts.compactMap { self.record(handle: $0) }
                    .filter { $0.statusValue == .active || $0.statusValue == .candidate }
                promotion = .promoted(contradicting: live.map { "\($0.handle) (\"\($0.title)\")" })
                related = live.map(\.handle)
            }
        }
        do {
            try updateFrontMatter(record, updates)
        } catch {
            return refusal(error.localizedDescription)
        }
        var message = "Marked verified on \(clock.day())" + (added.isEmpty ? "." : " with \(added.count) new evidence item(s).")
        switch promotion {
        case .notCandidate:
            break
        case let .promoted(contradicting):
            message += " Promoted from candidate to active."
            if !contradicting.isEmpty {
                message += " It contradicts \(contradicting.joined(separator: ", ")), still current: both stay listed as a "
                    + "conflict in memory.review until one is superseded or forgotten."
            }
        case .needsEvidence:
            message += " It is still a candidate: promoting it to active needs at least one evidence item. Call "
                + "memory.verify again with 'evidence' (a session ref, command, path or URL that confirms it)."
        case let .replacesActive(handles):
            message += " It is still a candidate: it supersedes \(handles.joined(separator: ", ")), which is still active, "
                + "so promoting it would leave two active notes for one fact. Finish the pair first (mark the old note "
                + "superseded in Obsidian, or call memory.supersede on it)."
        }
        return MemoryWriteResult(
            action: .verified, id: record.handle, title: record.title, path: record.path,
            link: link(record.path), related: related,
            message: message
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
        if old.statusValue == .superseded {
            let by = old.supersededBy.isEmpty ? "" : " by \(old.supersededBy.joined(separator: ", ")); supersede that note instead"
            return refusal("\(old.handle) is already superseded\(by). Nothing was written.")
        }
        if let crossing = crossDomainLink(in: [statement, why] + evidence, destination: old.domain, scopeHint: false) {
            return refusal(crossing)
        }
        let created: MemoryNoteRecord
        switch writeReplacement(draft, superseding: old) {
        case let .stopped(result): return result
        case let .written(record): created = record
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

/// What `memory.verify` did to a note's status.
enum MemoryVerifyPromotion {
    /// The note was not a candidate; its status is unchanged.
    case notCandidate
    /// Candidate → active; the live notes it contradicts, as `id ("title")`.
    case promoted(contradicting: [String])
    /// Still a candidate: no evidence on the call or the note.
    case needsEvidence
    /// Still a candidate: the notes it supersedes are still active.
    case replacesActive([String])
}
