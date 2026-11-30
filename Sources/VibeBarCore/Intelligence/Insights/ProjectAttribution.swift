import Foundation

/// A project a session could belong to: a folder other sessions ran in.
public struct ProjectCandidate: Hashable, Sendable, Codable {
    public var path: String
    public var name: String

    public init(path: String) {
        let clean = SessionProjectScope.normalized(path)
        self.path = clean
        self.name = URL(fileURLWithPath: clean).lastPathComponent
    }
}

/// What a session started outside any project offers as evidence: its
/// title, the paths it mentions (in its first prompt, its tool calls), and
/// words that might be repository names. Read locally; only the model
/// question carries any of it, as metadata.
public struct ProjectAttributionEvidence: Equatable, Sendable {
    public var key: String
    public var title: String?
    public var mentionedPaths: [String]
    public var words: Set<String>

    public init(key: String, title: String?, mentionedPaths: [String], texts: [String]) {
        self.key = key
        self.title = title
        self.mentionedPaths = Array(Set(mentionedPaths.map(SessionProjectScope.normalized))).sorted()
        self.words = Set(([title] + texts).flatMap { InsightText.words($0, minimumLength: 3) })
    }
}

public struct ProjectAttributionSuggestion: Equatable, Sendable, Identifiable {
    public enum Reason: String, Equatable, Sendable {
        /// A path the session used lies inside the project.
        case pathInside
        /// The project's name appears in the session's title or prompt.
        case nameMentioned
        /// The decision model picked it.
        case model
    }

    public var key: String
    public var project: ProjectCandidate
    public var confidence: Double
    public var reason: Reason

    public var id: String { key }
    public var isUncertain: Bool { InsightConfidence.isUncertain(confidence) }

    /// `suggestions` the user has not answered yet, read against the store
    /// at publish time — a pass that started before an answer must not
    /// bring the suggestion back.
    public static func undecided(
        _ suggestions: [ProjectAttributionSuggestion],
        decided: [String: ProjectAttributionDecision]
    ) -> [ProjectAttributionSuggestion] {
        suggestions.filter { decided[$0.key] == nil }
    }
}

/// The user's answer to a suggestion, kept in `session_insights.json`.
public struct ProjectAttributionDecision: Codable, Equatable, Sendable, Hashable {
    public enum Choice: String, Codable, Sendable { case accepted, ignored }
    public var choice: Choice
    /// The accepted project folder; `nil` for an ignored suggestion.
    public var projectPath: String?
    public var decidedAt: Date

    public init(choice: Choice, projectPath: String?, decidedAt: Date) {
        self.choice = choice
        self.projectPath = projectPath
        self.decidedAt = decidedAt
    }
}

public enum ProjectAttributionRules {
    public enum Outcome: Equatable, Sendable {
        case suggestion(ProjectAttributionSuggestion)
        /// The rules narrowed it to these, but not to one.
        case ambiguous([ProjectCandidate])
        /// The rules found nothing.
        case noEvidence
    }

    /// Absolute and home-relative paths in free text.
    public static func paths(in text: String, homeDirectory: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?:~|/(?:Users|home|Volumes|opt|srv|var/www))(?:/[A-Za-z0-9._@+-]+)+"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let home = SessionProjectScope.normalized(homeDirectory)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let r = Range(match.range, in: text) else { return nil }
            var path = String(text[r])
            if path.hasPrefix("~") { path = home + path.dropFirst() }
            return path
        }
    }

    public static func classify(
        _ evidence: ProjectAttributionEvidence,
        candidates: [ProjectCandidate]
    ) -> Outcome {
        // 1. A path inside a project: the deepest project wins.
        var inside: [ProjectCandidate: Int] = [:]
        for path in evidence.mentionedPaths {
            for candidate in candidates where path == candidate.path || path.hasPrefix(candidate.path + "/") {
                inside[candidate, default: 0] += 1
            }
        }
        if let best = inside.keys.max(by: { ($0.path.count, inside[$0] ?? 0) < ($1.path.count, inside[$1] ?? 0) }) {
            let distinctRoots = Set(inside.keys.filter { !best.path.hasPrefix($0.path + "/") && $0 != best })
            let confidence = distinctRoots.isEmpty ? InsightConfidence.ruleDefinite : InsightConfidence.ruleLikely
            return .suggestion(ProjectAttributionSuggestion(key: evidence.key, project: best, confidence: confidence, reason: .pathInside))
        }
        // 2. A project's name used as a word.
        let named = candidates.filter { $0.name.count >= 3 && evidence.words.contains($0.name.lowercased()) }
        let unique = Dictionary(grouping: named, by: { $0.name.lowercased() })
        if unique.count == 1, let only = named.first, named.count == 1 {
            return .suggestion(ProjectAttributionSuggestion(
                key: evidence.key, project: only, confidence: InsightConfidence.ruleLikely, reason: .nameMentioned
            ))
        }
        if !named.isEmpty { return .ambiguous(named) }
        return .noEvidence
    }
}

