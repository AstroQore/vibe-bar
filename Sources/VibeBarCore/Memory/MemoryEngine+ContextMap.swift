import Foundation

struct MemoryContextMap {
    static let hubHeading = "## Related entry pages\n\n"
    static let skillHeading = "## Related skills\n\n"

    var hubs: [MemoryContextHub] = []
    var skills: [String] = []

    var cost: Int {
        func cost(_ heading: String, _ lines: [String]) -> Int {
            lines.isEmpty ? 0 : heading.count + lines.joined(separator: "\n").count + 2
        }
        return cost(Self.hubHeading, hubs.map(\.line)) + cost(Self.skillHeading, skills.map { "- " + $0 })
    }
}

extension MemoryEngine {
    func contextMap(
        hub: MemoryNoteRecord?, task: String, statistics: MemoryTermStatistics?, maxChars: Int
    ) -> MemoryContextMap {
        let slug = hub?.basename.lowercased()
        let terms = (statistics?.terms ?? []).filter { !$0.isFallbackTail }
        let common = statistics?.common ?? []
        var candidates = hub.map { linkedHubs(project: $0) } ?? []
        if candidates.count < 4 {
            let shown = Set(candidates.map(\.path))
            if let statistics {
                candidates += taskHubs(task: task, terms: terms, statistics: statistics, hub: hub)
                    .filter { !shown.contains($0.path) }
            }
        }

        var map = MemoryContextMap()
        let skillTerms = terms.filter { !$0.isFallback && !common.contains($0.text) }
        let skills = relatedSkills(slug: slug, taskTerms: skillTerms)
        // Reserve up to a quarter for skills when both sections have content.
        // Any room they do not use is available to entry pages.
        let skillBudget = candidates.isEmpty ? maxChars : maxChars / 4
        for name in skills {
            map.skills.append(name)
            if map.cost > skillBudget { map.skills.removeLast() }
            if map.skills.count == 3 { break }
        }
        for record in candidates {
            let title = record.domain.map { "[\($0)] " + record.title } ?? record.title
            map.hubs.append(MemoryContextHub(title: title, alias: record.aliases.first, id: record.handle))
            if map.cost > maxChars { map.hubs.removeLast() }
            if map.hubs.count == 4 { break }
        }
        return map
    }

    private func linkedHubs(project: MemoryNoteRecord) -> [MemoryNoteRecord] {
        let slug = project.basename.lowercased()
        var frequency: [String: Int] = [:]
        for note in index.projectNotes(slug: slug, domain: project.domain) {
            for target in Set(note.entityKeys) where target != slug { frequency[target, default: 0] += 1 }
        }
        let ordered = frequency.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
        var hubs: [MemoryNoteRecord] = []
        for (key, _) in ordered {
            guard let hub = index.records(basenameKey: key).first(where: {
                $0.isHub && $0.statusValue == .active && $0.domain == project.domain
                    && ($0.folderClass == .normal || $0.folderClass == .segregated)
            }) else { continue }
            hubs.append(hub)
            if hubs.count == 4 { break }
        }
        return hubs
    }

    private func taskHubs(
        task: String, terms: [MemoryQueryTerm], statistics: MemoryTermStatistics, hub: MemoryNoteRecord?
    ) -> [MemoryNoteRecord] {
        let filter = MemoryCandidateFilter(
            classes: [.normal, .segregated], statuses: [.active],
            restrictDomains: true, allowedDomain: hub?.domain
        )
        let phrases = MemoryQueryAnalyzer.namePhrases(task)
        let nameHits = namePhraseMatches(phrases, statistics: statistics, filter: filter, hubsOnly: true)
        var conceptsByPath: [String: Set<Int>] = [:]
        let specificTerms = terms.filter { !statistics.common.contains($0.text) && !Self.isShortWord($0) }
        for term in specificTerms {
            let matches = index.candidatePaths(
                term: term, match: "title : " + term.matchExpression, filter: filter,
                limit: MemoryIndexDatabase.namePhraseCandidateLimit, hubsOnly: true
            )
            for path in matches { conceptsByPath[path, default: []].insert(term.concept) }
        }
        let lexicalPaths = conceptsByPath.lazy.filter { $0.value.count >= 2 }.map(\.key)
        let paths = Set(nameHits.keys).union(lexicalPaths)
        return paths.compactMap { path -> (record: MemoryNoteRecord, specific: Int, concepts: Int, phrase: Int)? in
            guard let record = index.record(path: path), record.basename.lowercased() != hub?.basename.lowercased() else { return nil }
            let names = ([record.title, record.basename] + record.aliases).joined(separator: "\n")
            let matches = Self.termsMatching(terms, in: names)
            let concepts = Set(matches.map(\.concept)).count
            let specific = Set(Self.termsMatching(specificTerms, in: names).map(\.concept)).count
            // One shared word is how unrelated pages drift in ("forwarding"
            // names mail, chat and proxy pages alike): a page is suggested on
            // two specific concepts in its names, or a whole name in the task.
            let phrase = nameHits[path]?.count ?? 0
            guard specific >= 2 || phrase > 0 else { return nil }
            return (record, specific, concepts, phrase)
        }.sorted {
            ($0.specific, $0.concepts, $0.phrase, $1.record.path) > ($1.specific, $1.concepts, $1.phrase, $0.record.path)
        }.map(\.record)
    }

    private static func isShortWord(_ term: MemoryQueryTerm) -> Bool {
        !term.isCJK && term.text.count <= 2
    }

    private static func termsMatching(_ terms: [MemoryQueryTerm], in field: String) -> [MemoryQueryTerm] {
        let bytes = matchBytes(field.lowercased(), joinCJK: terms.contains(where: \.isCJK))
        return terms.filter { MemoryQueryAnalyzer.matches($0, inUTF8: bytes) }
    }

    private func relatedSkills(slug: String?, taskTerms: [MemoryQueryTerm]) -> [String] {
        guard slug != nil || !taskTerms.isEmpty else { return [] }
        let now = ContinuousClock.now
        if contextSkills.map({ $0.expires <= now }) ?? true {
            let scanner = SharedSkillDiscoveryScanner(homeDirectory: configuration.skillsHomeDirectory)
            let entries = scanner.scan(excludingDirectories: []).filter { $0.state == .ready }
            contextSkills = (now.advanced(by: .seconds(300)), entries)
        }
        let matches = (contextSkills?.entries ?? []).compactMap { entry -> (name: String, concepts: Int, slugRank: Int)? in
            let metadata = entry.name + "\n" + (entry.description ?? "")
            let concepts = Set(Self.termsMatching(taskTerms, in: metadata).map(\.concept)).count
            let matchesSlug = slug.map { slug in
                [entry.directoryName, entry.name].map(MemoryVaultPaths.kebab)
                    .contains { $0 == slug || $0.hasPrefix(slug + "-") }
            } ?? false
            guard concepts > 0 || matchesSlug else { return nil }
            let name = MemoryFormatting.singleLine(entry.name)
            return (name.isEmpty ? entry.directoryName : name, concepts, matchesSlug ? 1 : 0)
        }.sorted { ($0.concepts, $0.slugRank, $1.name) > ($1.concepts, $1.slugRank, $0.name) }
        var seen = Set<String>()
        return matches.compactMap { seen.insert($0.name).inserted ? $0.name : nil }
    }
}
