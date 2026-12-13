import Foundation

public struct MemorySearchRequest: Sendable, Equatable {
    public var query: String
    /// `global`, `project:<slug>`, …, a segregated domain (`company`) to keep
    /// only it, or `-company` to leave it out.
    public var scope: String?
    public var kind: MemoryNoteKind?
    public var project: String?
    public var includeCold: Bool
    /// Without `includeCold`: top up a thin answer with archive (cold)
    /// notes that pass the relevance floor (§ 6). The MCP tool turns it off
    /// when the caller passed `includeCold` at all.
    public var coldFallback: Bool
    /// Leave segregated domains out unless `scope` names one (§ 7). The
    /// `memory.search` tool sets it: domain content is read only by a call
    /// that asks for that domain. The Workbench, the user's own view, does not.
    public var onlyNamedDomains: Bool
    /// With `onlyNamedDomains`: the one domain admitted besides one `scope`
    /// names (`memory.context` passes the cwd project's domain).
    public var allowedDomain: String?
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
        includeSuperseded: Bool = false,
        coldFallback: Bool = true,
        onlyNamedDomains: Bool = false,
        allowedDomain: String? = nil
    ) {
        self.allowedDomain = allowedDomain
        self.coldFallback = coldFallback
        self.onlyNamedDomains = onlyNamedDomains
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
    /// Reciprocal-rank constant (the title/tag fallback's synthetic scores).
    static let rrfK = 60.0
    /// One item per note: its best chunk, with the second best appended
    /// when both together stay under this many characters.
    static let combinedChunkCharacters = 1_600
    static let pinnedBoost = 2.0
    static let candidatePenalty = 0.5
    static let stalePenalty = 0.7
    static let supersededPenalty = 0.3
    /// Score multiplier for the cwd's own domain in `memory.context`.
    static let contextDomainPreference = 1.5
    /// `memory.context` with a cwd project: a note of that project (its
    /// scope, an `entities` link to its hub, or the hub itself) is lifted.
    /// Every other note keeps its score: the vault is one memory, and what
    /// another project recorded (a tool, a service, a decision) is as
    /// readable here as a `global` note, only ranked after the cwd's own.
    static let contextProjectPreference = 2.0

    // MARK: Query terms and coverage (§ 6)

    /// At most this many terms are searched: those no note contains are
    /// dropped, then whole words before pieces, the rarest first.
    /// The alternatives of a three-Han segment share its slot.
    static let maxTerms = 16
    /// A term found in more than this share of the corpus is common: it
    /// still scores (with its low idf), but it cannot make a note relevant.
    static let commonTermShare = 0.15
    /// Under this many notes document frequencies say nothing, so every
    /// matched term counts as informative.
    static let commonTermMinimumCorpus = 20
    /// Where a term matched: the note's names (title, tags, aliases, entity
    /// links, a hub's slug), a heading, or the body.
    static let titleWeight = 3.0
    static let fallbackWeight = 0.6
    static let headingWeight = 2.0
    static let bodyWeight = 1.0
    /// Notes whose coverage is measured exactly per request: the best by a
    /// cheap estimate, `max(limit × 5, this)`.
    static let minimumCoverageCandidates = 40
    /// A common term's candidates, read only when no informative term
    /// reaches an eligible note, stop at this many notes (after the
    /// request's filters).
    static let commonTermCandidates = 400

    // MARK: Relevance floor

    /// Share of the query's (idf-weighted) concepts a note must cover to be
    /// relevant to a task.
    static let minimumCoverage = 0.2
    /// The same share when only one informative concept matched (in the
    /// note's names): a third of the query.
    static let minimumSingleConceptCoverage = 0.34
    /// …and its score must reach this fraction of the best relevant note's.
    static let relativeScoreFloor = 0.35
    /// A note whose informative matches are all in its body (none in its
    /// names or headings) must match more than this share of the concepts
    /// the task names (`MemoryTermStatistics.queryWords`: common words and
    /// words no note holds included, so a long note naming a city and an
    /// office in passing is not about a four-concept task about a chat
    /// group), and never fewer than the term test asks for. Its matched
    /// concepts count common terms too; at least one must be informative.
    static let bodyOnlyMinimumConceptShare = 0.5
    /// A note with more chunks than this (a harness memory dump, a long
    /// log) is measured by its best single chunk plus its names, not by
    /// the whole body: matches scattered across unrelated sections of a
    /// dump-like note would otherwise cover almost any query.
    static let proximityChunkThreshold = 12
    /// `memory.context`'s relative floor: lower, since its own-project
    /// boost (×2) would otherwise push shared hubs under 0.35. A hub that
    /// passes the term test through its names is never cut by it.
    static let contextRelativeScoreFloor = 0.25
    /// `memory.context`'s "Relevant to the task" section holds at most this
    /// many items.
    static let contextTaskItems = 6
    /// A task item longer than its share of the section is cut to an excerpt
    /// (never under this many characters) with a pointer to the note, so one
    /// long chunk cannot crowd every other relevant note out.
    static let contextMinimumExcerpt = 360
    /// `memory.context` measures this many notes exactly per corpus (search
    /// measures `max(limit × 8, 48)`): its section holds at most 6.
    static let contextMeasuredNotes = 40
    static let contextWorkstreamItems = 6

    // MARK: Cold fallback

    /// `memory.search` without `includeCold`: at most this many archive
    /// items, and only when fewer than `coldSearchBelow` (or `limit`, if
    /// smaller) warm notes pass the relevance floor.
    static let coldSearchItems = 3
    static let coldSearchBelow = 3
    /// `memory.context`: at most this many archive items, and only when the
    /// warm task section has fewer than `coldContextBelow` items.
    static let coldContextItems = 2
    static let coldContextBelow = 3
}

/// How well one note covers the query's terms (§ 6).
struct MemoryTermCoverage: Sendable, Equatable {
    /// Σ over concepts of the mean, over the concept's terms, of
    /// idf × field weight for each matched term.
    var score = 0.0
    /// Σ over concepts of the mean idf of the matched terms, over the same
    /// sum with every term matched: the share of the query the note covers.
    var fraction = 0.0
    var matchedTerms: Set<String> = []
    /// Concepts matched by at least one informative (not common) term.
    var informativeConcepts = 0
    /// An informative term matched in the note's names.
    var strongInformative = false
    /// An informative term matched in the note's names or a heading; when
    /// false every informative match is in the body.
    var anchoredInformative = false
    /// Concepts (in words) matched by any term, common ones included.
    var matchedConcepts = 0
    /// The concepts (in words) the query names (`MemoryTermStatistics.queryWords`).
    var queryConcepts = 0
    /// For a note measured by its best chunk (`proximityChunkThreshold`):
    /// that chunk's ordinal, shown as the note's excerpt.
    var chunkOrdinal: Int?

    /// What a body-only note must match: more than
    /// `bodyOnlyMinimumConceptShare` of the query's concepts, and at least
    /// `requiredConcepts`.
    var bodyOnlyRequiredConcepts: Int {
        let share = Int((Double(queryConcepts) * MemoryRetrievalOptions.bodyOnlyMinimumConceptShare).rounded(.down)) + 1
        return max(requiredConcepts, min(share, queryConcepts))
    }
    /// How many informative concepts the term test asks for: two, or one
    /// when the query has only one concept any note contains.
    var requiredConcepts = 2
    /// The matched terms as the answer names them.
    var matched: [String] = []

    var namePhrase: String?
    var hasInformativeOutsideNames = false

    var anyInformative: Bool { informativeConcepts > 0 || namePhrase != nil }

    /// The relevance floor's term test (§ 6): two informative concepts (one
    /// when the query has only one) covering a fifth of the query, or one
    /// informative concept in the note's names covering a third. A note
    /// whose informative matches are all in its body must also match more
    /// than half the concepts the query names (`bodyOnlyRequiredConcepts`).
    var isRelevant: Bool {
        if namePhrase != nil { return true }
        guard informativeConcepts >= 1 else { return false }
        if !anchoredInformative, matchedConcepts < bodyOnlyRequiredConcepts { return false }
        if informativeConcepts >= requiredConcepts { return fraction >= MemoryRetrievalOptions.minimumCoverage }
        // One concept, matched in the note's names, must carry a larger
        // share of the query on its own.
        return strongInformative && fraction >= MemoryRetrievalOptions.minimumSingleConceptCoverage
    }
}