/// The model question: pick one of a few candidates, or none of them.
public enum ProjectAttributionModel {
    public static let maxCandidates = 8
    public static let batchSize = 6
    static let noneOption = "none_of_these"

    public struct Item: Equatable, Sendable {
        public var evidence: ProjectAttributionEvidence
        public var candidates: [ProjectCandidate]

        public init(evidence: ProjectAttributionEvidence, candidates: [ProjectCandidate]) {
            self.evidence = evidence
            self.candidates = Array(candidates.prefix(ProjectAttributionModel.maxCandidates))
        }
    }

    /// Option ids are the candidates' folder names (made unique with their
    /// parent when two share one); paths go out home-relative.
    static func optionIDs(for candidates: [ProjectCandidate], homeDirectory: String) -> [String] {
        var counts: [String: Int] = [:]
        for candidate in candidates { counts[candidate.name, default: 0] += 1 }
        var used = Set<String>()
        return candidates.map { candidate in
            var id = candidate.name
            if counts[candidate.name, default: 0] > 1 {
                let parent = URL(fileURLWithPath: candidate.path).deletingLastPathComponent().lastPathComponent
                id = parent + "/" + candidate.name
            }
            id = String(id.prefix(120))
            var unique = id
            var n = 2
            while used.contains(unique) || unique == noneOption {
                unique = "\(id)-\(n)"
                n += 1
            }
            used.insert(unique)
            return unique
        }
    }

    public static func request(for items: [Item], homeDirectory: String) -> DecisionRequest {
        var state: [String: JSONValue] = [:]
        var questions: [DecisionQuestion] = []
        for (offset, item) in items.enumerated() {
            let field = "p\(offset)"
            var fields: [String: JSONValue] = [:]
            if let title = InsightText.excerpt(item.evidence.title, limit: 160, home: homeDirectory) {
                fields["title"] = .string(title)
            }
            let paths = item.evidence.mentionedPaths.prefix(12).compactMap {
                InsightText.excerpt($0, limit: 160, home: homeDirectory)
            }
            fields["paths_used"] = .array(paths.map(JSONValue.string))
            state[field] = .object(fields)
            let ids = optionIDs(for: item.candidates, homeDirectory: homeDirectory)
            var options = zip(ids, item.candidates).map { id, candidate in
                DecisionOption(id, description: InsightText.excerpt(candidate.path, limit: 160, home: homeDirectory))
            }
            options.append(DecisionOption(noneOption, description: "The session belongs to none of these projects."))
            questions.append(.choice(
                field,
                "`\(field)` describes a coding-agent session that was started outside any project folder: its title and the file paths it used. Which of these projects was the session actually working on?",
                options: options
            ))
        }
        return DecisionRequest(state: .object(state), questions: questions)
    }

    /// The suggestion for item `index`, or `nil` for "none" or a low
    /// probability.
    public static func suggestion(
        from response: DecisionResponse,
        index: Int,
        item: Item,
        homeDirectory: String
    ) -> ProjectAttributionSuggestion? {
        guard let answer = response.choice("p\(index)"), answer.option != noneOption,
              answer.probability >= InsightConfidence.modelAnswer
        else { return nil }
        let ids = optionIDs(for: item.candidates, homeDirectory: homeDirectory)
        guard let position = ids.firstIndex(of: answer.option) else { return nil }
        return ProjectAttributionSuggestion(
            key: item.evidence.key, project: item.candidates[position], confidence: answer.probability, reason: .model
        )
    }
}
