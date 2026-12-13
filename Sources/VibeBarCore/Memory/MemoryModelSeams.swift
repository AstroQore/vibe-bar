import Foundation

// The engine's two model seams (`docs/memory-engine.md` § 14). They are
// narrow on purpose and owned here: the model-call layer implements them, and
// nothing in this folder knows which endpoint, provider or prompt sits
// behind one. Every method has a model-free default (`MemoryRuleJudge`, no
// embedder) that is the spec's "Without it" column, so the engine is complete
// without any model at all.
//
// Privacy contract for implementations: vault text — segregated domains
// included — is the `memoryNote` data class (§ 14). Whether it may leave the
// Mac at all is the implementation's gate to enforce, not the engine's.

/// A note as a judge sees it: enough to decide, nothing it does not need.
public struct MemoryJudgeCandidate: Hashable, Sendable {
    public let handle: String
    public let title: String
    public let kind: String?
    public let scope: String
    /// The chunk or body excerpt being judged.
    public let text: String

    public init(handle: String, title: String, kind: String?, scope: String, text: String) {
        self.handle = handle
        self.title = title
        self.kind = kind
        self.scope = scope
        self.text = text
    }
}

/// What the caller of `memory.save` already said.
public struct MemoryClassificationHints: Hashable, Sendable {
    public var kind: MemoryNoteKind?
    public var project: String?
    public var title: String?

    public init(kind: MemoryNoteKind? = nil, project: String? = nil, title: String? = nil) {
        self.kind = kind
        self.project = project
        self.title = title
    }
}

public struct MemoryClassification: Hashable, Sendable {
    public var kind: MemoryNoteKind
    public var scope: MemoryScope
    public var volatility: MemoryVolatility
    /// `false` drops the save with the judge's reason.
    public var worthKeeping: Bool
    public var reason: String?

    public init(kind: MemoryNoteKind, scope: MemoryScope, volatility: MemoryVolatility, worthKeeping: Bool = true, reason: String? = nil) {
        self.kind = kind
        self.scope = scope
        self.volatility = volatility
        self.worthKeeping = worthKeeping
        self.reason = reason
    }
}

/// How a new text relates to one existing note (§ 9 step 4).
public enum MemoryRelation: String, Sendable, Codable {
    case same
    case update
    case contradicts
    case unrelated
}

/// Which segregated domain new content concerns (§ 7). An explicit `scope`
/// from the caller always wins; `uncertain` falls back to the caller's or the
/// `cwd`'s attribution (it does not fail closed).
public enum MemoryDomainVerdict: Hashable, Sendable {
    case domain(String)
    case outside
    case uncertain
}

/// The decision-model seam: classify, relate, rerank, domain check.
public protocol MemoryJudge: Sendable {
    /// `true` when a real model answers. The engine words its replies
    /// ("held as a candidate because …") from this.
    var isModelBacked: Bool { get }

    func classify(_ text: String, hints: MemoryClassificationHints) async throws -> MemoryClassification

    /// One relation per neighbour, in the same order. A short array is
    /// padded with `.unrelated`.
    func relate(_ text: String, to neighbours: [MemoryJudgeCandidate]) async throws -> [MemoryRelation]

    /// A relevance score in 0...1 per candidate, in order; `nil` keeps the
    /// lexical order for that candidate. Candidates under
    /// `MemoryRetrievalOptions.judgeThreshold` are dropped.
    func rerank(query: String, task: String?, candidates: [MemoryJudgeCandidate]) async throws -> [Double?]

    /// Consulted only when the caller named no scope.
    func domainCheck(_ text: String, domains: [String]) async throws -> MemoryDomainVerdict
}

/// The embedding seam for the semantic stage. Vectors are compared by cosine.
public protocol MemoryEmbedder: Sendable {
    /// Stored beside each vector so a model change re-embeds instead of
    /// comparing incompatible spaces.
    var modelIdentifier: String { get }
    func embed(_ texts: [String]) async throws -> [[Float]]
}