/// The kept terms of one query against one corpus.
struct MemoryTermStatistics: Sendable {
    let analysis: MemoryQueryAnalysis
    let terms: [MemoryQueryTerm]
    let idf: [String: Double]
    let common: Set<String>
    let commonTermCap: Int?
    let corpusClasses: Set<MemoryFolderClass>
    let corpusStatuses: Set<MemoryNoteStatus>
    /// Notes containing each term, and those containing it in their names.
    let notes: [String: Set<String>]
    let titleNotes: [String: Set<String>]
    /// The kept terms of each concept.
    let conceptTerms: [Int: [MemoryQueryTerm]]
    /// Σ over concepts of the mean idf of their kept terms.
    let totalWeight: Double
    /// Concepts (counted in words, as `MemoryTermCoverage` does) with at
    /// least one informative kept term.
    var informativeConcepts: Int {
        conceptTerms.reduce(0) { sum, entry in
            entry.value.contains { !$0.isFallbackTail && !common.contains($0.text) }
                ? sum + max(1, Int(analysis.size(ofConcept: entry.key).rounded(.down))) : sum
        }
    }

    /// The concepts the query names, in words: those with a kept term and
    /// those no note contains (a word the task names that no note holds is
    /// still part of what it asks), not those whose terms the `maxTerms` cap
    /// cut.
    var queryWords = 0

    var isEmpty: Bool { terms.isEmpty }
    /// The searched terms, pieces merged back, for notices.
    var shown: [String] { MemoryQueryAnalyzer.display(matched: Set(terms.map(\.text)), analysis: analysis) }
}

/// A ranked answer before the budget, with what each note matched.
struct MemoryRanking: Sendable {
    var items: [MemorySearchItem]
    var coverage: [String: MemoryTermCoverage]
    var statistics: MemoryTermStatistics
    /// The records the ranking decoded, by path, so callers need not again.
    var records: [String: MemoryNoteRecord] = [:]
    var consultedCold = false

    func isRelevant(_ item: MemorySearchItem) -> Bool { coverage[item.path]?.isRelevant ?? false }
}

extension MemoryEngine {
    // MARK: Records

    func records() -> [MemoryNoteRecord] { index.allRecords() }

    // MARK: memory.search

    public func search(_ request: MemorySearchRequest) async -> MemorySearchResult {
        let (ranking, _) = await searchRanking(request)
        let ranked = ranking.items
        let budgeted = budget(ranked, limit: request.limit, maxChars: request.maxChars, numbered: true)
        recordHits(budgeted.items.map(\.id))
        var notice: String?
        if budgeted.items.isEmpty, ranked.isEmpty {
            let terms = ranking.statistics.analysis.concepts
            if request.query.trimmingCharacters(in: .whitespaces).count < 2 {
                notice = "No memory matched. A one-character query only matches titles and tags."
            } else if terms.isEmpty {
                notice = "No memory matched: the query has no searchable words (stopwords and fillers are ignored)."
            } else {
                notice = "No memory matched (searched: \(terms.joined(separator: ", ")))."
            }
        }
        return MemorySearchResult(items: budgeted.items, omitted: budgeted.omitted, notice: notice)
    }

    func searchRanking(
        _ request: MemorySearchRequest, legacyNameFallback: Bool = true, allowModels: Bool = true, activeOnly: Bool = false
    ) async -> (ranking: MemoryRanking, relevant: [MemorySearchItem]) {
        let warm = await rankedRetrieval(
            request, legacyNameFallback: legacyNameFallback, allowModels: allowModels, activeOnly: activeOnly
        )
        var ranking = warm
        ranking.consultedCold = request.includeCold
        var relevant = Self.floored(warm, limit: warm.items.count)
        // Cold fallback uses the archive's own score floor. Its scores use a
        // different corpus; the merge sets order and keeps both floors intact.
        if !request.includeCold, request.coldFallback {
            let relevantWarm = warm.items.filter { warm.isRelevant($0) }
            let relevantNotes = Set(relevantWarm.map(\.path))
            if relevantNotes.count < min(max(1, request.limit), MemoryRetrievalOptions.coldSearchBelow) {
                ranking.consultedCold = true
                let cold = Self.withoutCopies(await rankedRetrieval(
                    request, classes: [.cold], legacyNameFallback: legacyNameFallback, allowModels: allowModels, activeOnly: activeOnly
                ), of: warm)
                let coldItems = Self.floored(cold, limit: MemoryRetrievalOptions.coldSearchItems)
                if !coldItems.isEmpty {
                    let eligiblePaths = Set((relevant + coldItems).map(\.path))
                    // Keep Workbench's broader ranking and its existing
                    // merge order. The MCP list selects the admissible paths.
                    let weakWarm = warm.items.filter { !warm.isRelevant($0) }
                    ranking.items = (relevantWarm.map { ($0, 0) } + coldItems.map { ($0, 1) })
                        .sorted { ($0.0.score, -$0.1) > ($1.0.score, -$1.1) }
                        .map(\.0) + weakWarm
                    ranking.coverage.merge(cold.coverage) { warm, _ in warm }
                    relevant = ranking.items.filter { eligiblePaths.contains($0.path) }
                }
            }
        }
        return (ranking, relevant)
    }

    /// The relevant items of a ranking, best first, at most `limit` notes:
    /// the term test, and a score of at least `relative` of the best
    /// relevant item's — unless `keepTitledHubs` and the item is a hub that
    /// passed the term test through its names.
    static func floored(
        _ ranking: MemoryRanking, limit: Int,
        relative: Double = MemoryRetrievalOptions.relativeScoreFloor, keepTitledHubs: Bool = false
    ) -> [MemorySearchItem] {
        let relevant = ranking.items.filter { ranking.isRelevant($0) }
        guard let top = relevant.map(\.score).max(), top > 0 else { return [] }
        var notes = Set<String>()
        var kept: [MemorySearchItem] = []
        for item in relevant {
            let titledHub = keepTitledHubs && item.flags.contains("hub") && (ranking.coverage[item.path]?.strongInformative ?? false)
            guard item.score >= top * relative || titledHub || ranking.coverage[item.path]?.namePhrase != nil else { continue }
            if !notes.contains(item.path) {
                guard notes.count < limit else { continue }
                notes.insert(item.path)
            }
            kept.append(item)
        }
        return kept
    }

    /// A cold ranking without the older copies of warm notes: a cold note
    /// whose normalised title or basename equals that of a warm note the
    /// query matched adds nothing the warm one does not say better.
    static func withoutCopies(_ cold: MemoryRanking, of warm: MemoryRanking) -> MemoryRanking {
        var titles = Set<String>()
        var basenames = Set<String>()
        for path in Set(warm.coverage.keys).union(warm.items.map(\.path)) {
            guard let record = warm.records[path] else { continue }
            titles.insert(MemoryRuleJudge.normalise(record.title))
            basenames.insert(record.basename.lowercased())
        }
        var filtered = cold
        filtered.items = cold.items.filter { item in
            guard let record = cold.records[item.path] else { return true }
            return !titles.contains(MemoryRuleJudge.normalise(record.title)) && !basenames.contains(record.basename.lowercased())
        }
        return filtered
    }

    /// Lexical → semantic → graph → judge → ranking (§ 6), before the budget.
    func rankedCandidates(_ request: MemorySearchRequest) async -> [MemorySearchItem] {
        await rankedRetrieval(request).items
    }

