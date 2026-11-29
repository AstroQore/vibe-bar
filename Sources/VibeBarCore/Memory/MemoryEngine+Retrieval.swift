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
        task: String? = nil
    ) {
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
        func passes(_ record: MemoryNoteRecord) -> Bool {
            guard classes.contains(record.folderClass), record.statusValue != .archived else { return false }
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

        // 1. Lexical.
        var hits: [MemoryChunkHit] = []
        if !MemoryIndexDatabase.ftsTerms(request.query).isEmpty {
            hits = index.lexical(query: request.query, classes: classes, limit: wanted)
        }
        if hits.isEmpty {
            hits = titleAndTagMatches(request.query, classes: classes, limit: wanted)
        }

        struct Candidate {
            var record: MemoryNoteRecord
            var chunk: MemoryChunk
            var score: Double
            var flags: [String]
        }
        var candidates: [Candidate] = []
        var perNote: [String: Int] = [:]
        for hit in hits {
            guard let record = record(hit.path), passes(record) else { continue }
            let used = perNote[hit.path, default: 0]
            guard used < MemoryRetrievalOptions.chunksPerNote else { continue }
            perNote[hit.path] = used + 1
            let position = Double(candidates.count)
            candidates.append(Candidate(
                record: record,
                chunk: MemoryChunk(ordinal: hit.ordinal, heading: hit.heading, text: hit.text),
                score: 1 / (MemoryRetrievalOptions.rrfK + position),
                flags: []
            ))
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
    func titleAndTagMatches(_ query: String, classes: Set<MemoryFolderClass>, limit: Int) -> [MemoryChunkHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        var hits: [MemoryChunkHit] = []
        for record in records() where classes.contains(record.folderClass) {
            let exactTag = record.tags.contains { $0.lowercased() == needle }
            let inTitle = record.title.lowercased().contains(needle) || record.basename.lowercased().contains(needle)
            let inTag = record.tags.contains { $0.lowercased().contains(needle) }
            guard exactTag || inTitle || inTag else { continue }
            let chunk = index.chunks(path: record.path).first ?? MemoryChunk(ordinal: 0, heading: "", text: record.title)
            let rank = exactTag ? 0.0 : (record.title.lowercased() == needle ? 0.5 : 1.0)
            hits.append(MemoryChunkHit(path: record.path, ordinal: chunk.ordinal, heading: chunk.heading, text: chunk.text, rank: rank))
            if hits.count >= limit * 4 { break }
        }
        return hits.sorted { ($0.rank, $0.path) < ($1.rank, $1.path) }.prefix(limit).map { $0 }
    }

    /// A hub's state block when it has one, otherwise its first chunk.
    func hubChunk(_ hub: MemoryNoteRecord) -> MemoryChunk {
        let chunks = index.chunks(path: hub.path)
        if let block = chunks.first(where: { $0.text.contains(MemoryMarkdown.managedBlockBegin) }) {
            let inner = MemoryMarkdown.managedBlock(in: block.text) ?? block.text
            return MemoryChunk(ordinal: block.ordinal, heading: "state", text: inner)
        }
        return chunks.first ?? MemoryChunk(ordinal: 0, heading: "", text: hub.title)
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
    /// A hub in a segregated domain counts; a cold one does not.
    public func projectHub(forWorkingDirectory cwd: String) -> MemoryNoteRecord? {
        for slug in MemoryVaultPaths.candidateSlugs(forWorkingDirectory: cwd) {
            if let hub = index.records(basenameKey: slug).first(where: {
                $0.isHub && ($0.folderClass == .normal || $0.folderClass == .segregated)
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
        if let userHub = all.first(where: { $0.path == "user/preferences.md" }) {
            preferences.append(item(record: userHub, chunk: hubChunk(userHub), score: 1))
        }
        preferences += all
            .filter {
                $0.kind == MemoryNoteKind.preference.rawValue && $0.statusValue == .active
                    && ($0.domain == nil ? $0.scope == MemoryScope.global.raw : $0.domain == projectDomain)
            }
            .sorted { ($0.pinned ? 0 : 1, $1.updated ?? "") < ($1.pinned ? 0 : 1, $0.updated ?? "") }
            .prefix(6)
            .map { item(record: $0, chunk: firstChunk($0), score: 1) }
        addSection("Preferences", preferences, share: 0.35)

        // The project hub's state block.
        if let hub {
            addSection("Project", [item(record: hub, chunk: hubChunk(hub), score: 1)], share: 0.25)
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
            var ranked = await rankedCandidates(MemorySearchRequest(query: task, limit: 12, maxChars: maxChars, task: task))
            let domains = Dictionary(all.map { ($0.path, $0.domain) }, uniquingKeysWith: { first, _ in first })
            ranked = ranked.enumerated().compactMap { position, item -> MemorySearchItem? in
                guard let domain = domains[item.path] ?? nil else { return item }
                if domain == projectDomain { return item }
                return position < MemoryRetrievalOptions.contextDomainTopRanks ? item : nil
            }
            if let projectDomain {
                ranked = ranked.map { item in
                    guard (domains[item.path] ?? nil) == projectDomain else { return item }
                    return MemorySearchItem(
                        id: item.id, title: item.title, path: item.path, kind: item.kind, scope: item.scope,
                        status: item.status, heading: item.heading, text: item.text, trust: item.trust,
                        link: item.link, flags: item.flags, score: item.score * MemoryRetrievalOptions.contextDomainPreference
                    )
                }
                .sorted { $0.score > $1.score }
            }
            addSection("Relevant to the task", ranked, share: 1)
        }

        recordHits(sections.flatMap(\.items).map(\.id))
        return MemoryContextResult(project: hub?.basename, sections: sections, omitted: omitted, notice: nil)
    }

    // MARK: memory.read

    public static let defaultReadMaxChars = 12_000

    public func read(handle: String, section: String?, maxChars: Int = defaultReadMaxChars) -> MemoryReadResult? {
        guard let record = record(handle: handle),
              let text = try? files.read(record.path)
        else { return nil }
        let body = MemoryNoteDocument(text: text).body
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
                    truncated: false, totalCharacters: 0, supersededBy: record.supersededBy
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
            truncated: truncated, totalCharacters: total, supersededBy: record.supersededBy
        )
    }
}
