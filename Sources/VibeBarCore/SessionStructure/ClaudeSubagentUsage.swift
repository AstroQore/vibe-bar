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

    /// Bytes of agent transcripts one fold parses — those without a fresh
    /// sidecar row of their own — the same order as a background refresh's
    /// `batchByteBudget`. Past it the remaining transcripts are left for
    /// the next refresh: the ones parsed have their rows written, so each
    /// pass starts further on and the total converges. The first parse
    /// always goes ahead, so even a single larger transcript makes progress.
    static let foldParseByteBudget: Int64 = 192 * 1024 * 1024

    /// `SessionStats.subagentFoldSignature` of a fold that stopped at
    /// `foldParseByteBudget`: never a real signature, and always stale.
    public static let incompleteSignature: Int64 = -1

    /// How recently a main log must have been written for its agent folder
    /// to be checked for writes the row has not folded in. Workflow and
    /// background agents keep writing while the main thread waits; a session
    /// idle longer than this has no agent still running.
    static let recentWindow: TimeInterval = 6 * 60 * 60

    /// A stable digest of the agent transcripts and model-calls record a
    /// fold reads — each path with its size and modification time — so a
    /// file added, removed or grown changes it. `0` when there are none.
    /// FNV-1a, so it means the same in every process (it is stored).
    ///
    /// `truncatedTotal` is how many transcripts the session holds when that
    /// is more than the fold reads (`maxFiles`): a transcript added past the
    /// cut changes no file the fold reads, so the count goes into the digest
    /// — otherwise a fold at exactly `maxFiles` would never learn it had
    /// become a lower bound. Nil (the common case) leaves the digest what it
    /// always was, so rows stored before it stay fresh.
    static func signature(
        transcripts: [(url: URL, fingerprint: SessionFileFingerprint)],
        modelCalls: (url: URL, fingerprint: SessionFileFingerprint)?,
        truncatedTotal: Int? = nil
    ) -> Int64 {
        let files = transcripts + (modelCalls.map { [$0] } ?? [])
        guard !files.isEmpty || truncatedTotal != nil else { return 0 }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        func mix(_ value: Int64) {
            withUnsafeBytes(of: value.littleEndian) { mix($0) }
        }
        for file in files {
            mix(file.url.path.utf8)
            mix(0)
            mix(file.fingerprint.size)
            mix(file.fingerprint.mtimeNs)
        }
        if let truncatedTotal {
            mix("truncated".utf8)
            mix(0)
            mix(Int64(truncatedTotal))
        }
        let value = Int64(bitPattern: hash)
        // Keep clear of the two reserved values.
        return value == 0 || value == incompleteSignature ? 1 : value
    }

    /// The files a fold of `path` would read, with their fingerprints, and
    /// their signature; nil when `path` is not a main log. A directory
    /// listing per folder and one `stat` per file — bounded by `maxFiles`
    /// and `ClaudeSubagentFiles.maxWorkflowRuns`.
    ///
    /// `complete` is false when a folder on the way exists but could not be
    /// listed (`ClaudeSubagentFiles.transcriptListing`): the files are then
    /// the part that could be seen, and a fold of them is a lower bound to
    /// retry, like one with an unreadable transcript.
    static func snapshot(parentLog path: String) -> (
        transcripts: [(url: URL, fingerprint: SessionFileFingerprint)],
        modelCalls: (url: URL, fingerprint: SessionFileFingerprint)?,
        signature: Int64,
        truncated: Bool,
        complete: Bool
    )? {
        guard ClaudeSubagentFiles.directory(forParentLog: path) != nil else { return nil }
        let files = files(parentLog: path)
        let transcripts = files.transcripts.compactMap { url in
            SessionFileFingerprint.of(path: url.path).map { (url: url, fingerprint: $0) }
        }
        let calls = files.modelCalls.flatMap { url in
            SessionFileFingerprint.of(path: url.path).map { (url: url, fingerprint: $0) }
        }
        let digest = signature(transcripts: transcripts, modelCalls: calls,
                               truncatedTotal: files.truncated ? files.transcriptTotal : nil)
        return (transcripts, calls, digest, files.truncated, files.complete)
    }

    /// Whether a fresh row of the main log `path` (fresh by the main log's
    /// own fingerprint) still has to be folded again: its fold stopped at
    /// the byte budget, or — for a log written within `recentWindow` — the
    /// agent files changed since. Blocking when it has to look at the
    /// folder: call it off any actor the UI waits on.
    static func needsRefold(
        stats: SessionStats, parentLog path: String, fingerprint: SessionFileFingerprint, now: Date
    ) -> Bool {
        if stats.isIncompleteSubagentFold { return true }
        guard isRecent(fingerprint, now: now),
              let current = snapshot(parentLog: path)
        else { return false }
        // A folder that cannot be listed now hides files behind an unchanged
        // signature: fold again, so the total turns into a lower bound.
        return !current.complete || current.signature != (stats.subagentFoldSignature ?? 0)
    }

    static func isRecent(_ fingerprint: SessionFileFingerprint, now: Date) -> Bool {
        let modified = Date(timeIntervalSince1970: TimeInterval(fingerprint.mtimeNs) / 1_000_000_000)
        return now.timeIntervalSince(modified) < recentWindow
    }

    struct Part {
        var usage: SessionStructure.TokenUsage
        var modelUsage: [SessionModelUsage]
        var hasUnpriced: Bool
    }

    /// The session's agent transcripts and its model-calls record, when
    /// `path` is a main log (nil folder for an agent transcript itself).
    /// `truncated` when the session holds more transcripts than `maxFiles`
    /// (`transcriptTotal` of them): the rest are never read, so its total is
    /// a lower bound for good. `complete` is false when a folder on the way
    /// exists but could not be listed or examined.
    static func files(parentLog path: String) -> (
        transcripts: [URL], modelCalls: URL?, truncated: Bool, transcriptTotal: Int, complete: Bool
    ) {
        guard let directory = ClaudeSubagentFiles.directory(forParentLog: path) else { return ([], nil, false, 0, true) }
        // One set of rules for both: real directories level by level, no
        // link followed, regular files only.
        let listing = ClaudeSubagentFiles.transcriptListing(in: directory)
        let calls = ClaudeSubagentFiles.modelCallsListing(in: directory)
        let all = listing.transcripts
        let transcripts = all.prefix(maxFiles).map(\.url)
        return (Array(transcripts), calls.record, all.count > maxFiles, all.count,
                listing.complete && calls.complete)
    }

    static func part(_ stats: SessionStats) -> Part {
        Part(usage: stats.totalUsage, modelUsage: stats.modelUsage, hasUnpriced: stats.hasUnpricedUsage)
    }

    /// The model calls of one record file, priced the way the cost scanner
    /// prices them (it reads the file with the same function).
    /// `didRead` is false when the file could not be read — not the same as
    /// a record that holds no billed call.
    static func modelCallsPart(_ url: URL) -> (part: Part?, didRead: Bool) {
        let read = CostUsageScanner.parseClaudeModelCalls(file: url, cutoff: nil)
        let events = read.events
        guard !events.isEmpty else { return (nil, read.didRead) }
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
        return (Part(usage: total, modelUsage: ledger.modelUsage, hasUnpriced: ledger.hasUnpriced), read.didRead)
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
