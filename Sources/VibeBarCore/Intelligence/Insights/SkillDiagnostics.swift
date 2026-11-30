import Foundation

/// A skill as the diagnostics read it: name and description only.
public struct SkillDiagnosticSubject: Equatable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var description: String?
    public var installedAt: Date?

    public init(id: String, name: String, description: String?, installedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.installedAt = installedAt
    }

    /// How usage counts name a skill.
    public var usageKey: String { SkillDiagnostics.usageKey(name) }
}

/// What the session activity cache (`session_activity.sqlite3`) says about
/// skill use over a window.
public struct SkillUsageFacts: Equatable, Sendable {
    /// Sessions that invoked each skill, by `SkillDiagnostics.usageKey`.
    public var sessionsUsing: [String: Int]
    /// Of those, sessions in which nothing happened after the skill was
    /// invoked (the session ended within `abandonWindow` of it).
    public var sessionsAbandoning: [String: Int]
    /// Sessions the counts were read from.
    public var sessionsScanned: Int
    public var windowDays: Int

    public init(sessionsUsing: [String: Int] = [:], sessionsAbandoning: [String: Int] = [:], sessionsScanned: Int = 0, windowDays: Int = 30) {
        self.sessionsUsing = sessionsUsing
        self.sessionsAbandoning = sessionsAbandoning
        self.sessionsScanned = sessionsScanned
        self.windowDays = windowDays
    }

    /// The facts from per-session activity tallies, counting only what
    /// happened on or after `since` (a session resumed inside the window
    /// still has its earlier days in its tally; those are not this window's
    /// use). Day keys are the tallies' own local `yyyy-MM-dd`.
    public static func from(
        _ tallies: [SessionActivityTally],
        windowDays: Int,
        since: Date,
        calendar: Calendar = UsageDashboardCalendar.local,
        abandonWindow: TimeInterval = SkillDiagnostics.abandonWindow
    ) -> SkillUsageFacts {
        let parts = calendar.dateComponents([.year, .month, .day], from: since)
        let sinceKey = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        var using: [String: Int] = [:]
        var abandoning: [String: Int] = [:]
        for tally in tallies {
            var names = Set<String>()
            for (key, day) in tally.days where key >= sinceKey {
                for (name, count) in day.skills where count > 0 { names.insert(SkillDiagnostics.usageKey(name)) }
            }
            for name in names { using[name, default: 0] += 1 }
            guard let end = tally.lastEventAt else { continue }
            // `plugin:foo` and `foo` can both be in one tally for one use;
            // a session abandons a skill at most once.
            var abandoned = Set<String>()
            for (name, at) in tally.skillLastUsed where at >= since && end.timeIntervalSince(at) <= abandonWindow {
                abandoned.insert(SkillDiagnostics.usageKey(name))
            }
            for name in abandoned { abandoning[name, default: 0] += 1 }
        }
        return SkillUsageFacts(sessionsUsing: using, sessionsAbandoning: abandoning, sessionsScanned: tallies.count, windowDays: windowDays)
    }

    /// How many whole days a scan actually covers. A scan that read the
    /// whole window covers `requestedDays`; one cut short covers only back to
    /// the oldest session it read, and says so rather than claiming the
    /// window.
    public static func coveredDays(requestedDays: Int, truncated: Bool, oldestScanned: Date?, now: Date) -> Int {
        guard truncated else { return requestedDays }
        guard let oldestScanned else { return 0 }
        let days = Int(max(0, now.timeIntervalSince(oldestScanned)) / 86_400)
        return min(requestedDays, days)
    }
}

public struct SkillFinding: Equatable, Sendable, Identifiable, Hashable {
    public enum Kind: Equatable, Sendable, Hashable {
        case neverTriggered(days: Int)
        case overlaps(otherName: String)
        case descriptionTooLong(characters: Int)
        case missingTrigger
        case oftenAbandoned(abandoned: Int, triggered: Int)
    }

    public var skillID: String
    public var skillName: String
    public var kind: Kind
    public var confidence: Double
    public var source: InsightSource

    public var id: String { "\(skillID)|\(kind)" }
    public var isUncertain: Bool { InsightConfidence.isUncertain(confidence) }
}

public enum SkillDiagnostics {
    /// Claude Code's documented ceiling for a skill description.
    public static let descriptionLimit = 1_024
    /// Below this many scanned sessions "never triggered" says nothing.
    public static let minimumSessionsForUsage = 20
    /// A skill installed more recently than this has not had its chance.
    public static let graceDays = 7
    /// The shortest usage window "never triggered" is concluded from: the
    /// same week a newly installed skill is given, since a window shorter
    /// than the grace period cannot fairly say a skill had its chance (and a
    /// truncated scan covering under a day would otherwise call every skill
    /// unused).
    public static let minimumWindowDaysForNeverTriggered = graceDays
    public static let abandonWindow: TimeInterval = 60
    public static let minimumTriggersForAbandonment = 3
    public static let abandonmentRatio = 0.5
    public static let maxModelPairs = 24

    /// Words that say when to use a skill.
    static let triggerMarkers = [
        "use when", "use this", "use it", "when the user", "when you", "when asked", "whenever", "trigger",
        "invoke", "use for", "use if", "if the user", "for tasks", "applies when",
        "使用", "当", "触发", "用于", "时用", "适用",
    ]

    public static func usageKey(_ name: String) -> String {
        let lower = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // `plugin:skill` and `skill` count as one.
        if let colon = lower.lastIndex(of: ":") { return String(lower[lower.index(after: colon)...]) }
        return lower
    }

