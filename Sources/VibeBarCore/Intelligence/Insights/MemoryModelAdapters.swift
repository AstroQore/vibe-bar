import Foundation

/// The memory engine's decision seam, answered by the model layer.
///
/// Every call carries vault text, so every call is the `memoryNote` data
/// class under the `memory.judge` purpose, through `InsightModelClient` (the
/// application switch, its daily cap, the failure cool-down, then the
/// gateway's own gates). Whenever the model does not answer — off, not
/// permitted, over budget, failed, or not sure — the answer is
/// `MemoryRuleJudge`'s, so the engine behaves exactly as it does without a
/// model.
public struct ModelGatewayMemoryJudge: MemoryJudge {
    public static let textLimit = 1_200
    /// Why a save was dropped. Only ever returned to the calling agent as
    /// `memory.save`'s tool text (`MemoryMCPSurface`), never shown in the
    /// app and never written to the vault, so it stays English protocol
    /// text like every other MCP tool reply.
    public static let notWorthKeepingReason = "The decision model judged this not worth keeping as long-term memory."

    private let client: InsightModelClient
    private let isAvailable: @Sendable () -> Bool
    private let rules = MemoryRuleJudge()

    /// `isAvailable` is a cheap, synchronous read of the current settings
    /// (master switch, route, `memoryNote` permitted, application switch,
    /// privacy and demo mode). It decides `isModelBacked`, which the engine
    /// reads before it asks for a rerank or a domain check.
    public init(client: InsightModelClient, isAvailable: @escaping @Sendable () -> Bool) {
        self.client = client
        self.isAvailable = isAvailable
    }

    public var isModelBacked: Bool { isAvailable() }

    public func classify(_ text: String, hints: MemoryClassificationHints) async throws -> MemoryClassification {
        var result = try await rules.classify(text, hints: hints)
        guard isAvailable(), let excerpt = InsightText.excerpt(text, limit: Self.textLimit) else { return result }
        var questions: [DecisionQuestion] = [
            .choice("volatility", "How quickly will the fact in `note` go out of date?", options: [
                DecisionOption(MemoryVolatility.stable.rawValue, description: "Unlikely to change: a decision, a principle, a fixed fact."),
                DecisionOption(MemoryVolatility.slow.rawValue, description: "Changes over months: versions, owners, configuration."),
                DecisionOption(MemoryVolatility.volatile.rawValue, description: "Changes within days: status, current numbers, in-progress work."),
            ]),
            .noul("keep", "Is `note` a durable fact worth keeping in a long-term memory for future coding-agent sessions, rather than chatter, a transient status or a one-off detail?"),
        ]
        if hints.kind == nil {
            questions.append(.choice("kind", "What kind of note is `note`?", options: Self.kindOptions))
        }
        let request = DecisionRequest(state: .object(["note": .string(excerpt)]), questions: questions)
        guard let response = await client.decide(request, purpose: .memoryJudge).response else { return result }
        if let answer = response.choice("volatility"), answer.probability >= InsightConfidence.modelAnswer,
           let volatility = MemoryVolatility(rawValue: answer.option) {
            result.volatility = volatility
        }
        if hints.kind == nil, let answer = response.choice("kind"), answer.probability >= InsightConfidence.modelAnswer,
           let kind = MemoryNoteKind(rawValue: answer.option) {
            result.kind = kind
        }
        // Dropping a save needs a confident "no".
        if let keep = response.noul("keep"), keep <= 1 - InsightConfidence.overlapYes {
            result.worthKeeping = false
            result.reason = Self.notWorthKeepingReason
        }
        return result
    }

    public func relate(_ text: String, to neighbours: [MemoryJudgeCandidate]) async throws -> [MemoryRelation] {
        let fallback = try await rules.relate(text, to: neighbours)
        guard isAvailable(), !neighbours.isEmpty, let excerpt = InsightText.excerpt(text, limit: Self.textLimit) else { return fallback }
        let limited = Array(neighbours.prefix(8))
        var state: [String: JSONValue] = ["new": .string(excerpt)]
        var questions: [DecisionQuestion] = []
        for (offset, neighbour) in limited.enumerated() {
            let field = "n\(offset)"
            state[field] = .string(InsightText.excerpt(neighbour.title + "\n" + neighbour.text, limit: Self.textLimit) ?? neighbour.title)
            questions.append(.choice(field, "How does the new note `new` relate to the existing note `\(field)`?", options: [
                DecisionOption(MemoryRelation.same.rawValue, description: "They state the same fact."),
                DecisionOption(MemoryRelation.update.rawValue, description: "`new` is a newer version of the same fact."),
                DecisionOption(MemoryRelation.contradicts.rawValue, description: "They make incompatible claims."),
                DecisionOption(MemoryRelation.unrelated.rawValue, description: "They are about different things."),
            ]))
        }
        guard let response = await client.decide(DecisionRequest(state: .object(state), questions: questions), purpose: .memoryJudge).response else {
            return fallback
        }
        return neighbours.indices.map { index in
            guard index < limited.count,
                  let answer = response.choice("n\(index)"), answer.probability >= InsightConfidence.modelAnswer,
                  let relation = MemoryRelation(rawValue: answer.option)
            else { return index < fallback.count ? fallback[index] : .unrelated }
            return relation
        }
    }

