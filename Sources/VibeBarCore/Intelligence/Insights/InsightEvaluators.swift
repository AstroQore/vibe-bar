import Foundation

extension SessionFileFingerprint {
    var modifiedAt: Date { Date(timeIntervalSince1970: Double(mtimeNs) / 1_000_000_000) }
    var cacheToken: String { "\(mtimeNs):\(size)" }
}

// MARK: - Session status

/// Decides `SessionAttentionVerdict`s for a list of sessions, off the main
/// actor, reading as little as it can.
///
/// - A session the index last saw active long ago is `ended` without a stat.
/// - A log written within `SessionAttentionRules.runningWindow` is `running`
///   without a parse.
/// - Otherwise the session's structure is read (`signals`), once per log
///   fingerprint, and the rules decide. Only a verdict the rules mark
///   `needsModel` is put to the decision model, batched, and only through
///   `InsightModelClient` — which sends nothing while the application, the
///   model layer or the `sessionExcerpt` class is off.
public actor SessionAttentionEvaluator {
    public typealias Fingerprinter = @Sendable (String) -> SessionFileFingerprint?
    public typealias SignalReader = @Sendable (SessionSummary, TimeInterval) async -> SessionAttentionSignals?

    private struct Entry {
        var token: String
        var verdict: SessionAttentionVerdict
        /// The rules wanted a model and none answered yet.
        var awaitingModel: Bool
        var excerpt: String?
    }

    private let client: InsightModelClient?
    private let fingerprint: Fingerprinter
    private let signals: SignalReader
    private var cache: [String: Entry] = [:]

    public init(
        client: InsightModelClient?,
        fingerprint: @escaping Fingerprinter = { SessionFileFingerprint.of(path: $0) },
        signals: @escaping SignalReader
    ) {
        self.client = client
        self.fingerprint = fingerprint
        self.signals = signals
    }

    /// Verdicts by `SessionSummary.id`. A session whose log is gone has none.
    public func evaluate(_ summaries: [SessionSummary], now: Date) async -> [String: SessionAttentionVerdict] {
        var out: [String: SessionAttentionVerdict] = [:]
        var pending: [(id: String, excerpt: String)] = []
        var live = Set<String>()
        for summary in summaries {
            if Task.isCancelled { break }
            let id = summary.id
            if let last = summary.lastActiveAt, now.timeIntervalSince(last) > SessionAttentionRules.endedAfter * 2 {
                out[id] = SessionAttentionVerdict(state: .ended, confidence: InsightConfidence.ruleDefinite, source: .rule, turnIndex: nil)
                continue
            }
            guard let print = fingerprint(summary.sourcePath) else { continue }
            live.insert(id)
            let idle = max(0, now.timeIntervalSince(print.modifiedAt))
            if idle < SessionAttentionRules.runningWindow {
                out[id] = SessionAttentionVerdict(
                    state: .running, confidence: InsightConfidence.ruleDefinite, source: .rule,
                    turnIndex: cache[id]?.verdict.turnIndex
                )
                continue
            }
            if idle >= SessionAttentionRules.endedAfter {
                out[id] = cache[id]?.verdict.state == .error
                    ? cache[id]!.verdict
                    : SessionAttentionVerdict(state: .ended, confidence: InsightConfidence.ruleDefinite, source: .rule, turnIndex: cache[id]?.verdict.turnIndex)
                continue
            }
            let token = print.cacheToken
            if let entry = cache[id], entry.token == token {
                out[id] = entry.verdict
                if entry.awaitingModel, let excerpt = entry.excerpt { pending.append((id, excerpt)) }
                continue
            }
            let read = await signals(summary, idle)
                ?? SessionAttentionSignals(lastTurnIndex: nil, lastTurnStatus: nil, secondsSinceWrite: idle)
            let outcome = SessionAttentionRules.classify(read)
            let excerpt = outcome.needsModel
                ? InsightText.excerpt(read.lastMessageTail, limit: SessionAttentionRules.excerptLimit, keep: .tail)
                : nil
            cache[id] = Entry(token: token, verdict: outcome.verdict, awaitingModel: excerpt != nil, excerpt: excerpt)
            out[id] = outcome.verdict
            if let excerpt { pending.append((id, excerpt)) }
        }
        // Forget sessions no longer asked about, so the cache stays the
        // size of the list.
        cache = cache.filter { live.contains($0.key) }
        guard !pending.isEmpty, let client, await client.skipReason(for: .sessionStatus) == nil else { return out }
        var start = 0
        while start < pending.count, !Task.isCancelled {
            let batch = Array(pending[start..<min(pending.count, start + SessionAttentionModel.batchSize)])
            start += batch.count
            let request = SessionAttentionModel.request(for: batch.map { SessionAttentionModel.Item(id: $0.id, excerpt: $0.excerpt) })
            guard let response = await client.decide(request, purpose: .sessionStatus).response else { break }
            for (index, item) in batch.enumerated() {
                guard var entry = cache[item.id] else { continue }
                entry.verdict = SessionAttentionModel.apply(response, index: index, to: entry.verdict)
                entry.awaitingModel = false
                entry.excerpt = nil
                cache[item.id] = entry
                out[item.id] = entry.verdict
            }
        }
        return out
    }
}

// MARK: - Work categories