    /// Findings that need no model: counts, lengths and text similarity.
    public static func ruleFindings(
        skills: [SkillDiagnosticSubject],
        usage: SkillUsageFacts?,
        now: Date
    ) -> [SkillFinding] {
        var out: [SkillFinding] = []
        for skill in skills {
            let description = skill.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if description.count > descriptionLimit {
                out.append(finding(skill, .descriptionTooLong(characters: description.count), InsightConfidence.ruleDefinite))
            }
            let lower = description.lowercased()
            if description.isEmpty || !triggerMarkers.contains(where: { lower.contains($0) }) {
                out.append(finding(skill, .missingTrigger, description.isEmpty ? InsightConfidence.ruleDefinite : InsightConfidence.ruleLikely))
            }
            guard let usage, usage.sessionsScanned >= minimumSessionsForUsage else { continue }
            let triggered = usage.sessionsUsing[skill.usageKey] ?? 0
            let settled = skill.installedAt.map { now.timeIntervalSince($0) >= Double(graceDays) * 86_400 } ?? true
            if triggered == 0, settled, usage.windowDays >= minimumWindowDaysForNeverTriggered {
                out.append(finding(skill, .neverTriggered(days: usage.windowDays), InsightConfidence.ruleLikely))
            }
            let abandoned = usage.sessionsAbandoning[skill.usageKey] ?? 0
            if triggered >= minimumTriggersForAbandonment, Double(abandoned) >= Double(triggered) * abandonmentRatio {
                out.append(finding(skill, .oftenAbandoned(abandoned: abandoned, triggered: triggered), InsightConfidence.ruleLikely))
            }
        }
        for pair in overlapCandidates(skills) where pair.similarity >= InsightConfidence.overlapTextSimilarity {
            out.append(contentsOf: overlapFindings(pair.a, pair.b, confidence: InsightConfidence.ruleLikely, source: .rule))
        }
        return out
    }

    public struct Pair: Equatable, Sendable {
        public var a: SkillDiagnosticSubject
        public var b: SkillDiagnosticSubject
        public var similarity: Double
    }

    /// Pairs whose descriptions share enough words to be worth a look, most
    /// similar first.
    public static func overlapCandidates(_ skills: [SkillDiagnosticSubject]) -> [Pair] {
        let sets = skills.map { skill -> Set<String> in
            Set(InsightText.words((skill.description ?? "") + " " + skill.name, minimumLength: 3).filter { !stopWords.contains($0) })
        }
        var pairs: [Pair] = []
        for i in skills.indices {
            for j in skills.indices where j > i {
                let union = sets[i].union(sets[j]).count
                guard union >= 4 else { continue }
                let similarity = Double(sets[i].intersection(sets[j]).count) / Double(union)
                if similarity >= InsightConfidence.overlapCandidateSimilarity {
                    pairs.append(Pair(a: skills[i], b: skills[j], similarity: similarity))
                }
            }
        }
        return pairs.sorted { $0.similarity > $1.similarity }
    }

    /// The pairs a model is asked about: candidates the text rule did not
    /// already settle, capped.
    public static func modelPairs(_ skills: [SkillDiagnosticSubject]) -> [Pair] {
        Array(overlapCandidates(skills).filter { $0.similarity < InsightConfidence.overlapTextSimilarity }.prefix(maxModelPairs))
    }

    /// One Noul per pair: do the two descriptions answer the same requests?
    public static func overlapRequest(_ pairs: [Pair]) -> DecisionRequest {
        var state: [String: JSONValue] = [:]
        var questions: [DecisionQuestion] = []
        for (offset, pair) in pairs.enumerated() {
            let field = "pair\(offset)"
            state[field] = .object([
                "a": .object(["name": .string(pair.a.name), "description": .string(InsightText.excerpt(pair.a.description, limit: 700) ?? "")]),
                "b": .object(["name": .string(pair.b.name), "description": .string(InsightText.excerpt(pair.b.description, limit: 700) ?? "")]),
            ])
            questions.append(.noul(
                field,
                "`\(field).a` and `\(field).b` are two skills an AI coding agent chooses between by reading their descriptions. Would the same user request plausibly make the agent consider both, so that it could pick the wrong one?",
                criteria: NoulCriteria(
                    yes: "The descriptions cover the same kind of request; an agent could confuse them.",
                    no: "The descriptions cover clearly different requests."
                )
            ))
        }
        return DecisionRequest(state: .object(state), questions: questions)
    }

    public static func overlapFindings(from response: DecisionResponse, pairs: [Pair]) -> [SkillFinding] {
        var out: [SkillFinding] = []
        for (offset, pair) in pairs.enumerated() {
            guard let yes = response.noul("pair\(offset)"), yes >= InsightConfidence.overlapYes else { continue }
            out.append(contentsOf: overlapFindings(pair.a, pair.b, confidence: yes, source: .model))
        }
        return out
    }

    private static func overlapFindings(_ a: SkillDiagnosticSubject, _ b: SkillDiagnosticSubject, confidence: Double, source: InsightSource) -> [SkillFinding] {
        [
            SkillFinding(skillID: a.id, skillName: a.name, kind: .overlaps(otherName: b.name), confidence: confidence, source: source),
            SkillFinding(skillID: b.id, skillName: b.name, kind: .overlaps(otherName: a.name), confidence: confidence, source: source),
        ]
    }

    private static func finding(_ skill: SkillDiagnosticSubject, _ kind: SkillFinding.Kind, _ confidence: Double) -> SkillFinding {
        SkillFinding(skillID: skill.id, skillName: skill.name, kind: kind, confidence: confidence, source: .rule)
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "use", "when", "with", "this", "that", "from", "into", "your", "you", "are",
        "user", "users", "asks", "skill", "skills", "any", "all", "its", "can", "will", "not", "also", "such",
        "using", "used", "via", "about", "their", "them", "they", "what", "which", "need", "needs", "want",
    ]
}