    public func rerank(query: String, task: String?, candidates: [MemoryJudgeCandidate]) async throws -> [Double?] {
        let none: [Double?] = candidates.map { _ in nil }
        guard isAvailable(), !candidates.isEmpty,
              let queryExcerpt = InsightText.excerpt([query, task].compactMap { $0 }.joined(separator: " — "), limit: 400)
        else { return none }
        let limited = Array(candidates.prefix(20))
        var state: [String: JSONValue] = ["query": .string(queryExcerpt)]
        var questions: [DecisionQuestion] = []
        for (offset, candidate) in limited.enumerated() {
            let field = "c\(offset)"
            state[field] = .string(InsightText.excerpt(candidate.title + "\n" + candidate.text, limit: 600) ?? candidate.title)
            questions.append(.noul(field, "Does the memory note `\(field)` help answer or carry out `query`?"))
        }
        guard let response = await client.decide(DecisionRequest(state: .object(state), questions: questions), purpose: .memoryJudge).response else {
            return none
        }
        return candidates.indices.map { index in
            index < limited.count ? response.noul("c\(index)") : nil
        }
    }

    public func domainCheck(_ text: String, domains: [String]) async throws -> MemoryDomainVerdict {
        guard isAvailable(), !domains.isEmpty, domains.count < 200,
              let excerpt = InsightText.excerpt(text, limit: Self.textLimit)
        else { return .uncertain }
        let outside = "outside_all_domains"
        var options = domains.filter { $0 != outside }.map { DecisionOption($0) }
        options.append(DecisionOption(outside, description: "None of the listed domains."))
        let request = DecisionRequest(
            state: .object(["note": .string(excerpt)]),
            questions: [.choice("domain", "Which separately kept domain of the user's memory does `note` concern?", options: options)]
        )
        guard let answer = await client.decide(request, purpose: .memoryJudge).response?.choice("domain"),
              answer.probability >= InsightConfidence.modelAnswer
        else { return .uncertain }
        return answer.option == outside ? .outside : .domain(answer.option)
    }

    static let kindOptions: [DecisionOption] = [
        DecisionOption(MemoryNoteKind.fact.rawValue, description: "A fact about a system, project or tool."),
        DecisionOption(MemoryNoteKind.decision.rawValue, description: "A decision and its reason."),
        DecisionOption(MemoryNoteKind.incident.rawValue, description: "A failure and its root cause."),
        DecisionOption(MemoryNoteKind.runbook.rawValue, description: "Steps to carry out a task."),
        DecisionOption(MemoryNoteKind.preference.rawValue, description: "How the user likes things done."),
        DecisionOption(MemoryNoteKind.capability.rawValue, description: "What a tool or service can or cannot do."),
        DecisionOption(MemoryNoteKind.workstream.rawValue, description: "Ongoing work and what is left to do."),
        DecisionOption(MemoryNoteKind.reference.rawValue, description: "A pointer to where something is documented."),
    ]
}

/// The memory engine's embedding seam.
///
/// None of the wire protocols the model layer speaks today (`ModelWireProtocol`,
/// `DecisionProviderKind`) has an embedding endpoint the gateway can call, so
/// this embedder reports itself unsupported and the app does not install it:
/// the engine then keeps its lexical and graph stages, as documented for
/// "no embedder". It never fabricates a vector.
public struct ModelGatewayMemoryEmbedder: MemoryEmbedder {
    public struct Unavailable: Error, Equatable {}

    public init() {}

    /// Whether any configured endpoint can produce embeddings. `false` for
    /// every protocol this build speaks.
    public static func isSupported(_ settings: ModelEndpointSettings) -> Bool { false }

    public var modelIdentifier: String { "unavailable" }

    public func embed(_ texts: [String]) async throws -> [[Float]] {
        throw Unavailable()
    }
}