/// Categorises sessions from their metadata, with the verdicts cached in
/// `session_insights.json` per log fingerprint: a session is judged again
/// only when its log changed. Rules answer first and always; the model is
/// asked, in batches, for sessions it has not seen at this fingerprint.
public actor SessionWorkCategoryEvaluator {
    private let client: InsightModelClient?
    private let store: SessionInsightStore

    public init(client: InsightModelClient?, store: SessionInsightStore) {
        self.client = client
        self.store = store
    }

    public func categorize(_ items: [SessionWorkMetadata], now: Date) async -> [String: SessionWorkCategoryVerdict] {
        let cached = await store.snapshot().workCategories
        var out: [String: SessionWorkCategoryVerdict] = [:]
        var fresh: [String: SessionWorkCategoryVerdict] = [:]
        var askModel: [SessionWorkMetadata] = []
        for item in items {
            if let hit = cached[item.key], hit.fingerprint == item.fingerprint {
                out[item.key] = hit
                if hit.source == .rule, !hit.modelChecked { askModel.append(item) }
                continue
            }
            let verdict = SessionWorkCategoryRules.classify(item, now: now)
            out[item.key] = verdict
            fresh[item.key] = verdict
            askModel.append(item)
        }
        if !askModel.isEmpty, let client, await client.skipReason(for: .workCategory) == nil {
            var start = 0
            while start < askModel.count, !Task.isCancelled {
                let batch = Array(askModel[start..<min(askModel.count, start + SessionWorkCategoryModel.batchSize)])
                start += batch.count
                guard let response = await client.decide(SessionWorkCategoryModel.request(for: batch), purpose: .workCategory).response else {
                    break
                }
                for (index, item) in batch.enumerated() {
                    guard var verdict = out[item.key] else { continue }
                    verdict = SessionWorkCategoryModel.apply(response, index: index, to: verdict)
                    verdict.modelChecked = true
                    verdict.decidedAt = now
                    out[item.key] = verdict
                    fresh[item.key] = verdict
                }
            }
        }
        if !fresh.isEmpty {
            let changes = fresh
            await store.update { state in
                for (key, verdict) in changes { state.workCategories[key] = verdict }
            }
        }
        return out
    }
}

// MARK: - Project attribution

public enum ProjectAttributionRunner {
    /// Suggestions for sessions started outside any project. Rules first;
    /// the model is asked only about sessions the rules could not settle,
    /// and only among a handful of candidates.
    public static func suggest(
        _ evidence: [ProjectAttributionEvidence],
        candidates: [ProjectCandidate],
        client: InsightModelClient?,
        homeDirectory: String
    ) async -> [ProjectAttributionSuggestion] {
        guard !candidates.isEmpty else { return [] }
        var out: [ProjectAttributionSuggestion] = []
        var unsettled: [ProjectAttributionModel.Item] = []
        for item in evidence {
            switch ProjectAttributionRules.classify(item, candidates: candidates) {
            case let .suggestion(suggestion):
                out.append(suggestion)
            case let .ambiguous(narrowed):
                unsettled.append(ProjectAttributionModel.Item(evidence: item, candidates: narrowed))
            case .noEvidence:
                // Nothing to go on but a title: worth a question only when
                // there is a title or a path to read.
                if item.title?.isEmpty == false || !item.mentionedPaths.isEmpty {
                    unsettled.append(ProjectAttributionModel.Item(evidence: item, candidates: candidates))
                }
            }
        }
        guard !unsettled.isEmpty, let client, await client.skipReason(for: .projectAttribution) == nil else { return out }
        var start = 0
        while start < unsettled.count, !Task.isCancelled {
            let batch = Array(unsettled[start..<min(unsettled.count, start + ProjectAttributionModel.batchSize)])
            start += batch.count
            let request = ProjectAttributionModel.request(for: batch, homeDirectory: homeDirectory)
            guard let response = await client.decide(request, purpose: .projectAttribution).response else { break }
            for (index, item) in batch.enumerated() {
                if let suggestion = ProjectAttributionModel.suggestion(from: response, index: index, item: item, homeDirectory: homeDirectory) {
                    out.append(suggestion)
                }
            }
        }
        return out
    }
}

// MARK: - Skill diagnostics

public enum SkillDiagnosticsRunner {
    /// Rule findings always; overlap findings from the model for the pairs
    /// the text rule left open, when the model may be asked.
    public static func run(
        skills: [SkillDiagnosticSubject],
        usage: SkillUsageFacts?,
        client: InsightModelClient?,
        now: Date
    ) async -> [SkillFinding] {
        var findings = SkillDiagnostics.ruleFindings(skills: skills, usage: usage, now: now)
        let pairs = SkillDiagnostics.modelPairs(skills)
        if !pairs.isEmpty, let client, await client.skipReason(for: .skillOverlap) == nil {
            let response = await client.decide(SkillDiagnostics.overlapRequest(pairs), purpose: .skillOverlap).response
            if let response { findings += SkillDiagnostics.overlapFindings(from: response, pairs: pairs) }
        }
        var seen = Set<String>()
        return findings.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Reading signals

extension SessionAttentionSignals {
    /// Reads a session's status signals through `structure`: the whole
    /// structure for a log under the full-parse limit, otherwise the outline
    /// plus the last turn's own byte window. `nil` for a provider the
    /// structure parsers do not read.
    public static func read(
        _ summary: SessionSummary,
        secondsSinceWrite: TimeInterval,
        structure: SessionStructureService
    ) async -> SessionAttentionSignals? {
        guard SessionStructureService.supports(summary.provider),
              let parsed = await structure.structure(for: summary, detail: .full),
              !parsed.turns.isEmpty
        else { return nil }
        var last = parsed.turns[parsed.turns.count - 1]
        if parsed.detail == .outline, let full = await structure.turn(at: parsed.turns.count - 1, for: summary) {
            last = full
        }
        return SessionAttentionSignals(structure: parsed, lastTurn: last, secondsSinceWrite: secondsSinceWrite)
    }
}