    /// The query's kept terms with their document frequencies in the corpus
    /// of `classes` and `statuses` (§ 6). Measured per query from the FTS
    /// tables: exact for the index as it is, no table to keep in step.
    func termStatistics(
        _ analysis: MemoryQueryAnalysis,
        classes: Set<MemoryFolderClass>,
        statuses: Set<MemoryNoteStatus>
    ) -> MemoryTermStatistics {
        let corpus = max(1, index.noteCount(classes: classes, statuses: statuses))
        // Counting stops just past the common threshold.
        let cap = corpus >= MemoryRetrievalOptions.commonTermMinimumCorpus
            ? Int(Double(corpus) * MemoryRetrievalOptions.commonTermShare) + 1 : nil
        var found: [(term: MemoryQueryTerm, all: Set<String>, title: Set<String>)] = []
        var saturated = Set<String>()
        func collect(_ term: MemoryQueryTerm) {
            let matched = index.notesMatching(term: term, classes: classes, statuses: statuses, kind: nil, cap: cap)
            if matched.common { saturated.insert(term.text) }
            if !matched.all.isEmpty || matched.common { found.append((term, matched.all, matched.inTitle)) }
        }
        // A hit elsewhere in the corpus cannot suppress a bigram match here.
        // Reserve original terms first so a bigram gives credit only once.
        var claimed = Set(analysis.terms.map(\.text))
        for term in analysis.terms {
            collect(term)
            for piece in term.fallbackBigrams where claimed.insert(piece.text).inserted { collect(piece) }
        }
        // Whole words before pieces, then the rarest; the query's order
        // breaks ties and is kept for the answer.
        let foundConcepts = Set(found.map(\.term.concept))
        let ordered = found.enumerated().sorted {
            // A saturated term's count stopped early: it is the commonest,
            // never the rarest.
            ($0.element.term.isPiece ? 1 : 0,
             saturated.contains($0.element.term.text) ? Int.max : $0.element.all.count, $0.offset)
                < ($1.element.term.isPiece ? 1 : 0,
                   saturated.contains($1.element.term.text) ? Int.max : $1.element.all.count, $1.offset)
        }
        var keptTexts = Set<String>()
        var keptThreeHanConcepts = Set<Int>()
        for entry in ordered {
            let term = entry.element.term
            if term.isFallback || term.isThreeHanWhole {
                guard keptThreeHanConcepts.insert(term.concept).inserted else { continue }
            }
            keptTexts.insert(term.text)
            if keptTexts.count == MemoryRetrievalOptions.maxTerms { break }
        }
        // The alternatives use their concept's slot, so the term budget
        // cannot split a selected whole from its fallback pieces.
        found = found.filter {
            keptTexts.contains($0.term.text) || ($0.term.isFallback && keptThreeHanConcepts.contains($0.term.concept))
        }
        var idf: [String: Double] = [:]
        var notes: [String: Set<String>] = [:]
        var titleNotes: [String: Set<String>] = [:]
        var conceptTerms: [Int: [MemoryQueryTerm]] = [:]
        for entry in found {
            // A saturated term (its count stopped at the cap, or a compound's
            // verification bound) counts as at least the cap.
            let isSaturated = saturated.contains(entry.term.text)
            let df = Double(max(1, isSaturated ? max(entry.all.count, cap ?? 1) : entry.all.count))
            idf[entry.term.text] = log(1 + Double(corpus) / df)
            notes[entry.term.text] = entry.all
            titleNotes[entry.term.text] = entry.title
            conceptTerms[entry.term.concept, default: []].append(entry.term)
        }
        let totalWeight = conceptTerms.reduce(0.0) { sum, entry in
            let terms = entry.value.filter { !$0.isFallbackTail }
            guard !terms.isEmpty else { return sum }
            let weight = if let whole = terms.first(where: \.isThreeHanWhole) {
                idf[whole.text] ?? 0
            } else {
                terms.reduce(0.0) { $0 + (idf[$1.text] ?? 0) } / Double(terms.count)
            }
            return sum + weight * analysis.size(ofConcept: entry.key)
        }
        let displayed = MemoryQueryAnalysis(
            terms: analysis.terms + found.map(\.term).filter(\.isFallback),
            concepts: analysis.concepts, conceptSizes: analysis.conceptSizes
        )
        var statistics = MemoryTermStatistics(
            analysis: displayed, terms: found.map(\.term), idf: idf, common: saturated,
            commonTermCap: cap, corpusClasses: classes, corpusStatuses: statuses, notes: notes,
            titleNotes: titleNotes, conceptTerms: conceptTerms, totalWeight: totalWeight
        )
        let absentConcepts = Set(analysis.terms.map(\.concept)).subtracting(foundConcepts)
        statistics.queryWords = Set(conceptTerms.keys).union(absentConcepts).reduce(0) {
            $0 + max(1, Int(analysis.size(ofConcept: $1).rounded(.down)))
        }
        return statistics
    }

    /// A path in a `hubs` folder: an entry point, measured ahead of notes of
    /// the same estimate so a shared hub is not crowded out of the measured
    /// set by many small notes (the estimate only orders measuring).
    static func looksLikeHub(_ path: String) -> Bool {
        path.hasPrefix("hubs/") || path.contains("/hubs/")
    }

    /// The names a note is found by with title weight (as the index's title
    /// column holds them), lower-cased.
    static func searchNames(_ record: MemoryNoteRecord) -> String {
        ([record.title] + record.tags + record.aliases + record.entityKeys + (record.isHub ? [record.basename] : []))
            .joined(separator: "\n").lowercased()
    }

    func namePhraseMatches(
        _ phrases: [MemoryNamePhrase], statistics: MemoryTermStatistics, filter: MemoryCandidateFilter,
        hubsOnly: Bool = false
    ) -> [String: String] {
        let paths = index.namePhrasePaths(phrases, filter: filter, hubsOnly: hubsOnly)
        guard !paths.isEmpty else { return [:] }
        var checked: [MemoryQueryTerm: Bool] = [:]
        func isCommon(_ phrase: MemoryNamePhrase) -> Bool {
            guard let cap = statistics.commonTermCap else { return false }
            let analysis = MemoryQueryAnalyzer.analyze(phrase.original)
            guard analysis.concepts.count == 1, let concept = analysis.concepts.first,
                  MemoryQueryAnalyzer.compactName(concept) == phrase.text else { return false }
            if statistics.common.contains(concept) { return true }
            if statistics.idf[concept] != nil { return false }
            let term = MemoryQueryTerm(
                text: concept, concept: 0, position: 0, isCJK: concept.allSatisfy(MemoryQueryAnalyzer.isCJK),
                isPiece: false
            )
            if let cached = checked[term] { return cached }
            let common = index.notesMatching(
                term: term, classes: statistics.corpusClasses, statuses: statistics.corpusStatuses,
                kind: nil, cap: cap
            ).common
            checked[term] = common
            return common
        }
        return index.phraseNames(paths: paths).compactMapValues {
            MemoryQueryAnalyzer.matchedNamePhrase(
                in: $0, phrases: phrases, wholeNamesOnly: hubsOnly, isCommon: isCommon
            )
        }
    }

    /// The last part of a chunk's heading breadcrumb (`A › B › C` → `C`).
    static func leafHeading(_ heading: String) -> String {
        heading.components(separatedBy: " › ").last ?? heading
    }

    /// Exact coverage of one note (§ 6), from its record and chunks. A note
    /// of more than `proximityChunkThreshold` chunks is measured by its best
    /// single chunk (with its names), so terms must occur near each other.
    func coverage(of record: MemoryNoteRecord, chunks: [MemoryChunk], statistics: MemoryTermStatistics) -> MemoryTermCoverage {
        guard !statistics.isEmpty else { return MemoryTermCoverage() }
        // Joined spans only serve CJK terms; a Latin-only query skips them.
        let join = statistics.terms.contains(where: \.isCJK)
        let names = Self.matchBytes(Self.searchNames(record), joinCJK: join)
        if chunks.count > MemoryRetrievalOptions.proximityChunkThreshold {
            var best: MemoryTermCoverage?
            for chunk in chunks {
                var measured = Self.coverage(
                    fields: MatchFields(
                        // The chunk's own heading, not its breadcrumb: a parent
                        // heading would anchor every child section of a dump.
                        names: names, headings: Self.matchBytes(Self.leafHeading(chunk.heading).lowercased(), joinCJK: join),
                        body: Self.matchBytes(chunk.text.lowercased(), joinCJK: join)
                    ),
                    statistics: statistics
                )
                measured.chunkOrdinal = chunk.ordinal
                guard let current = best else { best = measured; continue }
                // A chunk that passes the relevance floor wins over one that
                // matches more terms but fails it (body-only, say).
                if (measured.isRelevant ? 1 : 0, measured.informativeConcepts, measured.fraction, measured.score)
                    > (current.isRelevant ? 1 : 0, current.informativeConcepts, current.fraction, current.score) {
                    best = measured
                }
            }
            return best ?? MemoryTermCoverage()
        }
        let fields = MatchFields(
            names: names,
            headings: Self.matchBytes(chunks.map(\.heading).joined(separator: "\n").lowercased(), joinCJK: join),
            body: Self.matchBytes(chunks.map(\.text).joined(separator: "\n").lowercased(), joinCJK: join)
        )
        return Self.coverage(fields: fields, statistics: statistics)
    }

