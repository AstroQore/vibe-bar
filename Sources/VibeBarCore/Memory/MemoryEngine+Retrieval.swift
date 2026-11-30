import Foundation

public struct MemorySearchRequest: Sendable, Equatable {
    public var query: String
    /// `global`, `project:<slug>`, …, a segregated domain (`company`) to keep
    /// only it, or `-company` to leave it out.
    public var scope: String?
    public var kind: MemoryNoteKind?
    public var project: String?
    public var includeCold: Bool
    public var limit: Int
    public var maxChars: Int
    /// The task the query serves, for the judge stage.
    public var task: String?
    /// Superseded notes are left out unless a caller asks for them (they
    /// rank low and carry the "superseded" flag when included).
    public var includeSuperseded: Bool

    public static let defaultLimit = 10
    public static let defaultMaxChars = 4_000

    public init(
        query: String,
        scope: String? = nil,
        kind: MemoryNoteKind? = nil,
        project: String? = nil,
        includeCold: Bool = false,
        limit: Int = defaultLimit,
        maxChars: Int = defaultMaxChars,
        task: String? = nil,
        includeSuperseded: Bool = false
    ) {
        self.includeSuperseded = includeSuperseded
        self.query = query
        self.scope = scope
        self.kind = kind
        self.project = project
        self.includeCold = includeCold
        self.limit = limit
        self.maxChars = maxChars
        self.task = task
    }
}

public enum MemoryRetrievalOptions {
    /// Judge scores below this drop a candidate (§ 6 stage 4).
    public static let judgeThreshold = 0.3
    /// Reciprocal-rank constant.
    static let rrfK = 60.0
    /// At most this many chunks of one note in one answer.
    static let chunksPerNote = 2
    static let pinnedBoost = 2.0
    static let candidatePenalty = 0.5
    static let stalePenalty = 0.7
    static let supersededPenalty = 0.3
    /// `memory.context` admits a segregated note for the task only when it
    /// ranks this high — "clearly relevant" (§ 7).
    static let contextDomainTopRanks = 3
    /// Score multiplier for the cwd's own domain in `memory.context`.
    static let contextDomainPreference = 1.5
    /// `memory.context` with a cwd project: a note of that project (its
    /// scope, an `entities` link to its hub, or the hub itself) is lifted,
    /// and a note or hub of another project lowered, so a lexical hit in
    /// another project's title (a task saying "bug" meeting a hub called
    /// "Debug Agent") never outranks the cwd's own project.
    static let contextProjectPreference = 2.0
    static let contextOtherProjectPenalty = 0.5
}

extension MemoryEngine {
    // MARK: Records

    func records() -> [MemoryNoteRecord] { index.allRecords() }

    // MARK: memory.search

    public func search(_ request: MemorySearchRequest) async -> MemorySearchResult {
        let ranked = await rankedCandidates(request)
        let budgeted = budget(ranked, limit: request.limit, maxChars: request.maxChars, numbered: true)
        recordHits(budgeted.items.map(\.id))
        var notice: String?
        if budgeted.items.isEmpty, ranked.isEmpty {
            notice = request.query.trimmingCharacters(in: .whitespaces).count < 3
                ? "No memory matched. Queries under three characters only match titles and tags."
                : "No memory matched."
        }
        return MemorySearchResult(items: budgeted.items, omitted: budgeted.omitted, notice: notice)
    }

