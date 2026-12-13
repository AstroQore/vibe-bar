import Foundation

extension MemoryEngine {
    /// The MCP projection of the existing ranking. The Workbench uses
    /// search(_:) and keeps its broader, interactive list of candidates.
    func searchForTool(_ request: MemorySearchRequest, client: String) async -> MemorySearchResult {
        let (ranking, relevant) = await searchRanking(request, legacyNameFallback: false)
        let grade = Self.queryGrade(relevant, coverage: ranking.coverage)
        let scope = MemoryScopeFilter.parse(request.scope, domains: vaultConfig.restricted)
        recordQuery(.search, query: request.query, scope: request.scope, domain: scope.onlyDomain,
                    items: relevant, grade: grade, client: client)

        let zero = grade == .zero
        let notice = zero ? "No note passed the relevance floor." : nil
        let candidates = zero ? Array(ranking.items.prefix(5)) : relevant
        let reserved = zero ? (notice?.count ?? 0) + MemoryFormatting.searchWeakHeading.count + 4 : 0
        let list = Self.searchList(
            candidates, limit: request.limit, maxChars: request.maxChars - reserved, headlineOnly: zero
        )
        recordHits(list.items.filter { !$0.isHeadline }.map(\.id))
        let retryHint = grade == .ok ? nil : searchHint(
            for: request, scope: scope, analysis: ranking.statistics.analysis, includeCold: ranking.consultedCold
        )
        return MemorySearchResult(
            items: zero ? [] : list.items, omitted: zero ? 0 : relevant.count - list.items.count,
            notice: notice, retryHint: retryHint,
            weakCandidates: zero && !list.items.isEmpty ? list.items : nil, firstListLine: list.firstLine
        )
    }

    static func queryGrade(_ items: [MemorySearchItem], coverage: [String: MemoryTermCoverage]) -> MemoryQueryGrade {
        guard let top = items.first else { return .zero }
        return isStrongQueryMatch(coverage[top.path]) ? .ok : .weak
    }

    static func isStrongQueryMatch(_ coverage: MemoryTermCoverage?) -> Bool {
        guard let coverage else { return false }
        return coverage.namePhrase != nil || coverage.matchedConcepts > coverage.queryConcepts / 2
    }

    func recordQuery(
        _ tool: MemoryQueryTool, query: String, scope: String?, domain: String?,
        items: [MemorySearchItem], grade: MemoryQueryGrade, client: String
    ) {
        usage?.record(MemoryQueryEvent(
            date: configuration.now(), tool: tool, query: query, scope: scope, domain: domain,
            grade: grade, ids: items.prefix(3).map(\.id), client: client
        ))
    }

    private static func searchList(
        _ candidates: [MemorySearchItem], limit: Int, maxChars: Int, headlineOnly: Bool
    ) -> (items: [MemorySearchItem], firstLine: String?) {
        var list: [MemorySearchItem] = []
        var firstLine: String?
        var remaining = maxChars
        for item in candidates.prefix(max(0, limit)) {
            let omitted = candidates.count - list.count - 1
            let footerCost = !headlineOnly && omitted > 0 ? MemoryFormatting.searchOmission(omitted).count + 2 : 0
            let line = MemoryFormatting.searchListLine(
                item, rank: list.count + 1, maxChars: list.isEmpty ? remaining - footerCost : nil
            )
            let cost = line.count + (list.isEmpty ? 0 : 1)
            if list.isEmpty {
                firstLine = line
            } else if remaining - cost < footerCost {
                break
            }
            list.append(item.headline())
            remaining -= cost
        }
        guard !headlineOnly else { return (list, firstLine) }
        let omitted = candidates.count - list.count
        if omitted > 0 { remaining -= MemoryFormatting.searchOmission(omitted).count + 2 }
        remaining -= MemoryFormatting.searchExcerptHeading.count + 2

        for position in list.indices {
            let item = candidates[position]
            let rank = position + 1
            guard hasContent(item.text) else { continue }
            let fullCost = MemoryFormatting.searchExcerpt(item, rank: rank).count + 2
            if fullCost <= remaining {
                list[position] = item
                remaining -= fullCost
            } else {
                let overhead = MemoryFormatting.searchExcerpt(item.withText(""), rank: rank).count + 2
                let pointer = "\n… Use memory.read for the full note."
                if let excerpt = cut(item.text, maxChars: remaining - overhead - pointer.count), hasContent(excerpt) {
                    list[position] = item.withText(excerpt + pointer)
                }
                break
            }
        }
        return (list, firstLine)
    }