/// The model-free judge: the "Without it" column of § 14.
///
/// - classify: the caller's arguments, with conservative defaults (`fact`,
///   `global` or `project:<slug>`, `slow`), always worth keeping;
/// - relate: `same` for an exact or near-exact text match, otherwise
///   an explicit polarity reversal, or `unrelated`; updates need judgement;
/// - rerank: keeps lexical order;
/// - domain check: `uncertain` — the caller's or the `cwd`'s attribution.
public struct MemoryRuleJudge: MemoryJudge {
    /// Character-trigram Jaccard similarity at or above which two
    /// normalised texts count as the same fact.
    public static let nearDuplicateThreshold = 0.9

    public init() {}

    public var isModelBacked: Bool { false }

    public func classify(_ text: String, hints: MemoryClassificationHints) async throws -> MemoryClassification {
        let scope: MemoryScope
        if let project = hints.project.map(MemoryVaultPaths.kebab), project != "note" {
            scope = .project(project)
        } else {
            scope = .global
        }
        return MemoryClassification(kind: hints.kind ?? .fact, scope: scope, volatility: .slow)
    }

    public func relate(_ text: String, to neighbours: [MemoryJudgeCandidate]) async throws -> [MemoryRelation] {
        neighbours.map { candidate in
            if Self.isExplicitConflict(text, candidate.text) { return .contradicts }
            return Self.isSameFact(text, candidate.text) ? .same : .unrelated
        }
    }

    public func rerank(query: String, task: String?, candidates: [MemoryJudgeCandidate]) async throws -> [Double?] {
        candidates.map { _ in nil }
    }

    public func domainCheck(_ text: String, domains: [String]) async throws -> MemoryDomainVerdict {
        .uncertain
    }

    // MARK: Matching

    private static let negation = try! NSRegularExpression(
        pattern: #"^(.+? (?:is|are|was|were|can|should|must|do|does|did|will|has|have)) not (.+)$"#
    )

    /// Only a single, explicit polarity reversal of the same assertion.
    /// Check before fuzzy deduplication so "not" cannot be averaged away.
    static func isExplicitConflict(_ lhs: String, _ rhs: String) -> Bool {
        func claim(_ text: String) -> (key: String, negative: Bool)? {
            var statement = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if statement.last == "." || statement.last == "。" { statement.removeLast() }
            // Restrict this to a single assertion, rather than a question
            // or a change to just one clause of a larger statement.
            guard !statement.contains(where: { $0.isNewline || ".?!;,。！？；，".contains($0) }) else { return nil }
            for (suffix, polarity) in [("已启用", false), ("已禁用", true)] where statement.hasSuffix(suffix) {
                let subject = normalise(String(statement.dropLast(suffix.count)))
                if !subject.isEmpty { return (subject + "已启用", polarity) }
            }
            let value = normalise(statement)
            for (suffix, polarity) in [(" is enabled", false), (" is disabled", true)] where value.hasSuffix(suffix) {
                return (String(value.dropLast(suffix.count)) + " is enabled", polarity)
            }
            if let match = negation.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
               let head = Range(match.range(at: 1), in: value), let tail = Range(match.range(at: 2), in: value) {
                return (String(value[head]) + " " + value[tail], true)
            }
            return (value, false)
        }

        guard let left = claim(lhs), let right = claim(rhs) else { return false }
        return left.key == right.key && left.negative != right.negative
    }

    /// Lowercased, punctuation dropped, whitespace collapsed.
    public static func normalise(_ text: String) -> String {
        var out = ""
        var lastSpace = true
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastSpace = false
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar) {
                if !lastSpace { out.append(" "); lastSpace = true }
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    public static func isSameFact(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalise(lhs)
        let b = normalise(rhs)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        // Near-exact only: lengths within 10 % of each other, then trigram
        // overlap. Containment of a short text in a long one is not "same".
        let longer = max(a.count, b.count)
        guard Double(min(a.count, b.count)) >= Double(longer) * 0.9 else { return false }
        return jaccard(trigrams(a), trigrams(b)) >= nearDuplicateThreshold
    }

    static func trigrams(_ text: String) -> Set<String> {
        let chars = Array(text)
        guard chars.count >= 3 else { return [text] }
        var result = Set<String>()
        for index in 0...(chars.count - 3) { result.insert(String(chars[index..<(index + 3)])) }
        return result
    }

    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        let union = a.union(b).count
        return union == 0 ? 0 : Double(a.intersection(b).count) / Double(union)
    }
}