    /// Lexical → semantic → graph → judge → ranking (§ 6), before the budget.
    func rankedCandidates(_ request: MemorySearchRequest) async -> [MemorySearchItem] {
        let classes = classes(includeCold: request.includeCold)
        let scopeFilter = MemoryScopeFilter.parse(request.scope, domains: vaultConfig.restricted)
        let wanted = max(request.limit, 1) * 8
        var recordCache: [String: MemoryNoteRecord] = [:]
        func record(_ path: String) -> MemoryNoteRecord? {
            if let cached = recordCache[path] { return cached }
            let fetched = index.record(path: path)
            recordCache[path] = fetched
            return fetched
        }
        let projectSlug = request.project.map(MemoryVaultPaths.kebab)
        let statuses = Self.searchableStatuses(includeSuperseded: request.includeSuperseded)
        func passes(_ record: MemoryNoteRecord) -> Bool {
            guard classes.contains(record.folderClass), statuses.contains(record.statusValue) else { return false }
            guard scopeFilter.admits(record) else { return false }
            if let kind = request.kind, record.kind != kind.rawValue { return false }
            if let projectSlug {
                let inScope = record.scopeValue.prefix == .project && record.scopeValue.slug == projectSlug
                guard inScope || record.entityKeys.contains(projectSlug) || record.basename.lowercased() == projectSlug else {
                    return false
                }
            }
            return true
        }

        struct Candidate {
            var record: MemoryNoteRecord
            var chunk: MemoryChunk
            var score: Double
            var flags: [String]
        }
        var candidates: [Candidate] = []
        var perNote: [String: Int] = [:]
        // Eligibility is decided before the candidate cap: a page of hits
        // that are all archived, out of scope or over the per-note cap must
        // not hide an eligible hit ranked after it.
        func take(_ hit: MemoryChunkHit) {
            guard candidates.count < wanted, let record = record(hit.path), passes(record) else { return }
            let used = perNote[hit.path, default: 0]
            guard used < MemoryRetrievalOptions.chunksPerNote else { return }
            perNote[hit.path] = used + 1
            let position = Double(candidates.count)
            candidates.append(Candidate(
                record: record,
                chunk: MemoryChunk(ordinal: hit.ordinal, heading: hit.heading, text: hit.text),
                score: 1 / (MemoryRetrievalOptions.rrfK + position),
                flags: []
            ))
        }

        // 1. Lexical.
        if !MemoryIndexDatabase.ftsTerms(request.query).isEmpty {
            pagedLexical(
                query: request.query, classes: classes, statuses: statuses, kind: request.kind?.rawValue,
                pageSize: wanted, enough: { candidates.count >= wanted }, visit: take
            )
        }
        if candidates.isEmpty {
            titleAndTagMatches(request.query, classes: classes, limit: wanted) { record in passes(record) }
                .forEach(take)
        }

        // 2. Semantic: cosine fused by reciprocal rank, when an embedder is
        //    configured.
        if let embedder = configuration.embedder, !candidates.isEmpty,
           let queryVector = try? await embedder.embed([request.query]).first {
            var cosines: [(Int, Double)] = []
            for (position, candidate) in candidates.enumerated() {
                var vector = index.embedding(
                    chunkPath: candidate.record.path, ordinal: candidate.chunk.ordinal, model: embedder.modelIdentifier
                )
                if vector == nil, let fresh = try? await embedder.embed([candidate.chunk.text]).first {
                    index.storeEmbedding(
                        chunkPath: candidate.record.path, ordinal: candidate.chunk.ordinal,
                        model: embedder.modelIdentifier, vector: fresh
                    )
                    vector = fresh
                }
                if let vector { cosines.append((position, Self.cosine(queryVector, vector))) }
            }
            for (rank, entry) in cosines.sorted(by: { $0.1 > $1.1 }).enumerated() {
                candidates[entry.0].score += 1 / (MemoryRetrievalOptions.rrfK + Double(rank))
            }
            candidates.sort { $0.score > $1.score }
        }

        // 3. Graph: hubs linked from the top notes, within the linking
        //    note's own domain (no cross-references, § 7).
        var seen = Set(candidates.map(\.record.path))
        var topNotes: [MemoryNoteRecord] = []
        for candidate in candidates where !topNotes.contains(where: { $0.path == candidate.record.path }) {
            topNotes.append(candidate.record)
            if topNotes.count == 5 { break }
        }
        let floor = candidates.last.map { $0.score * 0.9 } ?? 1 / MemoryRetrievalOptions.rrfK
        for note in topNotes {
            for key in index.outgoingLinkKeys(path: note.path) {
                for hub in index.records(basenameKey: key)
                where hub.isHub && hub.domain == note.domain && !seen.contains(hub.path) && passes(hub) {
                    seen.insert(hub.path)
                    candidates.append(Candidate(record: hub, chunk: hubChunk(hub), score: floor, flags: ["graph"]))
                }
            }
        }

        // 4. Judge.
        if configuration.judge.isModelBacked, !candidates.isEmpty {
            let inputs = candidates.map { candidate in
                MemoryJudgeCandidate(
                    handle: candidate.record.handle, title: candidate.record.title,
                    kind: candidate.record.kind, scope: candidate.record.scope, text: candidate.chunk.text
                )
            }
            if let scores = try? await configuration.judge.rerank(query: request.query, task: request.task, candidates: inputs) {
                var drop = Set<Int>()
                for (position, score) in scores.enumerated() where position < candidates.count {
                    guard let score else { continue }
                    if score < MemoryRetrievalOptions.judgeThreshold {
                        drop.insert(position)
                    } else {
                        candidates[position].score *= 0.5 + score
                    }
                }
                candidates = candidates.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
            }
        }

        // 5. Ranking rules.
        var items: [MemorySearchItem] = []
        for candidate in candidates {
            var score = candidate.score
            let record = candidate.record
            let trust = MemoryFormatting.trust(for: record, clock: clock)
            if record.pinned { score *= MemoryRetrievalOptions.pinnedBoost }
            if record.statusValue == .candidate { score *= MemoryRetrievalOptions.candidatePenalty }
            if record.statusValue == .superseded { score *= MemoryRetrievalOptions.supersededPenalty }
            if trust.stale { score *= MemoryRetrievalOptions.stalePenalty }
            items.append(item(record: record, chunk: candidate.chunk, score: score, extraFlags: candidate.flags))
        }
        return items.sorted { $0.score > $1.score }
    }