    private func searchHint(
        for request: MemorySearchRequest, scope: MemoryScopeFilter, analysis: MemoryQueryAnalysis, includeCold: Bool
    ) -> String {
        let intro = "Try another name for the object and its action or symptom."
        guard MemorySecretScanner.finding(in: [request.query]) == nil else { return intro }

        let filter = MemoryCandidateFilter(
            classes: classes(includeCold: includeCold),
            statuses: Self.searchableStatuses(includeSuperseded: request.includeSuperseded),
            kind: request.kind?.rawValue, onlyDomain: scope.onlyDomain, excludedDomains: scope.excludedDomains,
            restrictDomains: request.onlyNamedDomains && scope.onlyDomain == nil,
            allowedDomain: request.allowedDomain, frontMatterScope: scope.frontMatterScope,
            projectSlug: request.project.map(MemoryVaultPaths.kebab)
        )
        // Exact probes use the index's usual word-start / CJK matches. Prefix
        // probes touch only the FTS names column and return bounded path sets.
        let terms = Array((analysis.terms.filter { !$0.isPiece } + analysis.terms.filter(\.isPiece)).prefix(8))
        let present = Set(terms.filter {
            !index.candidatePaths(term: $0, match: $0.matchExpression, filter: filter, limit: 1).isEmpty
        }.map(\.concept))
        let unprobed = Set(analysis.terms).subtracting(terms).map(\.concept)
        let missing = Set(terms.map(\.concept)).subtracting(unprobed).subtracting(present)
            .sorted().map { analysis.concepts[$0] }

        var paths = Set<String>()
        var hubPaths = Set<String>()
        var prefixes = Set<MemoryQueryTerm>()
        for term in terms {
            let prefix = String(term.text.prefix(term.isCJK ? 2 : 3))
            let probe = MemoryQueryTerm(text: prefix, concept: 0, position: 0, isCJK: term.isCJK, isPiece: false)
            guard prefixes.insert(probe).inserted else { continue }
            let match = "title : " + probe.matchExpression
            paths.formUnion(index.candidatePaths(term: probe, match: match, filter: filter, limit: 24))
            hubPaths.formUnion(index.candidatePaths(term: probe, match: match, filter: filter, limit: 8, hubsOnly: true))
        }

        var names: [String: Int] = [:]
        var hubs: [String: Int] = [:]
        for path in paths.union(hubPaths) {
            guard let record = index.record(path: path) else { continue }
            let candidates = [record.title] + record.aliases + (record.isHub ? [record.basename] : [])
            var best = 0
            for name in candidates {
                let score = Self.nameOverlap(name, terms: terms)
                guard score > 0 else { continue }
                names[name] = score
                best = max(best, score)
            }
            if record.isHub, best > 0 { hubs[record.basename] = best }
        }

        func fitNames(_ names: [String], limit: Int, budget: Int) -> String {
            var values: [String] = []
            var remaining = budget
            for name in names {
                let display = MemoryFormatting.singleLine(name)
                let cost = display.count + (values.isEmpty ? 0 : 2)
                guard !display.isEmpty, cost <= remaining else { continue }
                values.append(display)
                remaining -= cost
                if values.count == limit { break }
            }
            return values.joined(separator: ", ")
        }

        func top(_ scores: [String: Int], limit: Int, budget: Int) -> String {
            let ranked = scores.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
            return fitNames(ranked, limit: limit, budget: budget)
        }

        var lines = [intro]
        let missingTerms = fitNames(missing, limit: missing.count, budget: 52)
        if !missingTerms.isEmpty { lines.append("Terms absent from the searched index: " + missingTerms) }
        let suggestedNames = top(names, limit: 5, budget: 144)
        let suggestedHubs = top(hubs, limit: 2, budget: 76)
        if !suggestedNames.isEmpty { lines.append("Indexed names: " + suggestedNames) }
        if !suggestedHubs.isEmpty { lines.append("Entry pages: " + suggestedHubs) }
        return lines.joined(separator: "\n")
    }

    private static func nameOverlap(_ name: String, terms: [MemoryQueryTerm]) -> Int {
        let lowercase = name.lowercased()
        let words = MemoryQueryAnalyzer.bigramDocument(lowercase).split(separator: " ")
        return terms.reduce(0) { score, term in
            if MemoryQueryAnalyzer.matches(term, in: lowercase) { return score + 6 }
            let minimum = term.isCJK ? 2 : 3
            let overlap = words.map { $0.commonPrefix(with: term.text).count }.max() ?? 0
            return score + (overlap >= minimum ? min(overlap, 5) : 0)
        }
    }
}
