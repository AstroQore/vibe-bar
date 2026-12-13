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
    /// With `kind: .hub`: replace the lead paragraph of the existing hub
    /// named by `project` instead of creating one (`docs/memory-engine.md` § 4).
    public var replaceLead: Bool
    /// Obsidian tags for the new note (§ 4); normalised, at most
    /// `MemoryEngine.maxListValues`.
    public var tags: [String]
    /// Slugs of existing hubs (same domain) the new note links in
    /// `entities`, besides its scope's hub.
    public var entities: [String]
    /// Other names for the new note: another language, an abbreviation.
    public var aliases: [String]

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
        author: String = "unknown",
        replaceLead: Bool = false,
        tags: [String] = [],
        entities: [String] = [],
        aliases: [String] = []
    ) {
        self.replaceLead = replaceLead
        self.tags = tags
        self.entities = entities
        self.aliases = aliases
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
        // `project` too: it names a scope, and a hub without a title uses it
        // as its title and H1.
        if let kind = Self.credentialFinding(request, text: text) {
            return refusal("The text looks like it contains a credential (\(kind)). Nothing was stored; save the fact without the secret.")
        }
        guard reloadVaultConfig() else { return refusal("The vault is not available (no format 2 _system/memory.json).") }
        // A hub is an entry page, not an atomic note: its own path (§ 3).
        if request.kind == .hub {
            return request.replaceLead
                ? performReplaceHubLead(request, text: text)
                : await performCreateHub(request, text: text)
        }
        if request.replaceLead {
            return refusal("'replaceLead' applies only to kind 'hub' (it replaces an existing hub's lead paragraph). Nothing was written.")
        }
        let tags = Self.normalisedTags(request.tags)
        let aliases = Self.normalisedNames(request.aliases)

        // 2. Classify.
        let judge = configuration.judge
        var classification = await Self.classifySave(request, text: text, judge: judge)
        let attribution: DomainAttribution
        switch await attributeDomain(request, text: text, judge: judge) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): attribution = found
        }
        let domain = attribution.domain
        // Links the caller wrote follow the same boundary as the engine's
        // own (§ 7): refuse, naming the link, rather than rewrite the text.
        if let crossing = crossDomainLink(in: [text, request.title ?? "", request.why ?? ""] + request.evidence, destination: domain) {
            return refusal(crossing)
        }
        classification.scope = Self.saveScope(request, classification: classification, attribution: attribution)
        guard classification.worthKeeping else {
            return MemoryWriteResult(
                action: .notKept, id: nil, title: nil, path: nil, link: nil, related: [],
                message: classification.reason ?? "The decision model judged this not worth keeping."
            )
        }

        // Requested entities: existing, current hubs of the note's own
        // domain, never created here and never across a domain boundary.
        var entities = entityLinks(for: classification.scope, domain: domain)
        switch resolveEntityLinks(request.entities, domain: domain, excludingPath: nil) {
        case let .failure(error): return refusal(error.message + " Nothing was written.")
        case let .success(links):
            let present = Set(entities.map(Self.entityKey))
            entities += links.filter { !present.contains(Self.entityKey($0)) }
        }

        // 3–4. Find neighbours and relate the statement to them.
        let relations = await saveRelations(text, scope: classification.scope.raw, domain: domain, judge: judge)

        // 5. Trust.
        var source = request.source ?? .unverified
        var trustNote = ""
        if (source == .verified || source == .userStated) && request.evidence.isEmpty {
            source = .unverified
            trustNote = " Recorded as unverified: claiming '\(request.source!.rawValue)' needs evidence."
        }

        if let same = relations.first(where: { $0.relation == .same })?.record {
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

        let updated = relations.first(where: { $0.relation == .update })?.record
        let contradicted = relations.filter { $0.relation == .contradicts }.map(\.record)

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
            entities: entities,
            tags: tags,
            aliases: aliases,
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
            switch writeReplacement(draft, superseding: [updated]) {
            case let .stopped(result): return result
            case let .written(created):
                return MemoryWriteResult(
                    action: .superseded, id: created.handle, title: created.title, path: created.path,
                    link: link(created.path), related: [updated.handle],
                    message: "Recorded as an update: the new note supersedes \(updated.handle), which stays in the vault marked superseded.\(trustNote)",
                    findabilityHint: Self.findabilityHint(for: created)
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
                message: "Held as a candidate: it contradicts \(contradicted.count) existing note(s); both are in memory.review.\(trustNote)",
                findabilityHint: Self.findabilityHint(for: created)
            )
        }
        let why = judge.isModelBacked ? "" : " No near-duplicate in the same scope."
        return MemoryWriteResult(
            action: .created, id: created.handle, title: created.title, path: created.path,
            link: link(created.path), related: [],
            message: "Created a new \(draft.kind.rawValue) note in \(draft.scope.raw).\(why)\(trustNote)",
            findabilityHint: Self.findabilityHint(for: created)
        )
    }

    private static func credentialFinding(_ request: MemorySaveRequest, text: String) -> String? {
        MemorySecretScanner.finding(
            in: [text, request.title ?? "", request.why ?? "", request.project ?? ""] + request.evidence
                + request.tags + request.entities + request.aliases
        )
    }

    private static func classifySave(_ request: MemorySaveRequest, text: String, judge: any MemoryJudge) async -> MemoryClassification {
        let hints = MemoryClassificationHints(kind: request.kind, project: request.project, title: request.title)
        var result = (try? await judge.classify(text, hints: hints))
        if result == nil { result = try? await MemoryRuleJudge().classify(text, hints: hints) }
        var classification = result ?? MemoryClassification(kind: .fact, scope: .global, volatility: .slow)
        if let kind = request.kind { classification.kind = kind }
        return classification
    }

    private static func saveScope(
        _ request: MemorySaveRequest, classification: MemoryClassification, attribution: DomainAttribution
    ) -> MemoryScope {
        if let project = request.project, MemoryVaultPaths.kebab(project) != "note" {
            return .project(MemoryVaultPaths.kebab(project))
        }
        if let scope = attribution.frontMatterScope { return scope }
        if let hub = attribution.cwdHub, hub.domain == attribution.domain { return .project(hub.basename.lowercased()) }
        if let domain = attribution.domain, classification.scope.slug == nil {
            return domain == MemoryScope.company.raw ? .company : .global
        }
        return classification.scope
    }

    private func saveRelations(
        _ text: String, scope: String, domain: String?, judge: any MemoryJudge
    ) async -> [(record: MemoryNoteRecord, relation: MemoryRelation)] {
        let neighbours = neighbourRecords(for: text, scope: scope, domain: domain)
        guard !neighbours.isEmpty else { return [] }
        let candidates = neighbours.map { record in
            MemoryJudgeCandidate(
                handle: record.handle, title: record.title, kind: record.kind,
                scope: record.scope, text: statementText(record)
            )
        }
        var relations = (try? await judge.relate(text, to: candidates)) ?? []
        if relations.isEmpty { relations = (try? await MemoryRuleJudge().relate(text, to: candidates)) ?? [] }
        return Array(zip(neighbours, relations))
    }

    func wrapup(
        points: [String], cwd: String?, project: String?, scope: String?, session: MemoryCorrectionSession? = nil
    ) async throws -> MemoryWrapupResult {
        guard reloadVaultConfig() else { throw MemoryVaultWriteError("The vault is not available.") }
        let attributed = localDomainAttribution(scope: scope, cwd: cwd, cwdHub: liveHub(cwd: cwd))
        var entries: [MemoryWrapupEntry] = []
        for (offset, text) in points.enumerated() {
            let request = MemorySaveRequest(text: text, project: project, scope: scope, cwd: cwd)
            entries.append(await wrapupPoint(request, point: offset + 1, attributed: attributed))
        }
        var result = MemoryWrapupResult(entries: entries)
        if let session, case let .success(attribution) = attributed {
            let pending = sessionCorrections(session, domain: attribution.domain, pendingOnly: true)
            if !pending.isEmpty {
                result.pendingCorrections = pending
                result.correctionNext = "Judge each correction on its own. Use memory.save for lasting facts or preferences. Pass correctionId if you reword the text."
            }
        }
        return result
    }

    private func wrapupPoint(
        _ request: MemorySaveRequest, point: Int, attributed: Result<DomainAttribution, MemoryVaultWriteError>
    ) async -> MemoryWrapupEntry {
        let text = request.text
        if Self.credentialFinding(request, text: text) != nil {
            return MemoryWrapupEntry(point: point, outcome: .credential)
        }
        let judge = MemoryRuleJudge()
        let attribution: DomainAttribution
        switch attributed {
        case let .success(found): attribution = found
        case let .failure(error): return MemoryWrapupEntry(point: point, outcome: .error, message: error.message)
        }
        if crossDomainLink(in: [text], destination: attribution.domain) != nil {
            return MemoryWrapupEntry(point: point, outcome: .error, message: "This point links outside the selected domain.")
        }
        let classification = await Self.classifySave(request, text: text, judge: judge)
        let noteScope = Self.saveScope(request, classification: classification, attribution: attribution)
        let neighbours = wrapupNeighbours(for: text, scope: noteScope.raw, domain: attribution.domain)
        let normalized = MemoryRuleJudge.normalise(text)
        var conflict: MemoryNoteRecord?
        var related: [MemoryWrapupEntry.Related] = []
        var relatedIDs = Set<String>()
        for record in neighbours {
            let statement = statementText(record)
            if !normalized.isEmpty, MemoryRuleJudge.normalise(statement) == normalized {
                return MemoryWrapupEntry(point: point, outcome: .alreadyKnown, id: record.handle, title: record.title)
            }
            let nearMatch = MemoryRuleJudge.isSameFact(text, statement)
            if Self.isExplicitConflict(text, statement, allowGeneric: !nearMatch) {
                if conflict == nil { conflict = record }
            } else if nearMatch, record.statusValue == .active, related.count < 2, relatedIDs.insert(record.handle).inserted {
                related.append(MemoryWrapupEntry.Related(id: record.handle, title: record.title))
            }
        }
        if let conflict {
            return MemoryWrapupEntry(point: point, outcome: .conflict, id: conflict.handle, title: conflict.title)
        }

        if related.count < 2 {
            // A cwd project opens its own domain plus public memory, like
            // context. An explicit project wins over a note scope, as on save.
            let (ranking, eligible) = await searchRanking(
                .init(
                    query: text, scope: attribution.frontMatterScope.map { _ in noteScope.raw },
                    coldFallback: false, onlyNamedDomains: true, allowedDomain: attribution.domain
                ),
                legacyNameFallback: false, allowModels: false, activeOnly: true
            )
            for item in eligible {
                let coverage = ranking.coverage[item.path]
                guard Self.isStrongQueryMatch(coverage),
                      !item.flags.contains("hub") || coverage?.hasInformativeOutsideNames == true,
                      relatedIDs.insert(item.id).inserted else { continue }
                related.append(MemoryWrapupEntry.Related(id: item.id, title: item.title))
                if related.count == 2 { break }
            }
        }
        return MemoryWrapupEntry(point: point, outcome: related.isEmpty ? .new : .possiblyKnown, related: related)
    }

    private static let negation = try! NSRegularExpression(
        pattern: #"^(.+? (?:is|are|was|were|can|should|must|do|does|did|will|has|have)) not (.+)$"#
    )

    /// Toggle states have a defined opposite. Generic negation on a
    /// near-match calls for reading the original rather than a verdict.
    private static func isExplicitConflict(_ lhs: String, _ rhs: String, allowGeneric: Bool) -> Bool {
        func claim(_ text: String) -> (key: String, negative: Bool, toggle: Bool)? {
            var statement = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if statement.last == "." || statement.last == "。" { statement.removeLast() }
            // A single assertion, not a question or a change to one clause.
            guard !statement.contains(where: { $0.isNewline || "?!;,。！？；，".contains($0) }) else { return nil }
            if statement.range(of: #"\.(?:\s|$)"#, options: .regularExpression) != nil { return nil }
            let chineseStates = [
                ("没有禁用", false), ("没有启用", true), ("未禁用", false), ("未启用", true),
                ("已启用", false), ("已禁用", true)
            ]
            for (suffix, disabled) in chineseStates where statement.hasSuffix(suffix) {
                let subject = MemoryRuleJudge.normalise(String(statement.dropLast(suffix.count)))
                if !subject.isEmpty { return (subject + "已启用", disabled, true) }
            }
            let value = MemoryRuleJudge.normalise(statement)
            let englishStates = [
                (" is not disabled", false), (" is not enabled", true),
                (" is enabled", false), (" is disabled", true)
            ]
            for (suffix, disabled) in englishStates where value.hasSuffix(suffix) {
                return (String(value.dropLast(suffix.count)) + " is enabled", disabled, true)
            }
            if let match = negation.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
               let head = Range(match.range(at: 1), in: value), let tail = Range(match.range(at: 2), in: value) {
                return (String(value[head]) + " " + value[tail], true, false)
            }
            return (value, false, false)
        }

        guard let left = claim(lhs), let right = claim(rhs), left.key == right.key else { return false }
        return left.negative != right.negative && (allowGeneric || (left.toggle && right.toggle))
    }

    private static func findabilityHint(for note: MemoryNoteRecord) -> String? {
        guard note.aliases.isEmpty else { return nil }
        return "Use memory.tag with addAliases to add what the user calls this (another language, abbreviation, or everyday wording)."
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
        var explicitScope = false
    }

    func liveHub(cwd: String?) -> MemoryNoteRecord? {
        cwd.flatMap { projectHub(forWorkingDirectory: $0) }
    }

    /// This local attribution also fences session corrections. A retired
    /// private hub still supplies its domain if no live hub answers for cwd.
    func localDomainAttribution(
        scope: String?, cwd: String?, cwdHub: MemoryNoteRecord?
    ) -> Result<DomainAttribution, MemoryVaultWriteError> {
        let domains = vaultConfig.restricted
        guard let scopeArgument = scope?.trimmingCharacters(in: .whitespaces), !scopeArgument.isEmpty else {
            let hub = cwdHub ?? cwd.flatMap { projectHub(forWorkingDirectory: $0, includeRetired: true) }
            return .success(DomainAttribution(domain: hub?.domain, cwdHub: cwdHub))
        }
        if domains.contains(scopeArgument) {
            return .success(DomainAttribution(domain: scopeArgument, cwdHub: cwdHub, explicitScope: true))
        }
        let noteScope = MemoryScope(raw: scopeArgument)
        guard noteScope.isValid, noteScope != .company else {
            return .failure(MemoryVaultWriteError("'scope' must be global, project:<slug>, host:<slug>, service:<slug>, harness:<slug> or one of the vault's segregated domains (\(domains.joined(separator: ", ")))."))
        }
        return .success(DomainAttribution(frontMatterScope: noteScope, cwdHub: cwdHub, explicitScope: true))
    }

    /// The Vault write path can use its configured judge for unscoped notes.
    /// Corrections always keep the local attribution above.
    private func attributeDomain(
        _ request: MemorySaveRequest, text: String, judge: any MemoryJudge
    ) async -> Result<DomainAttribution, MemoryVaultWriteError> {
        let attributed = localDomainAttribution(scope: request.scope, cwd: request.cwd, cwdHub: liveHub(cwd: request.cwd))
        let domains = vaultConfig.restricted
        guard case var .success(result) = attributed, !result.explicitScope, judge.isModelBacked, !domains.isEmpty
        else { return attributed }
        switch try? await judge.domainCheck(text, domains: domains) {
        case let .domain(name) where domains.contains(name): result.domain = name
        case .outside: result.domain = nil
        default: break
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
        switch await attributeDomain(request, text: text, judge: configuration.judge) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): attribution = found
        }
        // The engine places the one marked block itself; markers in the
        // caller's text would move it.
        let markers = [MemoryMarkdown.managedBlockBegin, MemoryMarkdown.managedBlockEnd]
        // The title (or the project standing in for it) becomes the H1 above the block.
        if [text, request.why ?? "", request.title ?? "", project].contains(where: { part in markers.contains { part.contains($0) } }) {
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
        let key = MemoryMarkdown.linkKey(slug)
        if let existing = index.records(basenameKey: key).first {
            let hint = existing.isHub ? " To rewrite that hub's lead paragraph, call again with replaceLead: true." : ""
            return refusal("A note named \(slug) already exists (\(existing.path), id \(existing.handle)); basenames are "
                + "unique vault-wide, so no hub was written. Use that note, or choose another 'project' slug.\(hint)")
        }
        // The index can lag the disk (a file Sync just wrote, a first index
        // still running): look at the files themselves too.
        if let onDisk = markdownFilesOnDisk(linkKey: key).first {
            return refusal("A file named \(slug).md already exists (\(onDisk)); basenames are unique vault-wide, so no hub "
                + "was written. Use that note, or choose another 'project' slug.")
        }
        let folder = domain.map { $0 + "/" + MemoryVaultPaths.hubsFolder } ?? MemoryVaultPaths.hubsFolder
        // `project` becomes the title and H1 when `title` is blank, so its
        // links are checked like the text's.
        if let crossing = crossDomainLink(
            in: [text, request.title ?? "", request.why ?? "", project] + request.evidence, destination: domain, folder: folder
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
        let hubEntities: [String]
        switch resolveEntityLinks(request.entities, domain: domain, excludingPath: nil) {
        case let .failure(error): return refusal(error.message + " Nothing was written.")
        case let .success(links): hubEntities = links.filter { Self.entityKey($0) != key }
        }
        let now = configuration.now()
        let timestamp = clock.timestamp(now)
        var fields: [(String, MemoryYAMLValue)] = [
            ("id", .string(MemoryULID.make(date: now))),
            ("kind", .string(MemoryNoteKind.hub.rawValue)),
            ("title", .string(title)),
            ("status", .string(MemoryNoteStatus.active.rawValue)),
            ("scope", .string(scope.raw)),
            // § 4: a project-scoped note links its hub, which is this one;
            // requested entities follow it.
            ("entities", .list(["[[\(slug)]]"] + hubEntities)),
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
        let hubTags = Self.normalisedTags(request.tags)
        let hubAliases = Self.normalisedNames(request.aliases)
        if !hubTags.isEmpty { fields.append(("tags", .list(hubTags))) }
        if !hubAliases.isEmpty { fields.append(("aliases", .list(hubAliases))) }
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
                + "and notes saved with project '\(slug)' link it; its state block is filled by the daily pass.\(trustNote)",
            findabilityHint: Self.findabilityHint(for: created)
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

    /// The preflight uses scoped, bounded index reads, including for short points.
    private func wrapupNeighbours(for text: String, scope: String, domain: String?) -> [MemoryNoteRecord] {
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
                pageSize: 40, maxPages: 10, wrapupScope: scope, wrapupDomain: domain, enough: { result.count >= Self.neighbourLimit }, visit: visit
            )
        }
        if result.isEmpty {
            // Short statements can be missed by the trigram index. Look
            // them up through word/bigram postings and exact basenames.
            let filter = MemoryCandidateFilter(
                classes: classes, statuses: [.active, .candidate], onlyDomain: domain, frontMatterScope: scope
            )
            let shortTerms = MemoryQueryAnalyzer.analyze(text).terms.filter { $0.text.count == 2 }
            var paths = Set(index.records(basenameKey: text.lowercased()).map(\.path))
            for term in shortTerms {
                paths.formUnion(index.candidatePaths(term: term, match: term.matchExpression, filter: filter, limit: 40))
            }
            result = Array(paths.sorted().compactMap { index.record(path: $0) }.filter(eligible).prefix(Self.neighbourLimit))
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
        var tags: [String] = []
        var aliases: [String] = []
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
        if !draft.tags.isEmpty { fields.append(("tags", .list(draft.tags))) }
        if !draft.aliases.isEmpty { fields.append(("aliases", .list(draft.aliases))) }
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
    /// `from`: the text the caller read and computed `updates` from, so the
    /// read-modify-write starts from what it saw (memory.tag).
    func updateFrontMatter(_ record: MemoryNoteRecord, _ updates: [(String, MemoryYAMLValue)], from read: String? = nil) throws {
        let text = try read ?? files.read(record.path)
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

    func writeReplacement(_ draft: NoteDraft, superseding olds: [MemoryNoteRecord]) -> ReplacementOutcome {
        for old in olds {
            if let blocked = supersedeBlocker(old) {
                return .stopped(refusal("\(old.handle) cannot be marked superseded (\(blocked)); nothing was written."))
            }
        }
        var staged = draft
        staged.status = .candidate
        let created: MemoryNoteRecord
        do {
            created = try createNote(staged)
        } catch {
            return .stopped(refusal(error.localizedDescription))
        }
        let completion = completeReplacement(created, superseding: olds, status: draft.status)
        guard case .completed = completion else {
            return .stopped(replacementIncomplete(
                created, completion, status: draft.status, lead: "Wrote the replacement \(created.handle)"
            ))
        }
        return .written(index.record(path: created.path) ?? created)
    }

    /// Why `old` cannot be marked superseded, or `nil` when it can: it must
    /// be readable and a front-matter write target (§ 9: everything
    /// checkable is checked before the first write).
    func supersedeBlocker(_ old: MemoryNoteRecord) -> String? {
        do {
            _ = try files.read(old.path)
            _ = try files.resolveForWrite(old.path, target: .frontMatter, config: vaultConfig)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// How the last steps of a replacement went.
    enum ReplacementCompletion {
        case completed
        /// `old` could not be marked; `marked` were marked before it, and
        /// `unmarked` (after it) were not tried.
        case markFailed(old: MemoryNoteRecord, error: String, marked: [String], unmarked: [String])
        /// Every old note is marked; the replacement could not be promoted.
        case promoteFailed(olds: [String], error: String)
    }

    /// The last steps of § 9's replacement order, for a replacement that is
    /// already on disk as a `candidate` with `supersedes`: mark each old
    /// note superseded, then give the replacement `status`. Stops at the
    /// first failure; nothing is undone. `memory.supersede`, an update from
    /// `memory.save`, and `memory.verify` finishing an interrupted pair all
    /// run these same steps.
    func completeReplacement(
        _ replacement: MemoryNoteRecord, superseding olds: [MemoryNoteRecord], status: MemoryNoteStatus
    ) -> ReplacementCompletion {
        var marked: [String] = []
        for (offset, old) in olds.enumerated() {
            do {
                try markSuperseded(old, by: replacement.handle)
                marked.append(old.handle)
            } catch {
                let unmarked = olds.dropFirst(offset + 1).map(\.handle)
                return .markFailed(old: old, error: error.localizedDescription, marked: marked, unmarked: unmarked)
            }
        }
        guard status != .candidate else { return .completed }
        do {
            let current = index.record(path: replacement.path) ?? replacement
            try updateFrontMatter(current, [("status", .string(status.rawValue))])
        } catch {
            return .promoteFailed(olds: marked, error: error.localizedDescription)
        }
        return .completed
    }

    /// The `incomplete` answer for a replacement that stopped part-way: what
    /// is on disk, and a way to finish it that never writes another
    /// replacement (`memory.verify` on the replacement finishes the pair).
    func replacementIncomplete(
        _ replacement: MemoryNoteRecord, _ completion: ReplacementCompletion, status: MemoryNoteStatus, lead: String
    ) -> MemoryWriteResult {
        let new = replacement.handle
        let message: String
        let related: [String]
        switch completion {
        case .completed:
            message = lead + "."
            related = []
        case let .markFailed(old, error, marked, unmarked):
            let done = marked.isEmpty ? "" : " \(Self.listed(marked)) \(marked.count == 1 ? "is" : "are") already marked superseded by \(new)."
            let open = [old.handle] + unmarked
            let openList = Self.listed(open)
            message = "\(lead) but could not mark \(old.handle) superseded (\(error)).\(done) \(openList) "
                + "\(open.count == 1 ? "is" : "are") unchanged and still current; \(new) is held as a candidate with supersedes: "
                + "[\(replacement.supersedes.joined(separator: ", "))], so no fact has two active notes. It is in memory.review. "
                + "Once \(old.handle) can be written, call memory.verify on \(new) with evidence to finish the replacement "
                + "(it marks \(openList) and promotes \(new)), or mark \(open.count == 1 ? "it" : "them") superseded in Obsidian."
            related = marked + open
        case let .promoteFailed(olds, error):
            message = "\(lead); \(Self.listed(olds)) \(olds.count == 1 ? "is" : "are") marked superseded by \(new), but \(new) could not be set "
                + "to \(status.rawValue) (\(error)); it stays a candidate in memory.review. Call memory.verify on \(new) "
                + "with evidence, or set its status in Obsidian."
            related = olds
        }
        return MemoryWriteResult(
            action: .incomplete, id: new, title: replacement.title, path: replacement.path,
            link: link(replacement.path), related: related, message: message
        )
    }

    /// `a`, `a and b`, `a, b and c`.
    static func listed(_ handles: [String]) -> String {
        guard handles.count > 1 else { return handles.first ?? "" }
        return handles.dropLast().joined(separator: ", ") + " and " + handles[handles.count - 1]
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

    public func verify(handle: String, evidence: [String], volatility: MemoryVolatility? = nil) async -> MemoryWriteResult {
        await serializedWrite { await self.performVerify(handle: handle, evidence: evidence, volatility: volatility) }
    }

    /// How quickly a note may go out of date, as an order: lowering it
    /// (towards `stable`) takes a note out of the stale queue. A missing or
    /// unrecognised value counts as `volatile`, the strictest reading.
    static func volatilityRank(_ value: MemoryVolatility?) -> Int {
        switch value {
        case .stable?: 0
        case .slow?: 1
        case .volatile?, nil: 2
        }
    }

    private func performVerify(handle: String, evidence: [String], volatility: MemoryVolatility?) -> MemoryWriteResult {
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
        // Settling volatility in the same edit (§ 8). Lowering it takes the
        // note out of the stale queue for good, so it needs evidence on this
        // call: a note is never silenced without a reason on record.
        var volatilityNote = ""
        if let volatility {
            let current = record.volatility.flatMap(MemoryVolatility.init(rawValue:))
            if current == volatility {
                volatilityNote = " Volatility stays \(volatility.rawValue)."
            } else {
                let lowering = Self.volatilityRank(volatility) < Self.volatilityRank(current)
                let callEvidence = evidence.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if lowering, !callEvidence {
                    return refusal("Lowering volatility from \(record.volatility ?? "unset") to \(volatility.rawValue) needs "
                        + "'evidence' on this call (why the note will not change, e.g. it records what happened on a date). "
                        + "Nothing was changed.")
                }
                updates.append(("volatility", .string(volatility.rawValue)))
                volatilityNote = " Volatility changed from \(record.volatility ?? "unset") to \(volatility.rawValue)"
                    + (volatility == .volatile ? "." : "; it no longer counts as stale.")
            }
        }
        let existing = record.evidenceList(in: self)
        let added = evidence.filter { !existing.contains($0) }
        if !added.isEmpty { updates.append(("evidence", .list(existing + added))) }

        // A candidate becomes active once it is verified with evidence
        // (given now, or already on the note), keeping § 9's rule that one
        // fact never has two active notes. A candidate whose `supersedes`
        // note is still active is an interrupted replacement: verify finishes
        // it with the same steps (mark the old note superseded, then promote).
        // A promoted candidate that `contradicts` a live note keeps that note
        // in its `contradicts` key, so memory.review still lists the conflict.
        var promotion = MemoryVerifyPromotion.notCandidate
        var related: [String] = []
        if record.statusValue == .candidate {
            let hasEvidence = (existing + evidence).contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let pending = record.supersedes.compactMap { self.record(handle: $0) }.filter { $0.statusValue == .active }
            let blocker = pending.lazy.compactMap { old -> (String, String)? in
                if old.domain != record.domain { return (old.handle, "it is in another domain, and supersede never crosses one") }
                return self.supersedeBlocker(old).map { (old.handle, $0) }
            }.first
            // A predecessor already superseded must name this candidate as
            // its replacement, and only it: one superseded by another note
            // already has a current replacement, and promoting this one
            // would leave two current notes for one fact.
            let elsewhere = record.supersedes.compactMap { self.record(handle: $0) }
                .filter { $0.statusValue == .superseded }
                .lazy.compactMap { old -> (MemoryNoteRecord, [String])? in
                    let others = old.supersededBy.filter { self.record(handle: $0)?.path != record.path }
                    return others.isEmpty ? nil : (old, others)
                }.first
            if let (old, others) = elsewhere {
                let names = others.map { handle in
                    self.record(handle: handle).map { "\($0.handle) (\"\($0.title)\")" } ?? handle
                }
                promotion = .supersededElsewhere(old: old.handle, by: names)
                related = [old.handle] + others
            } else if !hasEvidence {
                promotion = .needsEvidence(finishing: pending.map(\.handle))
                related = pending.map(\.handle)
            } else if let blocker {
                promotion = .blocked(old: blocker.0, reason: blocker.1)
                related = pending.map(\.handle)
            } else if pending.isEmpty {
                updates.append(("status", .string(MemoryNoteStatus.active.rawValue)))
                promotion = .promoted
            } else {
                promotion = .finishPair(pending)
            }
        }
        do {
            try updateFrontMatter(record, updates)
        } catch {
            return refusal(error.localizedDescription)
        }
        let day = clock.day()
        var message = "Marked verified on \(day)" + (added.isEmpty ? "." : " with \(added.count) new evidence item(s).")
            + volatilityNote
        func contradictionNote() -> String {
            let live = record.contradicts.compactMap { self.record(handle: $0) }
                .filter { $0.statusValue == .active || $0.statusValue == .candidate }
            related += live.map(\.handle)
            guard !live.isEmpty else { return "" }
            let names = live.map { "\($0.handle) (\"\($0.title)\")" }.joined(separator: ", ")
            return " It contradicts \(names), still current: both stay listed as a conflict in memory.review until one "
                + "is superseded or forgotten."
        }
        switch promotion {
        case .notCandidate:
            break
        case .promoted:
            message += " Promoted from candidate to active." + contradictionNote()
        case let .finishPair(olds):
            let current = index.record(path: record.path) ?? record
            let completion = completeReplacement(current, superseding: olds, status: .active)
            guard case .completed = completion else {
                return replacementIncomplete(current, completion, status: .active, lead: "Marked \(record.handle) verified on \(day)")
            }
            let handles = olds.map(\.handle).joined(separator: ", ")
            related = olds.map(\.handle)
            message += " Finished the replacement: marked \(handles) superseded by \(record.handle), then promoted "
                + "\(record.handle) from candidate to active." + contradictionNote()
        case let .needsEvidence(finishing):
            message += " It is still a candidate: promoting it to active needs at least one evidence item. Call "
                + "memory.verify again with 'evidence' (a session ref, command, path or URL that confirms it)"
                + (finishing.isEmpty ? "." : "; that also marks \(finishing.joined(separator: ", ")), which it supersedes and "
                    + "which is still active, superseded.")
        case let .supersededElsewhere(old, by):
            let current = by.joined(separator: ", ")
            message += " It is still a candidate: it supersedes \(old), but \(old) is already superseded by \(current), "
                + "so promoting this note would leave two current notes for one fact. If this note's statement is the "
                + "current one, call memory.supersede on \(by.count == 1 ? "that note" : "the current note") with this "
                + "statement (that writes one new replacement of it), then memory.forget this candidate; otherwise "
                + "memory.forget this candidate."
        case let .blocked(old, reason):
            message += " It is still a candidate: it supersedes \(old), which is still active and cannot be marked "
                + "superseded (\(reason)). Nothing else changed; \(old) stays current. Once \(old) can be written, call "
                + "memory.verify on \(record.handle) again, or mark \(old) superseded in Obsidian."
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
        await supersede(handles: [handle], text: text, evidence: evidence, why: why, author: author)
    }

    /// Replaces one or several notes with one new note (§ 8). Every old note
    /// is checked before anything is written; the replacement is created as
    /// a `candidate` whose `supersedes` lists them all, each old note is then
    /// marked `superseded` with `superseded_by`, and only then is the
    /// replacement promoted (§ 9). All of them must be in one domain.
    public func supersede(
        handles: [String], text: String, evidence: [String], why: String, author: String
    ) async -> MemoryWriteResult {
        await serializedWrite {
            await self.performSupersede(handles: handles, text: text, evidence: evidence, why: why, author: author)
        }
    }

    static let maxSupersededPerCall = 50

    private func performSupersede(
        handles: [String], text: String, evidence: [String], why: String, author: String
    ) -> MemoryWriteResult {
        let statement = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !statement.isEmpty else { return refusal("'text' is empty.") }
        let wanted = handles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return refusal("Name the note being replaced in 'id' (or several in 'ids').") }
        guard wanted.count <= Self.maxSupersededPerCall else {
            return refusal("At most \(Self.maxSupersededPerCall) notes can be replaced in one call. Nothing was written.")
        }
        if let kind = MemorySecretScanner.finding(in: [statement, why] + evidence) {
            return refusal("The text looks like it contains a credential (\(kind)). Nothing was stored.")
        }
        var olds: [MemoryNoteRecord] = []
        for handle in wanted {
            switch writableRecord(handle) {
            case let .failure(error): return refusal(error.message + " Nothing was written.")
            case let .success(found):
                // The same note named twice (id and basename) counts once.
                if !olds.contains(where: { $0.path == found.path }) { olds.append(found) }
            }
        }
        let first = olds[0]
        if let other = olds.first(where: { $0.domain != first.domain }) {
            func side(_ record: MemoryNoteRecord) -> String {
                record.domain.map { "the domain '\($0)'" } ?? "outside every domain"
            }
            return refusal("\(first.handle) is \(side(first)) but \(other.handle) is \(side(other)); one replacement never "
                + "crosses a domain boundary (docs/memory-engine.md § 7). Nothing was written. Replace them in separate calls.")
        }
        if let hub = olds.first(where: \.isHub), olds.count > 1 {
            return refusal("\(hub.handle) is a hub; a hub is replaced on its own, not merged with other notes. Nothing was written.")
        }
        for old in olds where old.statusValue == .superseded {
            let by = old.supersededBy.isEmpty ? "" : " by \(old.supersededBy.joined(separator: ", ")); supersede that note instead"
            return refusal("\(old.handle) is already superseded\(by). Nothing was written.")
        }
        // Entities: the union of the old notes' links that stay inside
        // their domain, first occurrence of each hub kept.
        var entities: [String] = []
        var entityKeys = Set<String>()
        for old in olds {
            for entity in old.entities {
                let key = MemoryMarkdown.frontMatterLink(entity)?.key ?? MemoryMarkdown.linkKey(entity)
                let hubs = index.records(basenameKey: key)
                guard hubs.isEmpty || hubs.contains(where: { $0.domain == first.domain }) else { continue }
                if entityKeys.insert(key).inserted { entities.append(entity) }
            }
        }
        let source: MemorySource = evidence.isEmpty ? .unverified : .verified
        // Tags and aliases carry over too, so the replacement stays findable
        // by the names the old notes were found by.
        let draft = NoteDraft(
            title: Self.derivedTitle(statement),
            kind: first.kindValue ?? .fact,
            status: .active,
            scope: first.scopeValue,
            entities: entities,
            tags: Self.normalisedTags(olds.flatMap(\.tags), limit: Self.maxListValues * 2),
            aliases: Self.normalisedNames(olds.flatMap(\.aliases), limit: Self.maxListValues * 2),
            author: author,
            volatility: first.volatility.flatMap(MemoryVolatility.init(rawValue:)) ?? .slow,
            confidence: evidence.isEmpty ? .medium : .high,
            source: source,
            supersedes: olds.map(\.handle),
            contradicts: [],
            evidence: evidence,
            text: statement,
            why: why,
            domain: first.domain
        )
        if let crossing = crossDomainLink(in: [statement, why] + evidence, destination: first.domain, scopeHint: false) {
            return refusal(crossing)
        }
        let created: MemoryNoteRecord
        switch writeReplacement(draft, superseding: olds) {
        case let .stopped(result): return result
        case let .written(record): created = record
        }
        let replaced = olds.map(\.handle)
        let message = replaced.count == 1
            ? "Wrote the replacement and linked both notes; \(replaced[0]) stays in the vault marked superseded."
            : "Wrote one replacement for \(replaced.count) notes and linked them: its supersedes lists \(Self.listed(replaced)), "
                + "and each of them stays in the vault marked superseded by \(created.handle)."
        return MemoryWriteResult(
            action: .superseded, id: created.handle, title: created.title, path: created.path,
            link: link(created.path), related: replaced,
            message: message
        )
    }

    // MARK: memory.forget

    /// Front-matter key holding `memory.forget`'s `why`.
    static let archivedReasonKey = "archived_reason"
    /// Front-matter key naming the note an archived note was merged into.
    static let mergedIntoKey = "merged_into"

    public func forget(handle: String, why: String, mergedInto: String? = nil) async -> MemoryWriteResult {
        await serializedWrite { await self.performForget(handle: handle, why: why, mergedInto: mergedInto) }
    }

    private func performForget(handle: String, why: String, mergedInto: String?) -> MemoryWriteResult {
        let reason = why.trimmingCharacters(in: .whitespacesAndNewlines)
        if let kind = MemorySecretScanner.finding(in: [reason]) {
            return refusal("The reason looks like it contains a credential (\(kind)). Nothing was changed.")
        }
        let record: MemoryNoteRecord
        switch writableRecord(handle) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): record = found
        }
        let recordFolder = record.path.split(separator: "/").dropLast().joined(separator: "/")
        if let crossing = crossDomainLink(in: [reason], destination: record.domain, scopeHint: false, folder: recordFolder) {
            return refusal(crossing)
        }
        var target: MemoryNoteRecord?
        if let wanted = mergedInto?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty {
            guard let found = self.record(handle: wanted) else {
                return refusal("'mergedInto': no note with id '\(wanted)'. Nothing was changed.")
            }
            guard found.path != record.path else {
                return refusal("'mergedInto' names the note being forgotten. Nothing was changed.")
            }
            guard found.domain == record.domain else {
                return refusal("'mergedInto' names \(found.handle), which is in another domain; the engine never links across "
                    + "a domain boundary (docs/memory-engine.md § 7). Nothing was changed.")
            }
            switch found.statusValue {
            case .active, .candidate: break
            case .superseded:
                let by = found.supersededBy.isEmpty ? "" : "; its replacement is \(found.supersededBy.joined(separator: ", "))"
                return refusal("'mergedInto' names \(found.handle), which is superseded\(by). Name the current note. Nothing was changed.")
            case .archived:
                return refusal("'mergedInto' names \(found.handle), which is archived. Name the current note. Nothing was changed.")
            }
            target = found
        }
        // Only status and the two named keys change: forgetting archives,
        // nothing is deleted (§ 1).
        var updates: [(String, MemoryYAMLValue)] = []
        if record.statusValue != .archived { updates.append(("status", .string(MemoryNoteStatus.archived.rawValue))) }
        if !reason.isEmpty { updates.append((Self.archivedReasonKey, .string(reason))) }
        if let target { updates.append((Self.mergedIntoKey, .string(target.handle))) }
        do {
            try updateFrontMatter(record, updates)
        } catch {
            return refusal(error.localizedDescription)
        }
        let merged = target.map { " Its content now lives in \($0.handle) (\"\($0.title)\"), recorded as \(Self.mergedIntoKey)." } ?? ""
        let kept = reason.isEmpty ? "" : " The reason is kept as \(Self.archivedReasonKey)."
        let message = record.statusValue == .archived
            ? "Already archived." + kept + merged
            : "Archived. The file stays in the vault; it no longer appears in search or context." + kept + merged
        return MemoryWriteResult(
            action: .archived, id: record.handle, title: record.title, path: record.path,
            link: link(record.path), related: target.map { [$0.handle] } ?? [], message: message
        )
    }

    // MARK: memory.rehome

    /// Moves a note to another hub: its `scope` becomes the hub's and its
    /// `entities` link the new hub instead of the old scope's hub. Only
    /// those keys and `updated` change; the body and file stay where they
    /// are (§ 8).
    public func rehome(handle: String, project: String) async -> MemoryWriteResult {
        await serializedWrite { await self.performRehome(handle: handle, project: project) }
    }

    private func performRehome(handle: String, project: String) -> MemoryWriteResult {
        let slug = MemoryVaultPaths.kebab(project.trimmingCharacters(in: .whitespacesAndNewlines))
        guard slug != "note" else {
            return refusal("'project' must name an existing hub (its slug, e.g. vibe-bar). Nothing was changed.")
        }
        let record: MemoryNoteRecord
        switch writableRecord(handle) {
        case let .failure(error): return refusal(error.message)
        case let .success(found): record = found
        }
        guard !record.isHub else {
            return refusal("\(record.handle) is a hub; a hub's scope names itself, so it is not moved under another hub. Nothing was changed.")
        }
        let hubs = index.records(basenameKey: slug).filter {
            $0.isHub && ($0.folderClass == .normal || $0.folderClass == .segregated)
        }
        guard let hub = hubs.first else {
            return refusal("No hub named \(slug). Create it first with memory.save (kind 'hub', project '\(slug)'). Nothing was changed.")
        }
        guard hubs.count == 1 else {
            return refusal("Several hubs are named \(slug) (\(hubs.map(\.path).joined(separator: ", "))); resolve the duplicate "
                + "basename first. Nothing was changed.")
        }
        guard hub.statusValue == .active else {
            return refusal("The hub \(slug) is \(hub.statusValue.rawValue); move notes only to a current hub. Nothing was changed.")
        }
        guard hub.domain == record.domain else {
            let side = record.domain.map { "the domain '\($0)'" } ?? "outside every domain"
            let hubSide = hub.domain.map { "the domain '\($0)'" } ?? "outside every domain"
            return refusal("\(record.handle) is \(side) and the hub \(slug) is \(hubSide); the engine never links across a "
                + "domain boundary (docs/memory-engine.md § 7). Nothing was changed.")
        }
        // A hub scoped `host:<slug>` (or another prefix) keeps its own
        // prefix; any other hub is a project.
        let newScope = hub.scopeValue.slug == slug && hub.scopeValue.isValid ? hub.scopeValue : MemoryScope.project(slug)
        // Entity keys are case-folded (`linkKey`), so the scope slug is too.
        let oldSlug = record.scopeValue.slug.map(MemoryMarkdown.linkKey)
        var dropped: [String] = []
        var entities: [String] = []
        for entity in record.entities {
            let key = MemoryMarkdown.frontMatterLink(entity)?.key ?? MemoryMarkdown.linkKey(entity)
            if let oldSlug, key == oldSlug, oldSlug != slug {
                dropped.append(entity)
                continue
            }
            entities.append(entity)
        }
        let hasLink = entities.contains { (MemoryMarkdown.frontMatterLink($0)?.key ?? MemoryMarkdown.linkKey($0)) == slug }
        if !hasLink { entities.append("[[\(slug)]]") }
        if record.scope == newScope.raw, entities == record.entities {
            return MemoryWriteResult(
                action: .rehomed, id: record.handle, title: record.title, path: record.path,
                link: link(record.path), related: [hub.handle],
                message: "Already under \(slug): scope is \(newScope.raw) and entities link [[\(slug)]]. Nothing changed."
            )
        }
        do {
            try updateFrontMatter(record, [
                ("scope", .string(newScope.raw)),
                ("entities", .list(entities)),
                ("updated", .string(clock.timestamp()))
            ])
        } catch {
            return refusal(error.localizedDescription)
        }
        let droppedNote = dropped.isEmpty ? "" : "; dropped \(dropped.joined(separator: ", ")) from entities"
        return MemoryWriteResult(
            action: .rehomed, id: record.handle, title: record.title, path: record.path,
            link: link(record.path), related: [hub.handle],
            message: "Moved from \(record.scope) to \(newScope.raw): entities now link [[\(slug)]]\(droppedNote). The body and the "
                + "file's place are unchanged; links in the body stay as written. Both hubs' state blocks follow on the next daily pass."
        )
    }

    // MARK: memory.save with kind hub and replaceLead

    /// Replaces a hub's lead paragraph — the text between its H1 and its
    /// marked block, nothing else — and appends the previous lead to a
    /// `## History` section at the end of the hub, so nothing is lost. The
    /// front matter gains only a new `updated`. Same guards as any save:
    /// secrets (checked by the caller), cross-domain links, marker text.
    private func performReplaceHubLead(_ request: MemorySaveRequest, text: String) -> MemoryWriteResult {
        let project = request.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slug = MemoryVaultPaths.kebab(project)
        guard !project.isEmpty, slug != "note" else {
            return refusal("replaceLead needs 'project': the slug of the hub whose lead paragraph to replace. Nothing was written.")
        }
        let markers = [MemoryMarkdown.managedBlockBegin, MemoryMarkdown.managedBlockEnd]
        if [text, request.why ?? ""].contains(where: { part in markers.contains { part.contains($0) } }) {
            return refusal("The text contains the hub's state-block markers, which the engine places itself. Nothing was written; "
                + "send the lead paragraph without them.")
        }
        // `why` is quoted into the History entry, so it follows the same
        // rules: a heading there would become the hub's last section, and a
        // fence could hide the state block or turn code into live text.
        let why = request.why ?? ""
        guard MemoryMarkdown.headings(in: text).isEmpty, MemoryMarkdown.headings(in: why).isEmpty else {
            return refusal("A lead paragraph and its 'why' have no headings; send them as plain paragraphs. Nothing was written.")
        }
        guard !MemoryMarkdown.containsFenceLine(text), !MemoryMarkdown.containsFenceLine(why) else {
            return refusal("A hub lead is a short paragraph: 'text' and 'why' may not contain a code fence (``` or ~~~). "
                + "Use inline `code` instead. Nothing was written.")
        }
        let hubs = index.records(basenameKey: slug).filter(\.isHub)
        guard let hub = hubs.first else {
            return refusal("No hub named \(slug); call memory.save with kind 'hub' without replaceLead to create it. Nothing was written.")
        }
        guard hubs.count == 1 else {
            return refusal("Several hubs are named \(slug) (\(hubs.map(\.path).joined(separator: ", "))); resolve the duplicate "
                + "basename first. Nothing was written.")
        }
        guard hub.statusValue == .active else {
            return refusal("The hub \(slug) is \(hub.statusValue.rawValue); only a current hub's lead is replaced. Nothing was written.")
        }
        do {
            _ = try files.resolveForWrite(hub.path, target: .hubLead, config: vaultConfig)
        } catch {
            return refusal("\(error.localizedDescription) Nothing was written.")
        }
        let folder = hub.path.split(separator: "/").dropLast().joined(separator: "/")
        if let crossing = crossDomainLink(in: [text, request.why ?? ""], destination: hub.domain, scopeHint: false, folder: folder) {
            return refusal(crossing)
        }
        let original: String
        do {
            original = try files.read(hub.path)
        } catch {
            return refusal(error.localizedDescription)
        }
        let document = MemoryNoteDocument(text: original)
        let location: MemoryMarkdown.HubLeadLocation
        switch MemoryMarkdown.hubLead(in: document.body) {
        case let .failure(error):
            return refusal("The lead of \(hub.path) cannot be replaced by a tool: \(error.message). Edit it in Obsidian. Nothing was written.")
        case let .success(found): location = found
        }
        let newline = document.body.contains("\r\n") ? "\r\n" : "\n"
        var lines = document.body.components(separatedBy: "\n")
        let oldLead = lines[(location.h1Line + 1)..<location.beginLine].joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalised = text.replacingOccurrences(of: "\r\n", with: "\n")
        if oldLead.replacingOccurrences(of: "\r\n", with: "\n") == normalised {
            return MemoryWriteResult(
                action: .alreadyKnown, id: hub.handle, title: hub.title, path: hub.path, link: link(hub.path), related: [],
                message: "The hub's lead already reads exactly so; nothing changed."
            )
        }
        let cr = newline == "\r\n" ? "\r" : ""
        let leadLines = ([""] + normalised.components(separatedBy: "\n") + [""]).map { $0 + cr }
        lines.replaceSubrange((location.h1Line + 1)..<location.beginLine, with: leadLines)
        var body = lines.joined(separator: "\n")
        let day = clock.day()
        let trimmedWhy = why.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r\n", with: "\n")
        let note = "_Replaced by \(Self.cleanAuthor(request.author)) on \(day)" + (trimmedWhy.isEmpty ? "._" : ": \(trimmedWhy)_")
        // The boundary is checked on what will be written, after
        // interpolation, not only on the raw arguments (§ 7).
        if let crossing = crossDomainLink(
            in: [normalised] + (oldLead.isEmpty ? [] : [note]), destination: hub.domain, scopeHint: false, folder: folder
        ) {
            return refusal(crossing)
        }
        if !oldLead.isEmpty {
            let entry = "### Lead until \(day)\n\n\(oldLead.replacingOccurrences(of: "\r\n", with: "\n"))\n\n\(note)\n"
            let lastH2 = MemoryMarkdown.headings(in: body).last { $0.level == 2 }
            let section = lastH2?.text == Self.hubHistoryHeading ? entry : "## \(Self.hubHistoryHeading)\n\n" + entry
            // Strip line terminators scalar by scalar: "\r\n" is one
            // Character, so a Character-level suffix test misses it.
            var scalars = body.unicodeScalars
            while let last = scalars.last, last == "\n" || last == "\r" { scalars.removeLast() }
            body = String(scalars) + ("\n\n" + section).replacingOccurrences(of: "\n", with: newline)
        }
        // Whatever the input, the result must still have the same state
        // block where every reader finds it, or nothing is written.
        guard case .success = MemoryMarkdown.hubLead(in: body),
              MemoryMarkdown.managedBlock(in: body) == MemoryMarkdown.managedBlock(in: document.body)
        else {
            return refusal("The new lead would leave \(hub.path)'s state block unreadable; nothing was written. Send plain paragraphs.")
        }
        let stamped = document.setting([("updated", .string(clock.timestamp()))])
        let rendered = stamped.render()
        let newText = String(rendered.prefix(rendered.count - stamped.body.count)) + body
        updateState { $0.pendingWrites.append(hub.path) }
        defer { updateState { $0.pendingWrites.removeAll { $0 == hub.path } } }
        do {
            try files.write(Data(newText.utf8), to: hub.path, target: .hubLead, config: vaultConfig, exclusive: false)
        } catch {
            return refusal(error.localizedDescription)
        }
        reindex(path: hub.path)
        SafeLog.info("Memory: replaced a hub's lead paragraph")
        let kept = oldLead.isEmpty ? " The hub had no lead before." : " The previous lead is kept under ## \(Self.hubHistoryHeading) at the end of the hub."
        return MemoryWriteResult(
            action: .updated, id: hub.handle, title: hub.title, path: hub.path, link: link(hub.path), related: [],
            message: "Replaced the lead paragraph of \(hub.path) (the text between its title and its state block).\(kept) "
                + "Nothing else in the hub changed; title, evidence and source are not touched by replaceLead."
        )
    }

    /// The closing section of a hub that keeps its replaced leads.
    static let hubHistoryHeading = "History"
}

extension MemoryNoteRecord {
    /// Evidence as currently on disk (the record caches parsed front matter,
    /// but evidence is re-read so a merge never drops an item added in Obsidian).
    func evidenceList(in engine: isolated MemoryEngine) -> [String] {
        guard let text = try? engine.files.read(path) else { return [] }
        return MemoryNoteDocument(text: text).value("evidence")?.listValue ?? []
    }
}

/// What `memory.verify` does to a note's status.
enum MemoryVerifyPromotion {
    /// The note was not a candidate; its status is unchanged.
    case notCandidate
    /// Candidate → active.
    case promoted
    /// Candidate whose `supersedes` notes are still active: mark them
    /// superseded, then promote it.
    case finishPair([MemoryNoteRecord])
    /// Still a candidate: no evidence on the call or the note. `finishing`
    /// lists the still-active notes it supersedes.
    case needsEvidence(finishing: [String])
    /// Still a candidate: `old`, which it supersedes, is already superseded
    /// by other notes (`by`, as `id ("title")`).
    case supersededElsewhere(old: String, by: [String])
    /// Still a candidate: an old note it supersedes cannot be marked.
    case blocked(old: String, reason: String)
}