    /// Queries under three characters (or whose terms all are): titles,
    /// tags and file names containing the query (§ 6 stage 1 fallback).
    /// `admit` is applied before the limit, like the lexical stage's filters.
    func titleAndTagMatches(
        _ query: String,
        classes: Set<MemoryFolderClass>,
        limit: Int,
        admit: (MemoryNoteRecord) -> Bool = { _ in true }
    ) -> [MemoryChunkHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        // Rank every match first (no early stop, or an exact tag late in path
        // order loses to a loose title match), then read chunks for the kept.
        var matches: [(record: MemoryNoteRecord, rank: Double)] = []
        for record in records() where classes.contains(record.folderClass) && admit(record) {
            let exactTag = record.tags.contains { $0.lowercased() == needle }
            let inTitle = record.title.lowercased().contains(needle) || record.basename.lowercased().contains(needle)
            let inTag = record.tags.contains { $0.lowercased().contains(needle) }
            guard exactTag || inTitle || inTag else { continue }
            matches.append((record, exactTag ? 0.0 : (record.title.lowercased() == needle ? 0.5 : 1.0)))
        }
        return matches.sorted { ($0.rank, $0.record.path) < ($1.rank, $1.record.path) }.prefix(limit).map { match in
            let record = match.record
            let chunk = index.chunks(path: record.path).first ?? MemoryChunk(ordinal: 0, heading: "", text: record.title)
            return MemoryChunkHit(path: record.path, ordinal: chunk.ordinal, heading: chunk.heading, text: chunk.text, rank: match.rank)
        }
    }

    /// The statuses a retrieval call may return. Archived never; superseded
    /// only when the caller asks for it.
    static func searchableStatuses(includeSuperseded: Bool) -> Set<MemoryNoteStatus> {
        includeSuperseded ? [.active, .candidate, .superseded] : [.active, .candidate]
    }

    /// Lexical hits in rank order, a page at a time, until `enough()` says
    /// the caller has what it needs or the ranking runs out. Status and kind
    /// filter in SQL; the caller's `visit` applies everything else, so no
    /// filter acts after a cap. At most `maxPages` pages are read.
    func pagedLexical(
        query: String,
        classes: Set<MemoryFolderClass>,
        statuses: Set<MemoryNoteStatus>,
        kind: String? = nil,
        pageSize: Int,
        maxPages: Int = 50,
        enough: () -> Bool,
        visit: (MemoryChunkHit) -> Void
    ) {
        let size = max(pageSize, 16)
        for page in 0..<maxPages {
            let hits = index.lexical(
                query: query, classes: classes, statuses: statuses, kind: kind, limit: size, offset: page * size
            )
            for hit in hits {
                visit(hit)
                if enough() { return }
            }
            if hits.count < size { return }
        }
    }

    /// A hub's state block when it has one, otherwise its first chunk. The
    /// block is taken from the whole body, not from the index's chunks: a
    /// block with a heading or longer than one chunk spans several of them.
    func hubChunk(_ hub: MemoryNoteRecord) -> MemoryChunk {
        if let text = try? files.read(hub.path),
           let inner = MemoryMarkdown.managedBlock(in: MemoryNoteDocument(text: text).body) {
            let ordinal = index.chunks(path: hub.path)
                .first { $0.text.contains(MemoryMarkdown.managedBlockBegin) }?.ordinal ?? 0
            return MemoryChunk(ordinal: ordinal, heading: "state", text: inner)
        }
        return index.chunks(path: hub.path).first ?? MemoryChunk(ordinal: 0, heading: "", text: hub.title)
    }