    /// Coverage of one set of match fields (a whole note, or one chunk of a
    /// large note with the note's names).
    static func coverage(fields: MatchFields, statistics: MemoryTermStatistics) -> MemoryTermCoverage {
        var score = 0.0
        var covered = 0.0
        var informativeConcepts = 0
        var namedConcepts = 0
        var commonInNames = false
        var matchedConcepts = 0
        var strong = false
        var anchored = false
        var matchedTerms = Set<String>()
        for concept in statistics.conceptTerms.keys.sorted() {
            let part = Self.conceptCoverage(
                (statistics.conceptTerms[concept] ?? []).filter { !$0.isFallbackTail },
                fields: fields, statistics: statistics,
                size: statistics.analysis.size(ofConcept: concept)
            )
            score += part.score
            covered += part.covered
            informativeConcepts += part.words
            namedConcepts += part.namedWords
            commonInNames = commonInNames || part.namedWords > part.words
            matchedConcepts += part.allWords
            strong = strong || part.strong
            anchored = anchored || part.anchored
            matchedTerms.formUnion(part.matched)
        }
        var result = MemoryTermCoverage()
        result.requiredConcepts = min(2, statistics.informativeConcepts)
        result.queryConcepts = statistics.queryWords
        result.matchedConcepts = matchedConcepts
        result.score = score
        // A common term in the note's names (`grok` in a vault full of Grok
        // notes, in the title of the Grok note) counts for the term test
        // once an informative term matched: the names say what the note is
        // about, however common the word is elsewhere.
        result.informativeConcepts = informativeConcepts > 0 ? namedConcepts : 0
        result.anchoredInformative = anchored || (informativeConcepts > 0 && commonInNames)
        result.strongInformative = strong
        result.matchedTerms = matchedTerms
        result.fraction = statistics.totalWeight > 0 ? covered / statistics.totalWeight : 0
        result.matched = MemoryQueryAnalyzer.display(matched: matchedTerms, analysis: statistics.analysis)
        result.hasInformativeOutsideNames = statistics.terms.contains {
            matchedTerms.contains($0.text) && !statistics.common.contains($0.text)
                && !MemoryQueryAnalyzer.matches($0, inUTF8: fields.names)
        }
        if result.isRelevant {
            for tail in statistics.terms where tail.isFallbackTail {
                let whole = statistics.conceptTerms[tail.concept]?.first(where: \.isThreeHanWhole)
                guard whole.map({ !matchedTerms.contains($0.text) }) ?? true,
                      let hit = fields.weight(of: tail) else { continue }
                result.score += (statistics.idf[tail.text] ?? 0) * hit.weight * MemoryRetrievalOptions.fallbackWeight
            }
        }
        return result
    }

    /// A lower-cased field as the coverage matcher reads it: its UTF-8 with
    /// its joined CJK spans after it (`MemoryQueryAnalyzer.cjkJoinedSpans`,
    /// as the index stores them), so a CJK term matches across quote marks
    /// and spaces (`家里群` in `「家里」群`) here as it does in the index.
    static func matchBytes(_ text: String, joinCJK: Bool = true) -> [UInt8] {
        let bytes = Array(text.utf8)
        return joinCJK ? MemoryQueryAnalyzer.withCJKJoinedSpans(utf8: bytes) : bytes
    }

    /// A note's lower-cased names, headings and body as UTF-8, each with its
    /// joined CJK spans (`matchBytes`).
    struct MatchFields {
        let names: [UInt8]
        let headings: [UInt8]
        let body: [UInt8]

        /// The field weight of the first field `term` occurs in, and
        /// whether that is the names.
        func weight(of term: MemoryQueryTerm) -> (weight: Double, inNames: Bool)? {
            if MemoryQueryAnalyzer.matches(term, inUTF8: names) { return (MemoryRetrievalOptions.titleWeight, true) }
            if MemoryQueryAnalyzer.matches(term, inUTF8: headings) { return (MemoryRetrievalOptions.headingWeight, false) }
            if MemoryQueryAnalyzer.matches(term, inUTF8: body) { return (MemoryRetrievalOptions.bodyWeight, false) }
            return nil
        }
    }

    /// One concept's share of a note's coverage.
    static func conceptCoverage(
        _ terms: [MemoryQueryTerm], fields: MatchFields, statistics: MemoryTermStatistics, size: Double
    ) -> (score: Double, covered: Double, words: Int, namedWords: Int, allWords: Int, strong: Bool, anchored: Bool, matched: [String]) {
        if let whole = terms.first(where: \.isThreeHanWhole), let lead = terms.first(where: \.isFallback) {
            guard let wholeHit = fields.weight(of: whole) else {
                return conceptCoverage([lead], fields: fields, statistics: statistics, size: size)
            }
            // The whole confirms the concept. Use its specificity once,
            // with the strongest field that contains either form.
            let leadHit = fields.weight(of: lead) ?? wholeHit
            let hit = leadHit.weight > wholeHit.weight ? leadHit : wholeHit
            let idf = statistics.idf[whole.text] ?? 0
            let informative = !statistics.common.contains(whole.text)
            return (idf * hit.weight * size, idf * size, informative ? 1 : 0,
                    informative || hit.inNames ? 1 : 0, 1, informative && hit.inNames,
                    informative && hit.weight > MemoryRetrievalOptions.bodyWeight, [whole.text])
        }
        // A compound Latin word (`serverinfo.csv`, `re-login`) and its parts:
        // the whole word is the specific thing asked for. Found anywhere, it
        // counts like a match in the note's names and covers the concept;
        // its parts alone count half.
        if let whole = terms.first(where: { !$0.isCJK && !$0.isPiece }),
           terms.contains(where: { !$0.isCJK && $0.isPiece }) {
            let plainAll = terms.reduce(0.0) { $0 + (statistics.idf[$1.text] ?? 0) } / Double(terms.count) * size
            if let hit = fields.weight(of: whole) {
                let idf = statistics.idf[whole.text] ?? 0
                let informative = !statistics.common.contains(whole.text)
                // It counts like a name match for the score and the term test,
                // but anchors the note only where it was found.
                return (idf * max(hit.weight, MemoryRetrievalOptions.titleWeight) * size, plainAll,
                        informative ? max(1, Int(size.rounded(.down))) : 0,
                        informative || hit.inNames ? max(1, Int(size.rounded(.down))) : 0, max(1, Int(size.rounded(.down))), informative,
                        informative && hit.weight > MemoryRetrievalOptions.bodyWeight, [whole.text])
            }
            let parts = conceptCoverage(terms.filter { $0.text != whole.text }, fields: fields, statistics: statistics, size: size)
            let share = Double(terms.count - 1) / Double(terms.count)
            return (parts.score * 0.5, parts.covered * share, parts.words, parts.namedWords, parts.allWords, parts.strong, parts.anchored,
                    parts.matched)
        }
        var weighted = 0.0
        var plain = 0.0
        var strong = false
        var anchored = false
        var matched: [String] = []
        // Informative matches, as positions within the concept; and all.
        var positions: [Int] = []
        var namedPositions: [Int] = []
        var allPositions: [Int] = []
        for term in terms {
            guard let hit = fields.weight(of: term) else { continue }
            let idf = statistics.idf[term.text] ?? 0
            matched.append(term.text)
            allPositions.append(term.position)
            let weight = term.isFallback ? MemoryRetrievalOptions.fallbackWeight : 1
            weighted += idf * hit.weight * weight
            plain += idf
            if hit.inNames || !statistics.common.contains(term.text) { namedPositions.append(term.position) }
            if !statistics.common.contains(term.text) {
                positions.append(term.position)
                if hit.inNames { strong = true }
                if hit.weight > MemoryRetrievalOptions.bodyWeight { anchored = true }
            }
        }
        if terms.first?.isFallback == true, matched.count == 1, !anchored {
            // One fragment in prose can refine an otherwise relevant hit.
            // It is too ambiguous to serve as an informative concept alone.
            positions.removeAll()
            namedPositions.removeAll()
        }
        let count = Double(max(1, terms.count))
        return (weighted / count * size, plain / count * size,
                min(nonOverlappingCount(positions), max(1, Int(size.rounded(.down)))),
                min(nonOverlappingCount(namedPositions), max(1, Int(size.rounded(.down)))),
                min(nonOverlappingCount(allPositions), max(1, Int(size.rounded(.down)))), strong, anchored, matched)
    }

    /// Matched bigram positions counted as words: positions that do not
    /// overlap (a bigram at `p` covers `p` and `p + 1`).
    static func nonOverlappingCount(_ positions: [Int]) -> Int {
        var words = 0
        var lastEnd = -1
        for position in positions.sorted() {
            guard position > lastEnd else { continue }
            words += 1
            lastEnd = position + 1
        }
        return words
    }

