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
    func contextMap(hub: MemoryNoteRecord?, task: String, maxChars: Int) -> MemoryContextMap {
        let slug = hub?.basename.lowercased()
        let terms = MemoryQueryAnalyzer.analyze(task).terms
        let phrases = MemoryQueryAnalyzer.namePhrases(task)
        let filter = MemoryCandidateFilter(
            classes: [.normal, .segregated], statuses: [.active],
            restrictDomains: true, allowedDomain: hub?.domain
        )
        var paths = index.namePhrasePaths(phrases, filter: filter, hubsOnly: true)
        for term in terms {
            paths.formUnion(index.candidatePaths(
                term: term, match: "title : " + term.matchExpression, filter: filter, limit: nil, hubsOnly: true
            ))
        }
        let named = paths.compactMap { path -> (MemoryNoteRecord, Int, Int)? in
            guard let record = index.record(path: path), path != hub?.path else { return nil }
            let phrase = Self.namePhrase(in: record, phrases: phrases)?.count ?? 0
            let names = ([record.title, record.basename] + record.aliases).joined(separator: "\n")
            let matches = Self.nameConceptCount(terms, in: names)
            return phrase > 0 || matches > 0 ? (record, phrase, matches) : nil
        }.sorted { ($0.1, $0.2, $1.0.path) > ($1.1, $1.2, $0.0.path) }

        var candidates = named.map { $0.0 }
        if let slug, candidates.count < 4 {
            var frequency: [String: Int] = [:]
            for note in index.projectNotes(slug: slug, domain: hub?.domain) {
                for target in Set(note.entityKeys) where target != slug { frequency[target, default: 0] += 1 }
            }
            for (key, _) in frequency.sorted(by: { ($0.value, $1.key) > ($1.value, $0.key) }) {
                if let other = index.records(basenameKey: key).first(where: {
                    $0.isHub && $0.statusValue == .active && filter.classes.contains($0.folderClass)
                        && $0.domain == hub?.domain
                }), !candidates.contains(where: { $0.path == other.path }) {
                    candidates.append(other)
                    if candidates.count >= 4 { break }
                }
            }
        }

        var map = MemoryContextMap()
        let skills = relatedSkills(slug: slug, taskTerms: terms)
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

    private static func nameConceptCount(_ terms: [MemoryQueryTerm], in field: String) -> Int {
        let bytes = matchBytes(field.lowercased(), joinCJK: terms.contains(where: \.isCJK))
        return Set(terms.filter { MemoryQueryAnalyzer.matches($0, inUTF8: bytes) }.map(\.concept)).count
    }

    private func relatedSkills(slug: String?, taskTerms: [MemoryQueryTerm]) -> [String] {
        let project = slug.map { MemoryQueryAnalyzer.analyze($0).terms } ?? []
        let task = taskTerms.filter { $0.text.count >= 3 || $0.isCJK }
        guard !project.isEmpty || !task.isEmpty else { return [] }
        let now = ContinuousClock.now
        if contextSkills.map({ $0.expires <= now }) ?? true {
            let scanner = SharedSkillDiscoveryScanner(homeDirectory: configuration.skillsHomeDirectory)
            let entries = scanner.scan(excludingDirectories: []).filter { $0.state == .ready }
            contextSkills = (now.advanced(by: .seconds(300)), entries)
        }
        let matches = (contextSkills?.entries ?? []).compactMap { entry -> (String, Int)? in
            let names = entry.directoryName + "\n" + entry.name
            let description = entry.description ?? ""
            let score = 4 * (Self.nameConceptCount(project, in: names) + Self.nameConceptCount(task, in: names))
                + Self.nameConceptCount(project, in: description) + Self.nameConceptCount(task, in: description)
            return score > 0 ? (MemoryFormatting.singleLine(entry.name), score) : nil
        }.sorted { ($0.1, $1.0) > ($1.1, $0.0) }
        var seen = Set<String>()
        return matches.compactMap { name, _ in seen.insert(name).inserted ? name : nil }
    }
}