    /// Whole items only, in rank order, until `maxChars`: an item that does
    /// not fit is skipped, never cut (§ 6).
    func budget(_ items: [MemorySearchItem], limit: Int, maxChars: Int, numbered: Bool) -> (items: [MemorySearchItem], omitted: Int) {
        var kept: [MemorySearchItem] = []
        var used = 0
        var omitted = 0
        for item in items {
            guard kept.count < limit else { omitted += 1; continue }
            let cost = MemoryFormatting.text(item, index: numbered ? kept.count + 1 : nil).count + 2
            if used + cost > maxChars {
                omitted += 1
                continue
            }
            kept.append(item)
            used += cost
        }
        return (kept, omitted)
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0, na = 0.0, nb = 0.0
        for index in a.indices {
            dot += Double(a[index] * b[index])
            na += Double(a[index] * a[index])
            nb += Double(b[index] * b[index])
        }
        return na == 0 || nb == 0 ? 0 : dot / (na.squareRoot() * nb.squareRoot())
    }

    // MARK: memory.context

    /// The hub of the project `cwd` belongs to: the deepest path component
    /// that names a hub, so a worktree inside a repo still finds the repo.
    /// A hub in a segregated domain counts; a cold one does not, and neither
    /// does an archived or superseded one — unless `includeRetired`, which
    /// only domain attribution on save uses: a project whose hub was retired
    /// still belongs to its domain.
    public func projectHub(forWorkingDirectory cwd: String, includeRetired: Bool = false) -> MemoryNoteRecord? {
        for slug in MemoryVaultPaths.candidateSlugs(forWorkingDirectory: cwd) {
            if let hub = index.records(basenameKey: slug).first(where: {
                $0.isHub && ($0.folderClass == .normal || $0.folderClass == .segregated)
                    && (includeRetired || ($0.statusValue != .archived && $0.statusValue != .superseded))
            }) {
                return hub
            }
        }
        return nil
    }

