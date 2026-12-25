import Foundation

/// One model's share of a session's ledger rows
/// (`UsageEventLedger.sessionModelUsage`).
public struct UsageLedgerSessionModelUsage: Sendable, Hashable {
    public var model: String
    public var requests: Int
    public var firstAt: Date
    public var lastAt: Date
    public var tokens: UsageTokenSplit
    public var costMicros: Int64
    /// Rows the ledger could not price.
    public var unpriced: Int

    public init(
        model: String,
        requests: Int,
        firstAt: Date,
        lastAt: Date,
        tokens: UsageTokenSplit,
        costMicros: Int64,
        unpriced: Int
    ) {
        self.model = model
        self.requests = requests
        self.firstAt = firstAt
        self.lastAt = lastAt
        self.tokens = tokens
        self.costMicros = costMicros
        self.unpriced = unpriced
    }
}

/// The masthead facts for a session the turn view cannot read, as a
/// `SessionStats` — so the meta strip, the export header and the title
/// read them exactly as they read a parsed Codex or Claude session.
///
/// Today that is AntiGravity: prompt and tool-call counts and the step
/// times from the conversation database (`AntigravitySessionFactsReader`),
/// models, tokens and cost from the usage ledger's rows for the
/// conversation id — the numbers the Usage page shows — and, when the
/// ledger has none yet, the database's own request totals, unpriced.
///
/// Read once per selection off the main actor and cached by the files'
/// fingerprints and the ledger's content revision, so going back to a
/// session costs a `stat` and a dictionary lookup.
public actor SessionDetailStatsService {
    public typealias LedgerUsage = @Sendable (ToolType, String) async -> [UsageLedgerSessionModelUsage]
    public typealias LedgerRevision = @Sendable () async -> UInt64

    private struct Key: Hashable {
        var path: String
        var database: SessionFileFingerprint?
        var journal: SessionFileFingerprint?
        var revision: UInt64
    }

    private let ledgerUsage: LedgerUsage?
    private let ledgerRevision: LedgerRevision?
    private let resolveModel: @Sendable (String) -> String
    private let readFacts: @Sendable (URL) -> AntigravitySessionFacts?
    private var cache: [String: (key: Key, stats: SessionStats?)] = [:]
    private var order: [String] = []
    private let capacity = 64

    public init(
        ledgerUsage: LedgerUsage?,
        ledgerRevision: LedgerRevision?,
        resolveModel: @escaping @Sendable (String) -> String = { $0 },
        readFacts: @escaping @Sendable (URL) -> AntigravitySessionFacts? = { AntigravitySessionFactsReader.read(at: $0) }
    ) {
        self.ledgerUsage = ledgerUsage
        self.ledgerRevision = ledgerRevision
        self.resolveModel = resolveModel
        self.readFacts = readFacts
    }

    /// The app's: the shared ledger (when it opened), AntiGravity's learned
    /// model labels from the real home.
    public static func live(ledger: UsageEventLedger?) -> SessionDetailStatsService {
        SessionDetailStatsService(
            ledgerUsage: ledger.map { ledger in
                { tool, id in (try? await ledger.sessionModelUsage(tool: tool, sessionID: id)) ?? [] }
            },
            ledgerRevision: ledger.map { ledger in { await ledger.contentRevision() } },
            resolveModel: { id in AntigravityModelLabelStore.load().resolve(id) }
        )
    }

    public static func supports(_ summary: SessionSummary) -> Bool {
        summary.provider == .antigravity ||
            (summary.provider == .cursor && (summary.providerVariant == "grok-host:active" ||
                                             summary.providerVariant == "grok-host:archived"))
    }

    public func stats(for summary: SessionSummary) async -> SessionStats? {
        guard Self.supports(summary) else { return nil }
        if summary.provider == .cursor {
            // The index already carries the daemon conversation ID. No
            // transcript or session database is needed for this join.
            let rows = await ledgerUsage?(.grok, summary.sessionID) ?? []
            return Self.joinStats(summary: summary, facts: nil, ledger: rows, resolveModel: { $0 })
        }
        let path = summary.sourcePath
        let revision = await ledgerRevision?() ?? 0
        let key = await Task.detached(priority: .userInitiated) {
            Key(
                path: path,
                database: SessionFileFingerprint.of(path: path),
                journal: SessionFileFingerprint.of(path: path + "-wal"),
                revision: revision
            )
        }.value
        if let cached = cache[path], cached.key == key { return cached.stats }

        let readFacts = self.readFacts
        let facts = await Task.detached(priority: .userInitiated) {
            readFacts(URL(fileURLWithPath: path))
        }.value
        guard !Task.isCancelled else { return nil }
        let ledgerRows = await ledgerUsage?(.antigravity, summary.sessionID) ?? []
        guard !Task.isCancelled else { return nil }
        let stats = Self.antigravityStats(
            summary: summary, facts: facts, ledger: ledgerRows, resolveModel: resolveModel
        )
        // A database that would not open (a busy lock, a WAL race) is
        // retried on the next selection rather than remembered as empty.
        // A `.pb` snapshot has no database to read, so its answer stands.
        if facts != nil || !Self.hasDatabase(path) {
            remember(path, key: key, stats: stats)
        } else {
            forget(path)
        }
        return stats
    }

    static func hasDatabase(_ path: String) -> Bool {
        URL(fileURLWithPath: path).pathExtension == "db"
    }

    private func forget(_ path: String) {
        guard cache.removeValue(forKey: path) != nil else { return }
        order.removeAll { $0 == path }
    }

    private func remember(_ path: String, key: Key, stats: SessionStats?) {
        if cache[path] == nil {
            order.append(path)
            if order.count > capacity {
                cache[order.removeFirst()] = nil
            }
        }
        cache[path] = (key, stats)
    }

    /// The pure join, for tests. `nil` when neither source knew anything.
    public static func antigravityStats(
        summary: SessionSummary,
        facts: AntigravitySessionFacts?,
        ledger: [UsageLedgerSessionModelUsage],
        resolveModel: (String) -> String = { $0 }
    ) -> SessionStats? {
        joinStats(summary: summary, facts: facts, ledger: ledger, resolveModel: resolveModel)
    }

    private static func joinStats(
        summary: SessionSummary, facts: AntigravitySessionFacts?,
        ledger: [UsageLedgerSessionModelUsage], resolveModel: (String) -> String
    ) -> SessionStats? {
        guard facts != nil || !ledger.isEmpty else { return nil }
        var stats = SessionStats()
        stats.kind = SessionThreadTree.fallbackKind(for: summary) ?? .interactive
        stats.cwd = summary.projectDir
        if let facts {
            stats.promptCount = facts.promptCount
            stats.turnCount = facts.promptCount
            stats.toolCallCount = facts.toolCallCount
            stats.commandCount = facts.commandCount
            stats.failedToolCount = facts.failedToolCount
        } else {
            // Unknown, not zero: the strip leaves the chips out.
            stats.stepCountsUnavailable = true
        }

        if !ledger.isEmpty {
            var total = SessionStructure.TokenUsage.zero
            var cost: Int64 = 0
            var priced = false
            var unpriced = false
            stats.modelUsage = ledger.map { row in
                let usage = SessionStructure.TokenUsage(
                    input: Int(row.tokens.input),
                    cacheWrite: Int(row.tokens.cacheWrite),
                    cacheRead: Int(row.tokens.cacheRead),
                    output: Int(row.tokens.output)
                )
                total = total + usage
                let rowPriced = row.requests > row.unpriced
                if rowPriced { cost += row.costMicros; priced = true }
                if row.unpriced > 0 { unpriced = true }
                return SessionModelUsage(
                    model: row.model,
                    usage: usage,
                    costUSD: rowPriced ? Double(row.costMicros) / 1_000_000 : nil
                )
            }
            stats.models = Array(Set(ledger.map(\.model))).sorted()
            stats.totalUsage = total
            stats.totalTokens = total.total
            stats.usageSource = .usageLedger
            stats.estimatedCostUSD = priced ? Double(cost) / 1_000_000 : nil
            stats.hasUnpricedUsage = unpriced
        } else if let facts, !facts.requestUsage.isZero {
            // Not scanned yet: the database's own counts, without a price
            // rather than with a guessed one.
            stats.totalUsage = facts.requestUsage
            stats.totalTokens = facts.requestUsage.total
            stats.usageSource = .summedMessages
            stats.hasUnpricedUsage = true
            stats.models = Array(Set(facts.requestModels.map(resolveModel))).sorted()
        }
        if stats.models.isEmpty, let model = summary.model, !model.isEmpty {
            stats.models = [resolveModel(model)]
        }

        // The steps' own times: the model requests (the row's dates) start
        // after the prompt and end before the last tool result.
        let starts = [facts?.firstStepAt, summary.createdAt, ledger.map(\.firstAt).min()].compactMap { $0 }
        let ends = [facts?.lastStepAt, summary.lastActiveAt, ledger.map(\.lastAt).max()].compactMap { $0 }
        stats.startedAt = starts.min()
        stats.endedAt = ends.max()
        if let start = stats.startedAt, let end = stats.endedAt, end >= start {
            stats.durationMs = Int(end.timeIntervalSince(start) * 1000)
        }
        return stats
    }
}

/// The masthead's model chips. Stats keep the provider's own labels — the
/// ledger and pricing match on them — and only the shown name is made
/// canonical (`UsageModelNaming.canonicalDisplayName`), so a learned
/// AntiGravity label reads `gemini-3.5-flash-high` here as on every other
/// usage surface. Two labels that canonicalize alike make one chip.
public enum SessionModelChips {
    public static func entries(_ models: [String]) -> [(raw: String, display: String)] {
        var seen: Set<String> = []
        var out: [(raw: String, display: String)] = []
        for raw in models {
            let display = UsageModelNaming.canonicalDisplayName(raw)
            guard seen.insert(display).inserted else { continue }
            out.append((raw, display))
        }
        return out
    }
}