    /// The chunks to show for a note: those holding the most (idf-weighted)
    /// matched terms, the first one when only its names matched.
    func bestChunks(
        _ chunks: [MemoryChunk], record: MemoryNoteRecord, coverage: MemoryTermCoverage,
        statistics: MemoryTermStatistics, count: Int
    ) -> [MemoryChunk] {
        guard !chunks.isEmpty else { return [MemoryChunk(ordinal: 0, heading: "", text: record.title)] }
        let matched = statistics.terms.filter { coverage.matchedTerms.contains($0.text) }
        let join = matched.contains(where: \.isCJK)
        let scored = chunks.map { chunk -> (MemoryChunk, Double) in
            let text = Self.matchBytes((chunk.heading + "\n" + chunk.text).lowercased(), joinCJK: join)
            let score = matched.reduce(0.0) { sum, term in
                MemoryQueryAnalyzer.matches(term, inUTF8: text) ? sum + (statistics.idf[term.text] ?? 0) : sum
            }
            return (chunk, score)
        }
        // The chunk that qualified a long note leads, so the excerpt shows
        // the section the relevance floor measured.
        let qualified = coverage.chunkOrdinal
        let ordered = scored.sorted {
            ($0.0.ordinal == qualified ? 1 : 0, $0.1, -$0.0.ordinal) > ($1.0.ordinal == qualified ? 1 : 0, $1.1, -$1.0.ordinal)
        }
        guard let first = ordered.first, first.1 > 0 || first.0.ordinal == qualified else { return [chunks[0]] }
        return [first.0] + ordered.dropFirst().filter { $0.1 > 0 }.prefix(max(0, count - 1)).map(\.0)
    }