    public func context(cwd: String?, task: String?, maxChars: Int = 3_000) async -> MemoryContextResult {
        let hub = cwd.flatMap { projectHub(forWorkingDirectory: $0) }
        let projectDomain = hub?.domain
        let all = records().filter {
            ($0.folderClass == .normal || $0.folderClass == .segregated)
                && $0.statusValue != .archived && $0.statusValue != .superseded
        }
        let slug = hub?.basename.lowercased()
        var shown = Set<String>()
        var omitted = 0
        var remaining = maxChars
        var sections: [MemoryContextSection] = []

        func firstChunk(_ record: MemoryNoteRecord) -> MemoryChunk {
            index.chunks(path: record.path).first ?? MemoryChunk(ordinal: 0, heading: "", text: record.title)
        }
        func addSection(_ title: String, _ items: [MemorySearchItem], share: Double) {
            let cap = min(remaining, max(0, Int(Double(maxChars) * share)))
            let fresh = items.filter { !shown.contains($0.path) }
            let fitted = budget(fresh, limit: 8, maxChars: cap, numbered: false)
            omitted += fitted.omitted
            guard !fitted.items.isEmpty else { return }
            fitted.items.forEach { shown.insert($0.path) }
            remaining -= fitted.items.reduce(0) { $0 + MemoryFormatting.text($1).count + 2 }
            sections.append(MemoryContextSection(title: title, items: fitted.items))
        }

        // Standing preferences: the user hub, then active global preferences
        // outside any domain, plus the project domain's own preferences.
        var preferences: [MemorySearchItem] = []
        let preferenceCap = min(remaining, max(0, Int(Double(maxChars) * 0.35)))
        var preferenceLeft = preferenceCap
        if let userHub = all.first(where: { $0.path == "user/preferences.md" }) {
            let hubItem = item(record: userHub, chunk: hubChunk(userHub), score: 1)
            preferences.append(hubItem)
            preferenceLeft -= MemoryFormatting.text(hubItem).count + 2
        }
        let preferenceNotes = all
            .filter {
                $0.kind == MemoryNoteKind.preference.rawValue && $0.statusValue == .active
                    && ($0.domain == nil ? $0.scope == MemoryScope.global.raw : $0.domain == projectDomain)
            }
            .sorted { ($0.pinned ? 0 : 1, $1.updated ?? "") < ($1.pinned ? 0 : 1, $0.updated ?? "") }
            .prefix(6)
        // A preference is short and read whole: its body (not its first
        // chunk, which may be only the H1) shares the section's budget, cut
        // at a paragraph with a pointer to the note when it is longer.
        for (offset, record) in preferenceNotes.enumerated() {
            let empty = item(record: record, chunk: MemoryChunk(ordinal: 0, heading: "", text: ""), score: 1)
            let overhead = MemoryFormatting.text(empty).count + 2
            let share = preferenceLeft / max(1, preferenceNotes.count - offset)
            // Not even one paragraph fits the share: offer the first one
            // anyway and let the section budget decide.
            let body = wholeBody(record, maxChars: share - overhead)
                ?? (pinnedParagraphs(record).first ?? record.title) + continuation(record)
            let full = item(record: record, chunk: MemoryChunk(ordinal: 0, heading: "", text: body), score: 1)
            preferences.append(full)
            let cost = MemoryFormatting.text(full).count + 2
            if cost <= preferenceLeft { preferenceLeft -= cost }
        }
        addSection("Preferences", preferences, share: 0.35)

        // The project hub's state block. A block longer than the section's
        // share is cut at a line with a pointer to the hub, never dropped:
        // dropping it left the task section, led by other projects' hits,
        // as the only project context.
        if let hub {
            let cap = min(remaining, max(0, Int(Double(maxChars) * 0.25)))
            addSection("Project", [fittedHubItem(hub, maxChars: cap)], share: 0.25)
        }

        // Open workstreams, from the project's own domain only.
        let workstreams = all.filter { record in
            guard record.kind == MemoryNoteKind.workstream.rawValue, record.statusValue == .active,
                  record.domain == projectDomain else { return false }
            guard let slug else { return record.scope == MemoryScope.global.raw }
            return record.entityKeys.contains(slug) || record.scopeValue.slug == slug
        }
        .sorted { ($0.updated ?? "") > ($1.updated ?? "") }
        .prefix(6)
        .map { item(record: $0, chunk: firstChunk($0), score: 1) }
        addSection("Open workstreams", Array(workstreams), share: 0.15)

        // Notes most relevant to the task. The project's domain is preferred;
        // any other domain's note enters only when it ranks near the top.
        if let task, !task.trimmingCharacters(in: .whitespaces).isEmpty {
            var ranked = await rankedCandidates(MemorySearchRequest(
                query: task, limit: 12, maxChars: maxChars, task: task, includeSuperseded: false
            ))
            // Each item's domain comes from its own record, so a note missing
            // from any precomputed set can never pass as "no domain".
            var domains: [String: String?] = [:]
            var rankedRecords: [String: MemoryNoteRecord] = [:]
            for item in ranked where domains[item.path] == nil {
                guard let record = index.record(path: item.path) else { continue }
                domains[item.path] = .some(record.domain)
                rankedRecords[item.path] = record
            }
            ranked = ranked.enumerated().compactMap { position, item -> MemorySearchItem? in
                // Not in the index any more: nothing to attribute, drop it.
                guard let known = domains[item.path] else { return nil }
                guard let domain = known else { return item }
                if domain == projectDomain { return item }
                return position < MemoryRetrievalOptions.contextDomainTopRanks ? item : nil
            }
            if let projectDomain {
                ranked = ranked.map { item in
                    guard (domains[item.path] ?? nil) == projectDomain else { return item }
                    return item.rescored(item.score * MemoryRetrievalOptions.contextDomainPreference)
                }
                .sorted { $0.score > $1.score }
            }
            if let hub, let slug {
                ranked = ranked.map { item in
                    guard let record = rankedRecords[item.path] else { return item }
                    let factor: Double
                    if Self.belongs(record, toProject: slug, hub: hub) {
                        factor = MemoryRetrievalOptions.contextProjectPreference
                    } else if record.isHub || (record.scopeValue.prefix == .project && record.scopeValue.slug != nil) {
                        factor = MemoryRetrievalOptions.contextOtherProjectPenalty
                    } else {
                        return item
                    }
                    return item.rescored(item.score * factor)
                }
                .sorted { $0.score > $1.score }
            }
            addSection("Relevant to the task", ranked, share: 1)
        }

        recordHits(sections.flatMap(\.items).map(\.id))
        return MemoryContextResult(project: hub?.basename, sections: sections, omitted: omitted, notice: nil)
    }

