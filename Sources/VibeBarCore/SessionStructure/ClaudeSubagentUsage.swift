import Foundation

/// The usage a Claude Code session spends outside its own log: its agent
/// transcripts (`subagents/agent-*.jsonl`, a Workflow run's
/// `subagents/workflows/wf_*/agent-*.jsonl`) and the model calls it makes
/// outside any conversation (`subagents/model-calls/calls.jsonl.record`).
///
/// The usage ledger counts all of them under the session's id, and inline
/// sidechains have always counted in `SessionStats.totalUsage` (with
/// `sidechainUsage` saying how much of it they were). File-based agents are
/// the same work written elsewhere, so their usage folds in the same way:
/// `totalUsage`, `totalTokens`, `modelUsage` and the estimated cost then
/// read on the ledger's basis, and `sidechainUsage` is the part spent off
/// the main thread. Turns and step counts stay the main log's own.
enum ClaudeSubagentUsage {
    /// Transcript files folded per session.
    static let maxFiles = 4_096

    struct Part {
        var usage: SessionStructure.TokenUsage
        var modelUsage: [SessionModelUsage]
        var hasUnpriced: Bool
    }

    /// The session's agent transcripts and its model-calls record, when
    /// `path` is a main log (nil folder for an agent transcript itself).
    static func files(parentLog path: String) -> (transcripts: [URL], modelCalls: URL?) {
        guard let directory = ClaudeSubagentFiles.directory(forParentLog: path) else { return ([], nil) }
        let transcripts = ClaudeSubagentFiles.transcripts(in: directory).prefix(maxFiles).map(\.url)
        let calls = directory
            .appendingPathComponent("model-calls", isDirectory: true)
            .appendingPathComponent("calls.jsonl.record")
        let callsIsFile = (try? FileManager.default.attributesOfItem(atPath: calls.path))?[.type] as? FileAttributeType == .typeRegular
        return (Array(transcripts), callsIsFile ? calls : nil)
    }

    static func part(_ stats: SessionStats) -> Part {
        Part(usage: stats.totalUsage, modelUsage: stats.modelUsage, hasUnpriced: stats.hasUnpricedUsage)
    }

    /// The model calls of one record file, priced the way the cost scanner
    /// prices them (it reads the file with the same function).
    static func modelCallsPart(_ url: URL) -> Part? {
        let events = CostUsageScanner.parseClaudeModelCalls(file: url, cutoff: nil).events
        guard !events.isEmpty else { return nil }
        let pricing = CostPricingContext()
        var ledger = SessionModelLedger()
        var total = SessionStructure.TokenUsage.zero
        for event in events {
            let cacheWrite = max(0, event.cacheCreation ?? 0)
            let usage = SessionStructure.TokenUsage(
                input: max(0, event.input),
                cacheWrite: cacheWrite,
                cacheRead: max(0, event.cache - cacheWrite),
                output: max(0, event.output)
            )
            let tier = event.serviceTier
            let cost = pricing.claudeEntry(for: event.model).map {
                CostUsagePricing.claudeCostUSD(
                    pricing: $0,
                    inputTokens: usage.input,
                    cacheReadInputTokens: usage.cacheRead,
                    cacheCreationInputTokens: usage.cacheWrite,
                    outputTokens: usage.output,
                    isFast: tier == "fast" || tier == "priority",
                    cacheCreation1hInputTokens: event.cacheCreation1h ?? 0
                )
            }
            ledger.add(model: event.model, usage: usage, cost: cost)
            total += usage
        }
        return Part(usage: total, modelUsage: ledger.modelUsage, hasUnpriced: ledger.hasUnpriced)
    }

    /// `stats` with `parts` folded in (see the type's note).
    static func fold(_ parts: [Part], into stats: inout SessionStats) {
        let parts = parts.filter { !$0.usage.isZero }
        guard !parts.isEmpty else { return }
        var ledger = SessionModelLedger()
        func merge(_ usage: [SessionModelUsage]) {
            for entry in usage {
                ledger.merge(model: entry.model, usage: entry.usage, cost: entry.costUSD ?? 0,
                             priced: entry.costUSD != nil, unpriced: entry.costUSD == nil)
            }
        }
        merge(stats.modelUsage)
        var models = Set(stats.models)
        for part in parts {
            merge(part.modelUsage)
            stats.totalUsage += part.usage
            stats.totalTokens += part.usage.total
            stats.sidechainUsage += part.usage
            stats.hasUnpricedUsage = stats.hasUnpricedUsage || part.hasUnpriced
            for entry in part.modelUsage where entry.model != "unknown" { models.insert(entry.model) }
        }
        stats.modelUsage = ledger.modelUsage
        stats.estimatedCostUSD = ledger.totalCost
        stats.models = models.sorted()
        if stats.usageSource == .none { stats.usageSource = .summedMessages }
    }
}