    /// The whole ranking (§ 6): query analysis, candidate notes by term,
    /// coverage, then semantic, graph, judge and the ranking rules.
    /// `classes` overrides the request's folder classes (the cold fallback).
    func rankedRetrieval(
        _ request: MemorySearchRequest,
        classes override: Set<MemoryFolderClass>? = nil,
        appendSecondChunk: Bool = true,
        measuredNotes: Int? = nil,
        legacyNameFallback: Bool = true,
        allowModels: Bool = true,
        activeOnly: Bool = false
    ) async -> MemoryRanking {
        let classes = override ?? classes(includeCold: request.includeCold)
        let scopeFilter = MemoryScopeFilter.parse(request.scope, domains: vaultConfig.restricted)
        let wanted = measuredNotes
            ?? max(max(request.limit, 1) * 5, MemoryRetrievalOptions.minimumCoverageCandidates)
        var recordCache: [String: MemoryNoteRecord] = [:]
        func record(_ path: String) -> MemoryNoteRecord? {
            if let cached = recordCache[path] { return cached }
            let fetched = index.record(path: path)
            recordCache[path] = fetched
            return fetched
        }
        let projectSlug = request.project.map(MemoryVaultPaths.kebab)
        let statuses: Set<MemoryNoteStatus> = activeOnly ? [.active]
            : Self.searchableStatuses(includeSuperseded: request.includeSuperseded)
        func passes(_ record: MemoryNoteRecord) -> Bool {
            guard classes.contains(record.folderClass), statuses.contains(record.statusValue) else { return false }
            guard scopeFilter.admits(record) else { return false }
            if request.onlyNamedDomains, scopeFilter.onlyDomain == nil, let domain = record.domain,
               domain != request.allowedDomain { return false }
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
        var coverage: [String: MemoryTermCoverage] = [:]
        let statistics = termStatistics(MemoryQueryAnalyzer.analyze(request.query), classes: classes, statuses: statuses)

        let filter = MemoryCandidateFilter(
            classes: classes, statuses: statuses, kind: request.kind?.rawValue,
            onlyDomain: scopeFilter.onlyDomain, excludedDomains: scopeFilter.excludedDomains,
            restrictDomains: request.onlyNamedDomains && scopeFilter.onlyDomain == nil,
            allowedDomain: request.allowedDomain, frontMatterScope: scopeFilter.frontMatterScope,
            projectSlug: projectSlug
        )
        let phraseQueries = MemoryQueryAnalyzer.namePhrases(request.query)
        let phraseQueryLength = max(1, phraseQueries.first?.text.count ?? 0)
        let nameHits = namePhraseMatches(phraseQueries, statistics: statistics, filter: filter)

        // Reserve measurement slots for named hits with no lexical evidence
        // while ensuring at least three quarters remain for lexical recall.
        if !statistics.isEmpty || !nameHits.isEmpty {
            func candidateSets(_ term: MemoryQueryTerm) -> (all: Set<String>, inTitle: Set<String>) {
                let common = statistics.common.contains(term.text)
                if !common, !filter.narrowsBeyondDomains {
                    // Complete (uncapped) corpus sets; domains are a path prefix.
                    let restricted = vaultConfig.restricted
                    return ((statistics.notes[term.text] ?? []).filter { filter.admitsDomain(path: $0, restricted: restricted) },
                            statistics.titleNotes[term.text] ?? [])
                }
                return index.candidateNotes(
                    term: term, filter: filter, limit: common ? MemoryRetrievalOptions.commonTermCandidates : nil
                )
            }
            let leadingTerms = statistics.conceptTerms.compactMapValues {
                $0.first { $0.isFallback && !$0.isFallbackTail }
            }
            var estimate: [String: Double] = [:]
            var leadingFields: [Int: [String: Double]] = [:]
            var wholeFields: [Int: [String: Double]] = [:]
            func add(_ term: MemoryQueryTerm, _ sets: (all: Set<String>, inTitle: Set<String>), only: Set<String>? = nil) {
                let count = term.isFallback || term.isThreeHanWhole ? 1 : (statistics.conceptTerms[term.concept]?.count ?? 1)
                let weight = term.isFallback ? MemoryRetrievalOptions.fallbackWeight : 1
                let share = (statistics.idf[term.text] ?? 0) * weight / Double(count)
                for path in sets.all where only?.contains(path) ?? true {
                    let field = sets.inTitle.contains(path) ? MemoryRetrievalOptions.titleWeight : MemoryRetrievalOptions.bodyWeight
                    estimate[path, default: 0] += share * field * (Self.looksLikeHub(path) ? 2 : 1)
                    if term.isFallback {
                        leadingFields[term.concept, default: [:]][path] = field
                    } else if term.isThreeHanWhole, leadingTerms[term.concept] != nil {
                        wholeFields[term.concept, default: [:]][path] = field
                    }
                }
            }
            let scoringTerms = statistics.terms.filter { !$0.isFallbackTail }
            let informativeTerms = scoringTerms.filter { !statistics.common.contains($0.text) }
            let commonTerms = scoringTerms.filter { statistics.common.contains($0.text) }
            for term in informativeTerms { add(term, candidateSets(term)) }
            let informativePaths = Set(estimate.keys)
            if informativePaths.isEmpty {
                // Only common terms reach eligible notes: they are the pool.
                for term in commonTerms { add(term, candidateSets(term)) }
            } else {
                // Common terms only refine the order of the informative pool.
                for term in commonTerms {
                    var paths = statistics.notes[term.text] ?? []
                    var titles = statistics.titleNotes[term.text] ?? []
                    if term.isFallback, !wholeFields[term.concept, default: [:]].isEmpty {
                        titles = index.candidatePaths(
                            term: term, match: "title : " + term.matchExpression,
                            filter: filter, limit: MemoryRetrievalOptions.commonTermCandidates
                        )
                        paths.formUnion(titles)
                    }
                    add(term, (paths, titles), only: informativePaths)
                }
            }
            for (concept, paths) in wholeFields {
                guard let lead = leadingTerms[concept],
                      let whole = statistics.conceptTerms[concept]?.first(where: \.isThreeHanWhole) else { continue }
                let leading = leadingFields[concept] ?? [:]
                let leadingScore = (statistics.idf[lead.text] ?? 0) * MemoryRetrievalOptions.fallbackWeight
                let wholeScore = statistics.idf[whole.text] ?? 0
                for (path, wholeField) in paths {
                    guard let leadingField = leading[path] else { continue }
                    let upgrade = wholeScore * max(0, leadingField - wholeField)
                    let correction = upgrade - leadingScore * leadingField
                    estimate[path, default: 0] += correction * (Self.looksLikeHub(path) ? 2 : 1)
                }
            }
            let phraseOrder = nameHits.keys.sorted {
                (nameHits[$0]?.count ?? 0, estimate[$0] ?? 0, $1) > (nameHits[$1]?.count ?? 0, estimate[$1] ?? 0, $0)
            }
            let preferredNames = Array(phraseOrder.prefix(wanted / 4))
            let preferredPaths = Set(preferredNames)
            let lexicalOrder = estimate.filter { !preferredPaths.contains($0.key) }
                .sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
            var measured = 0
            for path in preferredNames + lexicalOrder {
                guard measured < wanted else { break }
                guard let found = record(path), passes(found) else { continue }
                let chunks = index.chunks(path: path)
                var measuredCoverage = self.coverage(of: found, chunks: chunks, statistics: statistics)
                if let phrase = nameHits[path] {
                    measuredCoverage.namePhrase = phrase
                    measuredCoverage.strongInformative = true
                    let share = Double(phrase.count) / Double(phraseQueryLength)
                    measuredCoverage.score += max(1, statistics.totalWeight * share) * MemoryRetrievalOptions.titleWeight
                    if measuredCoverage.matched.isEmpty || phrase.allSatisfy(MemoryQueryAnalyzer.isHan) {
                        if !measuredCoverage.matched.contains(phrase) { measuredCoverage.matched.insert(phrase, at: 0) }
                    }
                }
                // A substring hit that is no word start (`dot` in `anecdote`).
                guard !measuredCoverage.matchedTerms.isEmpty || measuredCoverage.namePhrase != nil else { continue }
                measured += 1
                coverage[path] = measuredCoverage
                let shown = bestChunks(
                    chunks, record: found, coverage: measuredCoverage, statistics: statistics, count: appendSecondChunk ? 2 : 1
                )
                var chunk = shown[0]
                if shown.count > 1,
                   chunk.text.count + shown[1].text.count <= MemoryRetrievalOptions.combinedChunkCharacters {
                    chunk = MemoryChunk(ordinal: chunk.ordinal, heading: chunk.heading, text: chunk.text + "\n…\n" + shown[1].text)
                }
                candidates.append(Candidate(record: found, chunk: chunk, score: measuredCoverage.score, flags: []))
            }
            // A note matching only common terms does not rank when another
            // matches an informative one.
            if coverage.values.contains(where: \.anyInformative) {
                candidates.removeAll { !(coverage[$0.record.path]?.anyInformative ?? false) }
            }
            candidates.sort {
                ($0.score, $1.record.path, -$0.chunk.ordinal) > ($1.score, $0.record.path, -$1.chunk.ordinal)
            }
        }
        // The title substring fallback has no coverage of its own. Keep it
        // for existing callers; MCP search only admits ranked lexical hits.
        if candidates.isEmpty, legacyNameFallback {
            for (position, hit) in titleAndTagMatches(request.query, classes: classes, limit: wanted, admit: passes).enumerated() {
                guard let found = record(hit.path) else { continue }
                candidates.append(Candidate(
                    record: found, chunk: MemoryChunk(ordinal: hit.ordinal, heading: hit.heading, text: hit.text),
                    score: 1 / (MemoryRetrievalOptions.rrfK + Double(position)), flags: []
                ))
            }
        }

        // 2. Semantic: cosine similarity lifts a candidate by up to half its
        //    score, when an embedder is configured.
        if allowModels, let embedder = configuration.embedder, !candidates.isEmpty,
           let queryVector = try? await embedder.embed([request.query]).first {
            for position in candidates.indices {
                let candidate = candidates[position]
                var vector = index.embedding(
                    chunkPath: candidate.record.path, ordinal: candidate.chunk.ordinal, model: embedder.modelIdentifier
                )
                // The indexed chunk's own text, never a combined excerpt: the
                // vector is cached under this chunk's path and ordinal.
                let indexedText = index.chunks(path: candidate.record.path)
                    .first { $0.ordinal == candidate.chunk.ordinal }?.text ?? candidate.chunk.text
                if vector == nil, let fresh = try? await embedder.embed([indexedText]).first {
                    index.storeEmbedding(
                        chunkPath: candidate.record.path, ordinal: candidate.chunk.ordinal,
                        model: embedder.modelIdentifier, vector: fresh
                    )
                    vector = fresh
                }
                if let vector { candidates[position].score *= 1 + max(0, Self.cosine(queryVector, vector)) * 0.5 }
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
                    recordCache[hub.path] = hub
                    let chunk = hubChunk(hub)
                    coverage[hub.path] = self.coverage(of: hub, chunks: index.chunks(path: hub.path), statistics: statistics)
                    candidates.append(Candidate(record: hub, chunk: chunk, score: floor, flags: ["graph"]))
                }
            }
        }

        // 4. Judge.
        if allowModels, configuration.judge.isModelBacked, !candidates.isEmpty {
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
            items.append(item(
                record: record, chunk: candidate.chunk, score: score, extraFlags: candidate.flags,
                matched: coverage[record.path]?.matched ?? []
            ))
        }
        let sorted = items.enumerated()
            .sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }
            .map(\.element)
        return MemoryRanking(
            items: sorted, coverage: coverage, statistics: statistics, records: recordCache.compactMapValues { $0 }
        )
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
        wrapupScope: String? = nil,
        wrapupDomain: String? = nil,
        enough: () -> Bool,
        visit: (MemoryChunkHit) -> Void
    ) {
        let size = max(pageSize, 16)
        for page in 0..<maxPages {
            let hits = index.lexical(
                query: query, classes: classes, statuses: statuses, kind: kind, limit: size, offset: page * size,
                wrapupScope: wrapupScope, wrapupDomain: wrapupDomain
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

    /// `memory.context`'s budget: items in rank order in their context text
    /// (no link); an item that does not fit whole is shown as a one-line
    /// headline when that fits, and only then left out.
    func contextBudget(_ items: [MemorySearchItem], limit: Int, maxChars: Int) -> (items: [MemorySearchItem], omitted: Int) {
        var kept: [MemorySearchItem] = []
        var used = 0
        var omitted = 0
        for item in items {
            guard kept.count < limit else { omitted += 1; continue }
            // An item with nothing but headings (and a pointer) says no
            // more than its headline.
            var shown = Self.hasContent(item.text) ? item : item.headline()
            var cost = MemoryFormatting.contextText(shown).count + 2
            if used + cost > maxChars {
                shown = item.headline()
                cost = MemoryFormatting.contextText(shown).count + 2
                guard used + cost <= maxChars else { omitted += 1; continue }
            }
            kept.append(shown)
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

    /// The hub of the project `cwd` belongs to: the most specific candidate
    /// slug (`MemoryVaultPaths.candidateSlugs`: inside a git repository the
    /// repository and the folders below it, a worktree under a dot folder
    /// resolving to its repository; elsewhere the cwd's own folder only)
    /// that names a hub. A hub in a segregated domain counts; a cold one does
    /// not, and neither does an archived or superseded one — unless
    /// `includeRetired` for domain attribution on save or context query
    /// logging. A project whose hub was retired still belongs to its domain.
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

    /// `memory.context`'s budget when the caller passes none: sized for a
    /// start-of-task brief.
    public static let contextDefaultMaxChars = 3_000
    /// The smallest budget `memory.context` works with. Harnesses often pass
    /// a few hundred characters; below this the brief cannot hold one item
    /// of each section, so a smaller `maxChars` is raised to it (and the
    /// answer says so).
    public static let contextMinimumMaxChars = 2_400

    public func context(cwd: String?, task: String?, maxChars requested: Int = contextDefaultMaxChars) async -> MemoryContextResult {
        await context(cwd: cwd, task: task, maxChars: requested, queryClient: nil)
    }

    func context(
        cwd: String?, task: String?, maxChars requested: Int, queryClient: String?, session: MemoryCorrectionSession? = nil
    ) async -> MemoryContextResult {
        let maxChars = max(requested, Self.contextMinimumMaxChars)
        let hub = liveHub(cwd: cwd)
        let projectDomain = hub?.domain
        let localDomain = if session != nil || (queryClient != nil && task != nil) {
            (try? localDomainAttribution(scope: nil, cwd: cwd, cwdHub: hub).get())?.domain
        } else { nil as String? }
        // Only what the brief shows besides the ranking: preferences,
        // workstreams and the user hub, filtered in SQL.
        let all = index.liveRecords(
            kinds: [MemoryNoteKind.preference.rawValue, MemoryNoteKind.workstream.rawValue],
            orPath: "user/preferences.md", classes: [.normal, .segregated]
        ).filter { $0.statusValue != .archived && $0.statusValue != .superseded }
        let slug = hub?.basename.lowercased()
        // Notes relevant to the task, ranked first: the workstreams without
        // a project hub come from them too.
        var relevant: [MemorySearchItem] = []
        var taskRecords: [String: MemoryNoteRecord] = [:]
        var taskTerms: [String] = []
        var taskStatistics: MemoryTermStatistics?
        let trimmedTask = task?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedTask.isEmpty {
            // Segregated notes outside the cwd project's domain are left out
            // before the measuring cap, not after it.
            let request = MemorySearchRequest(
                query: trimmedTask, limit: 12, maxChars: maxChars, task: trimmedTask, includeSuperseded: false,
                onlyNamedDomains: true, allowedDomain: projectDomain
            )
            let ranking = await rankedRetrieval(
                request, appendSecondChunk: false, measuredNotes: MemoryRetrievalOptions.contextMeasuredNotes,
                legacyNameFallback: false
            )
            taskStatistics = ranking.statistics
            taskTerms = ranking.statistics.shown
            taskRecords = ranking.records
            relevant = contextOrder(ranking, hub: hub, slug: slug, projectDomain: projectDomain)
            // Cold fallback: a thin warm answer is topped up from the archive
            // with what passes the same floor.
            var coverage = ranking.coverage
            if relevant.count < MemoryRetrievalOptions.coldContextBelow {
                let cold = Self.withoutCopies(await rankedRetrieval(
                    request, classes: [.cold], appendSecondChunk: false,
                    measuredNotes: MemoryRetrievalOptions.contextMeasuredNotes, legacyNameFallback: false
                ), of: ranking)
                taskRecords.merge(cold.records) { first, _ in first }
                coverage.merge(cold.coverage) { first, _ in first }
                relevant += contextOrder(cold, hub: hub, slug: slug, projectDomain: projectDomain)
                    .prefix(MemoryRetrievalOptions.coldContextItems)
            }
            if let queryClient, let task {
                recordQuery(.context, query: task, scope: localDomain, domain: localDomain,
                            items: relevant, grade: Self.queryGrade(relevant, coverage: coverage), client: queryClient)
            }
        }

        var shown = Set<String>()
        var omitted = 0
        let map = contextMap(hub: hub, task: trimmedTask, statistics: taskStatistics, maxChars: min(600, maxChars / 5))
        let corrections = session.map {
            sessionCorrections($0, domain: localDomain)
        } ?? []
        let correctionSection = MemoryCorrectionSection(corrections, maxChars: 600)
        let sectionBudget = maxChars - map.cost - (correctionSection?.cost ?? 0)
        var remaining = sectionBudget
        var sections: [MemoryContextSection] = []
        var notices: [String] = []
        if requested < maxChars {
            notices.append("maxChars \(requested) raised to \(maxChars), the smallest useful brief.")
        }

        // The first chunk with text besides headings (a note's first chunk
        // is often only its H1).
        func firstChunk(_ record: MemoryNoteRecord) -> MemoryChunk {
            let chunks = index.chunks(path: record.path)
            return chunks.first { Self.hasContent($0.text) } ?? chunks.first
                ?? MemoryChunk(ordinal: 0, heading: "", text: record.title)
        }
        func addSection(_ title: String, _ items: [MemorySearchItem], share: Double, limit: Int = 8) {
            let cap = min(remaining, max(0, Int(Double(sectionBudget) * share)))
            let fresh = items.filter { !shown.contains($0.path) }
            let fitted = contextBudget(fresh, limit: limit, maxChars: cap)
            omitted += fitted.omitted
            guard !fitted.items.isEmpty else { return }
            fitted.items.forEach { shown.insert($0.path) }
            remaining -= fitted.items.reduce(0) { $0 + MemoryFormatting.contextText($1).count + 2 }
            sections.append(MemoryContextSection(title: title, items: fitted.items))
        }

        // Standing preferences: active global preferences outside any domain,
        // plus the project domain's own preferences; the user hub's title
        // list only when there are no such notes to show (it lists the same
        // notes' titles).
        var preferences: [MemorySearchItem] = []
        let preferenceCap = min(remaining, max(0, Int(Double(sectionBudget) * 0.35)))
        var preferenceLeft = preferenceCap
        let preferenceNotes = all
            .filter {
                $0.kind == MemoryNoteKind.preference.rawValue && $0.statusValue == .active
                    && ($0.domain == nil ? $0.scope == MemoryScope.global.raw : $0.domain == projectDomain)
            }
            .sorted { ($0.pinned ? 0 : 1, $1.updated ?? "") < ($1.pinned ? 0 : 1, $0.updated ?? "") }
            .prefix(6)
        // A preference is short and read whole: its body (not its first
        // chunk, which may be only the H1) shares the section's budget, cut
        // at a paragraph, or its first paragraph at a sentence, with a
        // pointer to the note when it is longer. Without room for any of
        // its text it is a headline.
        for (offset, record) in preferenceNotes.enumerated() {
            let empty = item(record: record, chunk: MemoryChunk(ordinal: 0, heading: "", text: ""), score: 1)
            let overhead = MemoryFormatting.contextText(empty).count + 2
            let share = preferenceLeft / max(1, preferenceNotes.count - offset)
            let full = preferenceBody(record, maxChars: share - overhead)
                .map { item(record: record, chunk: MemoryChunk(ordinal: 0, heading: "", text: $0), score: 1) }
                ?? empty.headline()
            preferences.append(full)
            let cost = MemoryFormatting.contextText(full).count + 2
            if cost <= preferenceLeft { preferenceLeft -= cost }
        }
        if preferences.isEmpty, let userHub = all.first(where: { $0.path == "user/preferences.md" }) {
            preferences.append(fittedHubItem(userHub, maxChars: preferenceCap))
        }
        addSection("Preferences", preferences, share: 0.35)
        // The user hub only lists the preferences: never a task result.
        shown.insert("user/preferences.md")

        // The project hub's state block. A block longer than the section's
        // share is cut at a line with a pointer to the hub, never dropped:
        // dropping it left the task section, led by other projects' hits,
        // as the only project context.
        if let hub {
            let cap = min(remaining, max(0, Int(Double(sectionBudget) * 0.25)))
            addSection("Project", [fittedHubItem(hub, maxChars: cap)], share: 0.25)
        }

        // Open workstreams: the project's own, from its domain. Without a
        // project hub, only the workstreams relevant to the task (none
        // without a task): recency alone said nothing about the task.
        let workstreams: [MemorySearchItem]
        if let slug {
            workstreams = all.filter { record in
                record.kind == MemoryNoteKind.workstream.rawValue && record.statusValue == .active
                    && record.domain == projectDomain
                    && (record.entityKeys.contains(slug) || record.scopeValue.slug == slug)
            }
            .sorted { ($0.updated ?? "") > ($1.updated ?? "") }
            .prefix(MemoryRetrievalOptions.contextWorkstreamItems)
            .map { item(record: $0, chunk: firstChunk($0), score: 1) }
        } else {
            let byPath = Dictionary(all.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            workstreams = Array(relevant.filter { candidate in
                guard let record = byPath[candidate.path] else { return false }
                return record.kind == MemoryNoteKind.workstream.rawValue && record.statusValue == .active
                    && record.domain == projectDomain
            }.prefix(MemoryRetrievalOptions.contextWorkstreamItems))
        }
        addSection("Open workstreams", workstreams, share: 0.15)

        // Notes most relevant to the task, past the relevance floor. The
        // project's domain is preferred; any other domain's note enters
        // only when it ranks near the top.
        if !trimmedTask.isEmpty {
            let before = sections.count
            let fresh = relevant.filter { !shown.contains($0.path) }
            let slots = max(1, min(MemoryRetrievalOptions.contextTaskItems, fresh.count))
            let perItem = max(MemoryRetrievalOptions.contextMinimumExcerpt, remaining / slots)
            let excerpts = fresh.map { excerpt($0, maxChars: perItem, record: taskRecords[$0.path]) }
            addSection("Relevant to the task", excerpts, share: 1, limit: MemoryRetrievalOptions.contextTaskItems)
            // Said only when nothing passed the floor: relevant notes already
            // shown above (a workstream, the project hub) are an answer.
            let added = sections.count > before && sections.last?.title == "Relevant to the task"
            if !added, relevant.isEmpty {
                let searched = taskTerms.isEmpty ? "" : " (searched: \(taskTerms.joined(separator: ", ")))"
                notices.append("No note passed the relevance floor for the task\(searched). Call memory.search with "
                    + "2–4 specific keywords (names, components, error words) to look further.")
            }
        }

        recordHits(sections.flatMap(\.items).map(\.id))
        return MemoryContextResult(
            project: hub?.basename, sections: sections, corrections: correctionSection?.items,
            correctionsOmitted: correctionSection.flatMap { $0.omitted > 0 ? $0.omitted : nil },
            relatedHubs: map.hubs, relatedSkills: map.skills, omitted: omitted,
            notice: notices.isEmpty ? nil : notices.joined(separator: " ")
        )
    }

    /// A ranking in `memory.context`'s order, past the relevance floor:
    /// another domain's note only near the top, the cwd domain and project
    /// preferred, then the term test and the relative score floor (§ 6).
    func contextOrder(
        _ ranking: MemoryRanking, hub: MemoryNoteRecord?, slug: String?, projectDomain: String?
    ) -> [MemorySearchItem] {
        var ranked = ranking.items
        // Each item's domain comes from its own record, so a note missing
        // from any precomputed set can never pass as "no domain".
        var domains: [String: String?] = [:]
        var rankedRecords: [String: MemoryNoteRecord] = [:]
        for item in ranked where domains[item.path] == nil {
            guard let record = ranking.records[item.path] ?? index.record(path: item.path) else { continue }
            domains[item.path] = .some(record.domain)
            rankedRecords[item.path] = record
        }
        // A segregated domain's note enters a brief only when the cwd's
        // project is in that domain (§ 7); `memory.search` still finds it.
        ranked = ranked.compactMap { item -> MemorySearchItem? in
            // Not in the index any more: nothing to attribute, drop it.
            guard let known = domains[item.path] else { return nil }
            guard let domain = known else { return item }
            return domain == projectDomain ? item : nil
        }
        if let projectDomain {
            ranked = ranked.map { item in
                guard (domains[item.path] ?? nil) == projectDomain else { return item }
                return item.rescored(item.score * MemoryRetrievalOptions.contextDomainPreference)
            }
        }
        if let hub, let slug {
            ranked = ranked.map { item in
                guard let record = rankedRecords[item.path], Self.belongs(record, toProject: slug, hub: hub) else { return item }
                return item.rescored(item.score * MemoryRetrievalOptions.contextProjectPreference)
            }
        }
        let ordered = ranked.enumerated()
            .sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }
            .map(\.element)
        return Self.floored(
            MemoryRanking(items: ordered, coverage: ranking.coverage, statistics: ranking.statistics, records: ranking.records),
            limit: ordered.count, relative: MemoryRetrievalOptions.contextRelativeScoreFloor, keepTitledHubs: true
        )
    }

    /// `item` within `maxChars` (its compact context text): whole when it
    /// fits, otherwise its text cut at a line (or, for one long line, a
    /// sentence or character) with a pointer to the note. Leading heading
    /// lines are dropped first (the item's `§` line names them), so an
    /// excerpt is never a bare heading; with no room for any text the item
    /// comes back whole, and the budget shows it as a headline.
    func excerpt(_ item: MemorySearchItem, maxChars: Int, record: MemoryNoteRecord?) -> MemorySearchItem {
        guard MemoryFormatting.contextText(item).count + 2 > maxChars else { return item }
        let pointer = record == nil ? "" : Self.contextPointer
        let overhead = MemoryFormatting.contextText(item.withText("")).count + 2
        let room = maxChars - overhead - pointer.count
        guard room > 40 else { return item }
        var lines = item.text.components(separatedBy: "\n")
        while let first = lines.first,
              first.trimmingCharacters(in: .whitespaces).isEmpty || Self.isHeadingLine(first) {
            lines.removeFirst()
        }
        guard !lines.isEmpty else { return item }
        var kept: [String] = []
        var used = 0
        for line in lines {
            let cost = line.count + (kept.isEmpty ? 0 : 1)
            guard used + cost <= room else { break }
            kept.append(line)
            used += cost
        }
        while let last = kept.last, last.trimmingCharacters(in: .whitespaces).isEmpty || Self.isHeadingLine(last) {
            kept.removeLast()
        }
        if kept.isEmpty {
            guard let cut = Self.cut(lines[0], maxChars: room) else { return item }
            kept = [cut]
        }
        return item.withText(kept.joined(separator: "\n") + pointer)
    }

    /// Whether `text` holds a line besides headings, blank lines and the
    /// continuation pointer.
    static func hasContent(_ text: String) -> Bool {
        text.split(separator: "\n", omittingEmptySubsequences: true).contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !isHeadingLine(line) && !line.hasPrefix("_Continues in [[")
                && line != contextPointer.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// What ends a `memory.context` item cut short. The item's id line
    /// already names the note, so the pointer does not repeat its (often
    /// long) basename: the brief's budget is better spent on text.
    static let contextPointer = "\n\n_(cut: memory.read the id for the rest)_"

    /// A Markdown ATX heading line (`## Title`).
    static func isHeadingLine(_ line: String) -> Bool {
        let trimmed = line.drop { $0 == " " }
        let hashes = trimmed.prefix { $0 == "#" }.count
        return hashes > 0 && hashes <= 6 && (trimmed.dropFirst(hashes).first.map { $0 == " " } ?? true)
    }

    /// `text` within `maxChars`: whole when it fits, otherwise cut after the
    /// last line or sentence end past a third of the room, else at a
    /// character with `…`. `nil` when the room is too small to say anything.
    static func cut(_ text: String, maxChars: Int) -> String? {
        guard maxChars > 40 else { return nil }
        if text.count <= maxChars { return text }
        let characters = Array(text.prefix(maxChars - 1))
        let ends: Set<Character> = ["。", "！", "？", "；", "\n"]
        let latinEnds: Set<Character> = [".", "!", "?", ";"]
        var boundary: Int?
        for index in characters.indices.reversed() where index >= maxChars / 3 {
            let character = characters[index]
            if ends.contains(character) { boundary = character == "\n" ? index : index + 1; break }
            if latinEnds.contains(character), index + 1 < characters.count, characters[index + 1] == " " {
                boundary = index + 1
                break
            }
        }
        if let boundary {
            return String(characters[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(characters) + "…"
    }

    /// A preference note's text for the brief within `maxChars`: its whole
    /// body when it fits, whole paragraphs while they fit, or its first
    /// paragraph that is not a heading cut at a sentence — always with a
    /// pointer when cut, and never only headings. `nil` when no text fits.
    func preferenceBody(_ record: MemoryNoteRecord, maxChars: Int) -> String? {
        let pointer = Self.contextPointer
        if let body = wholeBody(record, maxChars: maxChars, pointer: pointer) {
            let content = body.hasSuffix(pointer) ? String(body.dropLast(pointer.count)) : body
            let paragraphs = content.components(separatedBy: "\n\n")
            if paragraphs.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !Self.isHeadingLine($0) }) {
                return body
            }
        }
        let paragraphs = pinnedParagraphs(record)
        guard let first = paragraphs.first(where: { !Self.isHeadingLine($0) && $0 != record.title }) else { return nil }
        return Self.cut(first, maxChars: maxChars - pointer.count).map { $0 + pointer }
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
        guard MemoryFormatting.contextText(whole).count + 2 > maxChars else { return whole }
        let pointer = Self.contextPointer
        let overhead = MemoryFormatting.contextText(item(record: hub, chunk: MemoryChunk(ordinal: chunk.ordinal, heading: chunk.heading, text: ""), score: 1)).count + 2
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
        guard let record = record(handle: handle) else { return nil }
        return read(record, section: section, maxChars: maxChars)
    }

    func readForTool(handle: String, scope: String?, section: String?, maxChars: Int) -> MemoryReadResult? {
        let handle = handle.trimmingCharacters(in: .whitespaces)
        guard !handle.isEmpty else { return nil }
        let filter = MemoryScopeFilter.parse(scope, domains: vaultConfig.restricted)
        for var record in index.records(handle: handle) where record.folderClass != .system {
            if vaultConfig.domain(ofRelativePath: record.path) != nil { record.folderClass = .segregated }
            if let domain = record.domain, filter.onlyDomain != domain { continue }
            if filter.admits(record) { return read(record, section: section, maxChars: maxChars) }
        }
        return nil
    }

    private func read(_ record: MemoryNoteRecord, section: String?, maxChars: Int) -> MemoryReadResult? {
        guard let text = try? files.read(record.path) else { return nil }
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