    /// A note of the project whose hub is `hub` (slug `slug`): the hub
    /// itself, a note scoped to it, or one linking it in `entities`.
    static func belongs(_ record: MemoryNoteRecord, toProject slug: String, hub: MemoryNoteRecord) -> Bool {
        let key = MemoryMarkdown.linkKey(slug)
        return record.path == hub.path || record.scopeValue.slug.map(MemoryMarkdown.linkKey) == key
            || record.entityKeys.contains(key)
    }

    /// The hub's context item within `maxChars`: the whole state block when
    /// it fits, otherwise the block cut at a line boundary with a pointer to
    /// the hub. Only a budget too small for the item's header leaves it out.
    func fittedHubItem(_ hub: MemoryNoteRecord, maxChars: Int) -> MemorySearchItem {
        let chunk = hubChunk(hub)
        let whole = item(record: hub, chunk: chunk, score: 1)
        guard MemoryFormatting.text(whole).count + 2 > maxChars else { return whole }
        let pointer = continuation(hub)
        let overhead = MemoryFormatting.text(item(record: hub, chunk: MemoryChunk(ordinal: chunk.ordinal, heading: chunk.heading, text: ""), score: 1)).count + 2
        let room = maxChars - overhead - pointer.count
        var kept: [String] = []
        var used = 0
        for line in chunk.text.components(separatedBy: "\n") {
            let cost = line.count + (kept.isEmpty ? 0 : 1)
            guard used + cost <= room || kept.isEmpty else { break }
            kept.append(line)
            used += cost
        }
        if used > room, let first = kept.first {
            kept = [String(first.prefix(max(0, room - 1))) + "…"]
        }
        while let last = kept.last, last.trimmingCharacters(in: .whitespaces).isEmpty { kept.removeLast() }
        let text = kept.joined(separator: "\n") + pointer
        return item(record: hub, chunk: MemoryChunk(ordinal: chunk.ordinal, heading: chunk.heading, text: text), score: 1)
    }

    // MARK: memory.read

    public static let defaultReadMaxChars = 12_000

    public func read(handle: String, section: String?, maxChars: Int = defaultReadMaxChars) -> MemoryReadResult? {
        guard let record = record(handle: handle),
              let text = try? files.read(record.path)
        else { return nil }
        let document = MemoryNoteDocument(text: text)
        let body = document.body
        // What memory.forget recorded about an archived note (§ 8).
        let archivedReason = document.string(MemoryEngine.archivedReasonKey).flatMap { $0.isEmpty ? nil : $0 }
        let mergedInto = document.string(MemoryEngine.mergedIntoKey).flatMap { $0.isEmpty ? nil : $0 }
        var content = body.trimmingCharacters(in: .whitespacesAndNewlines)
        var sectionName: String?
        if let section, !section.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let found = MemoryMarkdown.section(named: section, in: body) else {
                let headings = MemoryMarkdown.headings(in: body).map(\.text)
                return MemoryReadResult(
                    id: record.handle, title: record.title, path: record.path, kind: record.kind,
                    scope: record.scope, status: record.status,
                    trust: MemoryFormatting.trust(for: record, clock: clock).tag,
                    link: link(record.path), section: section,
                    text: "No section named '\(section)'. Sections: " + (headings.isEmpty ? "none" : headings.joined(separator: ", ")),
                    truncated: false, totalCharacters: 0, supersededBy: record.supersededBy,
                    archivedReason: archivedReason, mergedInto: mergedInto
                )
            }
            content = found
            sectionName = section
        }
        let total = content.count
        var truncated = false
        if total > maxChars {
            truncated = true
            var cut = String(content.prefix(maxChars))
            if let newline = cut.lastIndex(of: "\n"), cut.distance(from: cut.startIndex, to: newline) > maxChars / 2 {
                cut = String(cut[..<newline])
            }
            content = cut
        }
        recordHits([record.handle])
        return MemoryReadResult(
            id: record.handle, title: record.title, path: record.path, kind: record.kind,
            scope: record.scope, status: record.status,
            trust: MemoryFormatting.trust(for: record, clock: clock).tag,
            link: link(record.path), section: sectionName, text: content,
            truncated: truncated, totalCharacters: total, supersededBy: record.supersededBy,
            archivedReason: archivedReason, mergedInto: mergedInto
        )
    }
}
