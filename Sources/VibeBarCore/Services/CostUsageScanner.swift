import Foundation
import VibeBarLocalKit
import SQLite3
import AgentSessionKit

/// Scans local CLI session JSONL logs to compute per-tool cost / token usage
/// across multiple windows (today / 7d / 30d / all-time) plus a per-day history
/// and a weekday × hour heatmap.
///
/// Codex: `~/.codex/sessions/**/*.jsonl` (or `.jsonl.zst` once Codex has
/// compressed a week-idle rollout) + `~/.codex/archived_sessions/`.
///   Each `token_count` is read as one request: its `last_token_usage` when
///   present, otherwise the growth of the `total_token_usage` counter over
///   the previous snapshot in the SAME file. The counter belongs to the
///   thread, not the file, so it is never taken as a delta on its own when
///   the request's own usage is there (see `CodexUsageTracker`).
///
/// Claude: `~/.claude/projects/**/*.jsonl` (also `~/.config/claude/projects`).
///   Each assistant message has `message.usage`; we sum per-message and bucket
///   by message timestamp.
public enum CostUsageScanner {
    /// - Parameter eventSink: Optional receiver for the per-request events
    ///   behind the returned snapshot. One batch is emitted per source file,
    ///   for cache-reused files as well as freshly parsed ones, so a sink
    ///   attached to an empty store backfills from a warm scan cache on its
    ///   first pass. Each event carries the same cost the aggregator used,
    ///   converted once to `Int64` micro-USD (`nil` when unpriceable). When
    ///   the sink is `nil` the scan behaves exactly as before.
    public static func scan(
        tool: ToolType,
        homeDirectory: String = RealHomeDirectory.path,
        now: Date = Date(),
        retentionDays: Int? = nil,
        eventSink: (any CostUsageEventSink)? = nil,
        historyStore: CostHistoryStore? = nil
    ) async -> CostSnapshot? {
        let snapshot = await scanTool(
            tool: tool, homeDirectory: homeDirectory, now: now,
            retentionDays: retentionDays, eventSink: eventSink, historyStore: historyStore
        )
        // Live coverage drives capacity readiness. A destructive rollup or
        // history correction also needs surviving historical evidence.
        if snapshot == nil, tool == .codex || tool == .claude {
            SafeLog.warn("Usage scan could not complete cross-file deduplication for \(tool.rawValue)")
        }
        if snapshot != nil || tool == .codex || tool == .claude || tool == .gemini {
            let coverage = snapshot?.scanCoverage
            let complete = coverage?.isComplete == true && !Task.isCancelled
            if let ledger = eventSink as? UsageEventLedger {
                let liveSourcesComplete = (coverage?.liveSourcesComplete ?? coverage?.isComplete) == true
                await ledger.scanPassFinished(tool: tool, complete: liveSourcesComplete && !Task.isCancelled,
                                              allowsHistoryReplacement: complete)
            } else {
                await eventSink?.scanPassFinished(tool: tool, complete: complete)
            }
        }
        return snapshot
    }

    private static func scanTool(
        tool: ToolType,
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        eventSink: (any CostUsageEventSink)?, historyStore: CostHistoryStore?
    ) async -> CostSnapshot? {
        // One pricing snapshot for the whole pass — see `CostPricingContext`.
        let pricing = CostPricingContext()
        switch tool {
        case .codex:
            return await scanCodex(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .claude:
            return await scanClaude(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .gemini:
            return await scanGemini(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .grok:
            return await scanGrok(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .antigravity:
            return await scanAntigravity(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink, historyStore: historyStore)
        case .muse:
            return await scanMuse(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .devin:
            return await scanDevin(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .mistralVibe:
            return await scanMistralVibe(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .noQuotaHarness:
            return await scanNoQuotaHarnesses(homeDirectory: homeDirectory, now: now, retentionDays: retentionDays, pricing: pricing, eventSink: eventSink)
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .cursor, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp:
            // Misc providers don't expose token-level cost data through
            // any documented public protocol. The cost-history pipeline
            // is gated by `tool.supportsTokenCost` upstream. Returning
            // `nil` here is a defensive belt: anything that does call
            // us by accident gets an empty snapshot, not a crash.
            return nil
        }
    }

    // MARK: - Codex

    private static func scanCodex(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot? {
        let roots = [
            URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex/sessions"),
            URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex/archived_sessions")
        ]
        // A tree that could not be listed in full makes the pass incomplete:
        // the rollouts it hid were not read, however well the rest went.
        var discovery = DiscoveryOutcome()
        let discovered = preferringPlainRollouts(roots.flatMap {
            collectJSONL(under: $0, includingCompressed: true, discovery: &discovery)
        })
        var aggregator = CostAggregator(tool: .codex, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .codex, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let projection = UsageIdentityProjection(.codex, now: now)
        // A cache cooked by an older rollout parser is replayed by nothing:
        // every file is re-read once. The old entries stay in place until
        // each file is re-stored, so the tier lookup below still sees them.
        let shouldReparseRollouts = cache.codexParserVersion != codexParserVersion
        // Whether every rollout was read this pass. It decides both the
        // parser-version stamp and `CostScanCoverage.isComplete`, so the
        // cost history's one-time correction waits on the same evidence.
        let files = discovered.map { (file: $0, fingerprint: fileFingerprint($0)) }
            .sorted { lhs, rhs in
                let l = lhs.fingerprint.0, r = rhs.fingerprint.0
                return l == r ? lhs.file.path < rhs.file.path : l > r
            }
        var allRolloutsRead = discovery.isComplete
        var checkpoint = ContinuousClock.now
        var seen: CostUsageScanScratch?
        var deduplicationFailed = false
        // A copied response can occur in multiple restored rollouts.
        // The ledger retains source evidence; totals count each native ID once.
        func firstObservation(_ event: CostUsageScanCache.ParsedEvent) -> Bool {
            guard let identity = event.nativeIdentity else { return true }
            guard !deduplicationFailed else { return false }
            if seen == nil { seen = CostUsageScanScratch(claude: false) }
            guard let inserted = seen?.record(harness: event.harness ?? .codex, identity: identity) else {
                deduplicationFailed = true
                return false
            }
            return inserted
        }
        // An auto-review response logged by its parent and by its own
        // rollout is one request, whichever harness each file names — and
        // the copies can disagree (the parent's copy takes the parent's tier
        // and its own line's time). The ledger keeps one by a fixed rule
        // (`UsageEventLedger.insertEventSQL`, `r:` keys): the guardian's own
        // copy over the parent's, then the smaller source. Counting the
        // first copy this pass happens to meet would make the snapshot
        // depend on which rollout was written last, so the copies are held
        // until every file is read and the ledger's winner is counted.
        var guardianCopies: [[String]: CodexGuardianCopy] = [:]
        func count(_ event: CostUsageScanCache.ParsedEvent, costUSD: Double, source: String) {
            if event.pathRole != nil, let identity = event.nativeIdentity {
                let candidate = CodexGuardianCopy(event: event, costUSD: costUSD, source: source)
                let key = [identity.kind] + identity.ids
                if let current = guardianCopies[key], !candidate.outranks(current) { return }
                guardianCopies[key] = candidate
                return
            }
            guard firstObservation(event) else { return }
            aggregator.add(at: event.date, model: event.model, input: event.input,
                           output: event.output, cache: event.cache, costUSD: costUSD)
        }
        func countingGuardianCopies(_ aggregator: CostAggregator) -> CostAggregator {
            var aggregator = aggregator
            for copy in guardianCopies.values {
                aggregator.add(at: copy.event.date, model: copy.event.model, input: copy.event.input,
                               output: copy.event.output, cache: copy.event.cache, costUSD: copy.costUSD)
            }
            return aggregator
        }
        var coverage = ScanCoverageRecorder(now: now)

        for (file, fingerprint) in files {
            if checkpoint.duration(to: .now) >= .seconds(75), !Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .codex)
                checkpoint = .now
            }
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .codex)
                var partial = countingGuardianCopies(aggregator).snapshot(jsonlFilesFound: files.count)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            let (mtime, size) = fingerprint
            // The cache identity is the rollout, not its current file name:
            // Codex renames a week-idle rollout to `.jsonl.zst`, and a scan
            // that keyed on the raw path would lose the tiers it had assigned
            // to that rollout's requests and reprice them at today's config.
            let canonicalPath = CodexRolloutFile.canonicalPath(file.path)
            let cacheKey = codexScanCacheKey(file)
            // Keep the ledger and guardian tie-break keys compatible with
            // previous builds. Only the cache adopts the rollout identity.
            let sourceKey = CostUsageScanCache.entryKey(for: canonicalPath)
            let cached = cache.reusableEntry(for: cacheKey, mtime: mtime, size: size, projection: projection)
            let previous = cached == nil && cacheKey != canonicalPath
                ? cache.reusableEntry(for: canonicalPath, mtime: mtime, size: size, projection: projection) : nil
            if let entry = cached ?? previous, !shouldReparseRollouts || entry.rolloutVersion == codexParserVersion {
                let priced: [PricedUsageEvent] = autoreleasepool {
                    let retained = retainedEvents(entry.events, cutoff: cutoff)
                    if previous != nil || retained.count != entry.events.count {
                        cache.store(retained, for: cacheKey, mtime: mtime, size: size,
                                    usageParserVersion: entry.usageParserVersion, rolloutVersion: codexParserVersion)
                    }
                    var priced: [PricedUsageEvent] = []
                    priced.reserveCapacity(eventSink == nil ? 0 : retained.count)
                    for event in retained {
                        let optionalCost = costUSDIfPriceable(
                            tool: .codex, event: event, pricing: pricing
                        )
                        let cost = optionalCost ?? 0
                        if eventSink != nil {
                            priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                        }
                        count(event, costUSD: cost, source: sourceKey)
                    }
                    return priced
                }
                guard !deduplicationFailed else { return nil }
                coverage.record(file: file, lastWrite: mtime, eventDates: entry.events.lazy.map(\.date))
                await emit(eventSink, tool: .codex, file: file, mtime: mtime, size: size, events: priced,
                           retainedSince: cutoff, usageParserVersion: entry.usageParserVersion)
                continue
            }

            let outcome: (priced: [PricedUsageEvent], didRead: Bool) = autoreleasepool {
                let rollout = parseCodexFile(file: file)
                let harness = codexHarness(originator: rollout.originator)
                // Each event already carries the tokens of the one request it
                // reports (`CodexUsageTracker`); duplicates are empty.
                var parsed: [CostUsageScanCache.ParsedEvent] = []
                var priced: [PricedUsageEvent] = []
                parsed.reserveCapacity(rollout.events.count)
                for event in rollout.events {
                    let delta = event.delta
                    if delta.isEmpty { continue }
                    // The tier the thread actually ran on; `nil` when the
                    // rollout never says (it is then priced at the standard
                    // tier and stored as undetermined, never guessed from
                    // today's config).
                    let serviceTier = codexBillingTier(event, pricing: pricing)
                    let costingTier = serviceTier ?? "default"
                    let optionalCost = pricing.codexEntry(for: event.model, serviceTier: costingTier).flatMap {
                        CostUsagePricing.codexCostUSD(
                            pricing: $0,
                            inputTokens: delta.input,
                            cachedInputTokens: delta.cached,
                            outputTokens: delta.output,
                            serviceTier: costingTier
                        )
                    }
                    let cost = optionalCost ?? 0
                    let parsedEvent = CostUsageScanCache.ParsedEvent(
                        date: event.date,
                        model: event.model,
                        input: max(0, delta.input - delta.cached),
                        output: delta.output,
                        cache: delta.cached,
                        pathRole: event.guardianCopy,
                        serviceTier: serviceTier,
                        harness: harness,
                        projectPath: rollout.projectPath,
                        requestStartedAt: event.requestStartedAt,
                        firstBlockAt: event.firstBlockAt,
                        completedAt: event.completedAt,
                        nativeIdentity: event.nativeIdentity,
                        nativeSessionId: rollout.nativeSessionId
                    )
                    guard isRetained(parsedEvent.date, cutoff: cutoff) else { continue }
                    parsed.append(parsedEvent)
                    if eventSink != nil {
                        priced.append(PricedUsageEvent(event: parsedEvent, costUSD: optionalCost))
                    }
                    count(parsedEvent, costUSD: cost, source: sourceKey)
                }
                // Only a file we actually read describes its own contents.
                // Caching `[]` against a live fingerprint after a failed read
                // (a locked / vanished / unreadable rollout) used to zero that
                // session permanently: the next pass sees a matching
                // fingerprint and replays the empty result. `scanGemini` has
                // always guarded this; codex now does too.
                if rollout.didRead {
                    cache.store(parsed, for: cacheKey, mtime: mtime, size: size, usageParserVersion: projection.version, rolloutVersion: codexParserVersion)
                    coverage.record(file: file, lastWrite: mtime, eventDates: rollout.events.lazy.map(\.date))
                }
                return (priced, rollout.didRead)
            }
            guard !deduplicationFailed else { return nil }
            if outcome.didRead {
                await emit(eventSink, tool: .codex, file: file, mtime: mtime, size: size, events: outcome.priced,
                           retainedSince: cutoff, usageParserVersion: projection.version)
            } else {
                // Its old entry is still cached; stamping the version now
                // would let the next pass replay it as current.
                allRolloutsRead = false
                if !shouldReparseRollouts,
                   let entry = cache.reusableEntry(for: cacheKey, mtime: mtime, size: size)
                    ?? cache.reusableEntry(for: canonicalPath, mtime: mtime, size: size) {
                    // The same rules as a replay: one copy per request.
                    autoreleasepool {
                        for event in entry.events where isRetained(event.date, cutoff: cutoff) {
                            count(event, costUSD: costUSD(tool: .codex, event: event, pricing: pricing), source: sourceKey)
                        }
                    }
                }
            }
            guard !deduplicationFailed else { return nil }
        }
        // A partial listing is no evidence that the rollouts it missed are
        // gone; their cache entries stay.
        if discovery.isComplete {
            var known = Set(discovered.map(codexScanCacheKey))
            if !allRolloutsRead { known.formUnion(discovered.map { CodexRolloutFile.canonicalPath($0.path) }) }
            cache.prune(known: known, cutoff: cutoff)
        }
        if !shouldReparseRollouts || allRolloutsRead {
            cache.codexParserVersion = codexParserVersion
        }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .codex)
        var snapshot = countingGuardianCopies(aggregator).snapshot(jsonlFilesFound: files.count)
        snapshot.scanCoverage = coverage.coverage(isComplete: allRolloutsRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        return snapshot
    }

    /// One copy of an auto-review response a Codex pass met, kept until the
    /// pass knows every copy (see `scanCodex`).
    struct CodexGuardianCopy {
        let event: CostUsageScanCache.ParsedEvent
        let costUSD: Double
        /// The ledger's `source_key` for the rollout (the hashed canonical path), so ties break the same way.
        let source: String

        /// The ledger's `r:` rule: the guardian rollout's own copy beats its
        /// parent's; between copies of one role, the smaller source wins.
        func outranks(_ other: CodexGuardianCopy) -> Bool {
            let mine = event.pathRole == .subagent, theirs = other.event.pathRole == .subagent
            if mine != theirs { return mine }
            return source < other.source
        }
    }

    /// Collects `CostScanCoverage.coveredDays` for one pass — the one
    /// completeness record every scanner with a history correction fills
    /// (Codex, Grok Build, Mistral Vibe, AntiGravity).
    ///
    /// A source covers every local day from its start to its last write.
    /// For a Codex rollout the start is the timestamp Codex puts in the file
    /// name (`rollout-YYYY-MM-DDTHH-MM-SS-<id>`, local time), else the
    /// earliest request the file reports, else its last write; other
    /// scanners pass their own start. Limits: a file whose name carries no
    /// timestamp and that reports no request covers only its last-write
    /// day; and a long-idle rollout re-written later (Codex's `.zst`
    /// compression) also covers the days up to that write. With
    /// `trackedDays` only days that recent are kept (a recent-day
    /// correction needs no more); without it — a whole-history correction —
    /// every day is. Spans are kept as intervals and expanded once, so a
    /// long-lived source costs one entry, not one per day.
    struct ScanCoverageRecorder {
        static let trackedDays = 40
        private let calendar: Calendar
        private let earliestTracked: Date?
        private let startOfToday: Date
        private var spans: [(start: Date, end: Date)] = []

        init(now: Date, trackedDays: Int? = Self.trackedDays) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: "en_US_POSIX")
            self.calendar = calendar
            let today = calendar.startOfDay(for: now)
            self.startOfToday = today
            self.earliestTracked = trackedDays.map {
                calendar.date(byAdding: .day, value: -$0, to: today) ?? today
            }
        }

        /// A Codex rollout.
        mutating func record<Dates: Sequence>(file: URL, lastWrite: Date, eventDates: Dates) where Dates.Element == Date {
            let named = Self.rolloutStart(fileName: file.lastPathComponent, calendar: calendar)
            record(start: named ?? eventDates.min() ?? lastWrite, lastWrite: lastWrite)
        }

        /// A source whose events are `eventDates`, through its last write;
        /// a source with no events gives no evidence and covers nothing.
        mutating func record<Dates: Sequence>(eventDates: Dates, lastWrite: Date) where Dates.Element == Date {
            guard let first = eventDates.min() else { return }
            record(start: first, lastWrite: lastWrite)
        }

        /// Any source active from `start` to `lastWrite`.
        mutating func record(start: Date, lastWrite: Date) {
            let end = max(start, lastWrite)
            var first = calendar.startOfDay(for: start)
            if let earliestTracked { first = max(first, earliestTracked) }
            let last = min(calendar.startOfDay(for: end), startOfToday)
            guard first <= last else { return }
            spans.append((first, last))
        }

        func coverage(isComplete: Bool, allowsHistoryReplacement: Bool = true) -> CostScanCoverage {
            var days: Set<Date> = []
            var reachedThrough: Date?
            for span in spans.sorted(by: { $0.start < $1.start }) {
                var day = span.start
                if let reachedThrough, day <= reachedThrough {
                    guard let next = calendar.date(byAdding: .day, value: 1, to: reachedThrough) else { continue }
                    day = next
                }
                while day <= span.end {
                    days.insert(day)
                    guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                    day = next
                }
                reachedThrough = max(reachedThrough ?? span.end, span.end)
            }
            var coverage = CostScanCoverage(isComplete: isComplete && allowsHistoryReplacement, coveredDays: days)
            if !allowsHistoryReplacement { coverage.liveSourcesComplete = isComplete }
            return coverage
        }

        static func rolloutStart(fileName: String, calendar: Calendar) -> Date? {
            // rollout-2025-11-05T00-00-00-<id>.jsonl[.zst]
            let prefix = "rollout-"
            guard fileName.hasPrefix(prefix) else { return nil }
            let stamp = fileName.dropFirst(prefix.count).prefix(19)
            guard stamp.count == 19 else { return nil }
            let parts = stamp.split(whereSeparator: { $0 == "-" || $0 == "T" }).compactMap { Int($0) }
            guard parts.count == 6 else { return nil }
            var components = DateComponents()
            (components.year, components.month, components.day) = (parts[0], parts[1], parts[2])
            (components.hour, components.minute, components.second) = (parts[3], parts[4], parts[5])
            return calendar.date(from: components)
        }
    }

    /// The Codex name the recorder was introduced under.
    typealias CodexScanCoverageRecorder = ScanCoverageRecorder

    /// Stands in for the language-server RPC that reads an opaque `.pb`
    /// conversation; `nil` result = the RPC failed. Tests only.
    nonisolated(unsafe) static var antigravityTurnFetcherForTesting:
        ((String) async -> [AntigravityCascadeUsageFetcher.Turn]?)?

    /// Version of the Codex rollout projection used to cook cached events.
    /// Separate from `CostUsageScanCache.currentSchemaVersion` for the same
    /// reason as `antigravityDBParserVersion`: advancing it re-reads only
    /// Codex rollouts, leaving every other provider's warm cache alone.
    ///
    /// v1 reads each request from `token_count.info.last_token_usage`
    /// instead of differencing `total_token_usage` (see
    /// `CodexUsageTracker`). The total is a *thread* counter: a resumed
    /// thread continued in a new rollout file, a fork, or a reused guardian
    /// reviewer starts its file with it already carrying every earlier
    /// request, and the old first-snapshot-is-the-delta rule counted that
    /// whole history again. Re-sent snapshots are dropped by signature, and
    /// a thread-spawned subagent's copied parent history
    /// (`subagent_history_start_ordinal`) is never counted.
    /// Internal (not private) so tests assert against the constant.
    ///
    /// v2 counts each response from its `token_usage_record` — one per
    /// `response_id` — and a `token_count` only where no record reports the
    /// same response (`codexMergeUsage`); the `token_count` reading alone
    /// missed a response whose record came with no snapshot after it (a
    /// turn that ended, a compaction). It also prices each request at
    /// the tier its thread ran on (`thread_settings_applied.thread_settings
    /// .service_tier`) instead of today's config, leaving the tier
    /// undetermined (standard price) when the rollout never names one.
    ///
    /// v3 gives a usage record the tier its paired `token_count` named
    /// itself, where the record alone only knew the thread's current tier.
    /// v4 honors response-level evidence before inherited thread settings.
    /// v5 counts the auto-review requests a parent thread logged as
    /// `raw_response_completed` (`codexGuardianCopy`) — about one in six
    /// was in no guardian rollout — keyed with the guardian rollout's copy
    /// so each is counted once, and drops the inherited snapshot a
    /// compacted rollout without usage records opens with.
    static let codexParserVersion = 5

    /// The rule lives in `CostUsagePricing.codexBillingTier`, which the
    /// session structure parser applies too, so both bill a request alike.
    private static func codexBillingTier(_ event: CodexEvent, pricing: CostPricingContext) -> String? {
        CostUsagePricing.codexBillingTier(
            explicit: event.explicitServiceTier,
            inherited: event.serviceTier,
            model: event.model,
            models: pricing.dataSet.providers.codex.models
        )
    }

    typealias CodexTotals = CodexEvent.Totals

    /// Turns one rollout's `token_count` snapshots into per-request usage.
    ///
    /// - `last_token_usage` is the request's own usage and is preferred
    ///   whenever it is present. Differencing cumulative snapshots is not
    ///   reliable: the thread counter may arrive with history from an
    ///   earlier file, and snapshots from independently advancing
    ///   rate-limit lanes interleave.
    /// - A re-sent snapshot is not a request: one whose total equals the
    ///   previous total, or whose (total, last) signature repeats the
    ///   previous snapshot or the previous one from the same
    ///   `rate_limits.limit_id`, adds nothing.
    /// - Without a `last`, the counter's componentwise growth over the
    ///   previous total is used, and a counter that went backwards was
    ///   reset, so its new total is what has been used since. The first
    ///   snapshot of a file then has nothing to grow from and counts its
    ///   whole total: right for a fresh thread, an over-count for one
    ///   resumed from an earlier file — the one case only a cross-file
    ///   baseline could settle. Every rollout seen so far carries `last`.
    /// - Every counted request moves the baseline the fallback grows from:
    ///   to its total, or — for a snapshot that has only a `last` — by that
    ///   `last`, so a later total-only snapshot does not count it again.
    /// - A snapshot copied from the parent thread is only a baseline.
    struct CodexUsageTracker {
        private struct Signature: Equatable {
            let total: CodexTotals
            let last: CodexTotals?
        }

        private var previousTotal: CodexTotals?
        private var previousSignature: Signature?
        private var signatureBySource: [String: Signature] = [:]

        static let zero = CodexTotals(input: 0, cached: 0, output: 0)

        /// A copied parent snapshot: remembered as the baseline, never counted.
        mutating func inherit(total: CodexTotals?, last: CodexTotals?, source: String?) {
            guard let total else { return }
            remember(Signature(total: total, last: last), source: source)
        }

        mutating func delta(total: CodexTotals?, last: CodexTotals?, source: String?) -> CodexTotals {
            guard let total else {
                // Only per-request usage: counted as is, and the counter
                // baseline moves past it, so a later total-only snapshot's
                // growth does not include this request a second time.
                guard let last else { return Self.zero }
                let base = previousTotal ?? Self.zero
                previousTotal = CodexTotals(
                    input: base.input + last.input,
                    cached: base.cached + last.cached,
                    output: base.output + last.output
                )
                return last
            }
            let signature = Signature(total: total, last: last)
            let previous = previousTotal
            let isDuplicate = total == previous
                || signature == previousSignature
                || (source.flatMap { signatureBySource[$0] } == signature)
            remember(signature, source: source)
            if isDuplicate { return Self.zero }
            if let last {
                // An all-zero `last` on a counter that did advance reports
                // its usage elsewhere (a remote compaction writes it to a
                // `token_usage_record`, which this scan does not read):
                // keep the counter's growth rather than drop it. Without a
                // baseline in this file there is no growth to keep.
                if !last.isEmpty || previous == nil { return last }
            }
            guard let previous else { return total }
            if total.input < previous.input || total.output < previous.output {
                return total
            }
            return CodexTotals(
                input: max(0, total.input - previous.input),
                cached: max(0, total.cached - previous.cached),
                output: max(0, total.output - previous.output)
            )
        }

        private mutating func remember(_ signature: Signature, source: String?) {
            previousTotal = signature.total
            previousSignature = signature
            if let source { signatureBySource[source] = signature }
        }
    }

    struct CodexEvent {
        struct Totals: Equatable {
            let input: Int
            let cached: Int
            let output: Int
            var isEmpty: Bool { input == 0 && cached == 0 && output == 0 }
        }
        let date: Date
        let model: String
        /// The tokens of the one request this snapshot reports; empty for a
        /// re-sent snapshot (see `CodexUsageTracker`).
        let delta: Totals
        var serviceTier: String?
        /// The tier a `token_count` named itself (`info.service_tier` and
        /// the like), as opposed to the thread's current one. `nil` for a
        /// usage record and for a snapshot that names none.
        var explicitServiceTier: String? = nil
        /// See `CodexRequestTimingTracker`: the request this `token_count`
        /// reports, which finished at its last model item or usage record —
        /// not at the `token_count`, which may follow a tool's execution.
        var requestStartedAt: Date? = nil
        var firstBlockAt: Date? = nil
        var completedAt: Date? = nil
        /// A `token_count` written before any turn started in its file.
        var beforeFirstTurn = false
        var nativeIdentity: UsageNativeIdentity? = nil
        /// Set only on an auto-review (guardian) response, which can be
        /// logged twice: `.subagent` in the guardian's own rollout, `.parent`
        /// as the `raw_response_completed` its parent thread wrote. The
        /// ledger keys both by response id (`UsageEventLedger.dedupeKey`) so
        /// they meet on one row, and the guardian's own copy wins.
        var guardianCopy: CostUsageScanCache.PathRole? = nil
    }

    private struct CodexRolloutUsage {
        let events: [CodexEvent]
        let originator: String?
        let projectPath: String?
        let nativeSessionId: String?
        let didRead: Bool
    }

    /// One auto-review request as the parent thread logged it: an
    /// `event_msg` `raw_response_completed` with a `guardian` block and its
    /// own `token_usage`. `nil` for anything else, for a review that ended
    /// in error, for one without a response id (it could not be matched
    /// with the guardian rollout's copy) and for one without tokens.
    static func codexGuardianCopy(
        _ obj: [String: Any], currentTier: String?, fallbackDate: () -> Date
    ) -> CodexEvent? {
        guard obj["type"] as? String == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              payload["type"] as? String == "raw_response_completed",
              let guardian = payload["guardian"] as? [String: Any],
              let usage = payload["token_usage"] as? [String: Any],
              anyBool(guardian["incomplete_error"]) != true,
              let responseID = normalizedNonEmpty(payload["response_id"] as? String)
        else { return nil }
        let totals = CodexEvent.Totals(
            input: max(0, anyInt(usage["input_tokens"])),
            cached: max(0, anyInt(usage["cached_input_tokens"] ?? usage["cache_read_input_tokens"])),
            output: max(0, anyInt(usage["output_tokens"]))
        )
        guard !totals.isEmpty else { return nil }
        let model = normalizedNonEmpty(guardian["model"] as? String) ?? "codex-auto-review"
        let date = (obj["timestamp"] as? String).flatMap(parseISO) ?? fallbackDate()
        // The parent's tier, through `codexBillingTier` like the guardian
        // rollout's own records (which inherit the parent's settings).
        var event = CodexEvent(date: date, model: model, delta: totals, serviceTier: currentTier)
        event.nativeIdentity = UsageNativeIdentity("response", responseID)
        event.guardianCopy = .parent
        return event
    }

    /// The header and usage records come from the same pass.
    private static func parseCodexFile(file: URL) -> CodexRolloutUsage {
        var events: [CodexEvent] = []
        var originator: String?
        var projectPath: String?
        var nativeSessionId: String?
        var currentModel = "gpt-5"
        var currentTier: String?
        var usage = CodexUsageTracker()
        var sawMeta = false
        /// `session_meta.subagent_history_start_ordinal` of a thread-spawned
        /// subagent: lines below it are the parent's history, copied. Guardian
        /// rollouts carry the field with another meaning (every line sits
        /// below it and none is shared), so they are never cut — the same
        /// rule `CodexSessionStructureParser` applies.
        var inheritedBelowOrdinal: Int?
        var timing = CodexRequestTimingTracker()
        // Whether a turn has started in this file. A `token_count` before
        // the first one is the state a resumed or forked thread carried in,
        // not a request of this rollout.
        var sawTurn = false
        // `token_usage_record` is the usage of one response, by its
        // `response_id`. A rollout that has them is counted from them alone
        // (below); its `token_count`s are the fallback for rollouts written
        // before Codex recorded them. The records are timed by their own
        // tracker so the two readings never close each other's requests.
        var records: [CodexEvent] = []
        var recordIDs: Set<String> = []
        var recordTiming = CodexRequestTimingTracker()
        // A guardian rollout's records are the auto-review responses its
        // parent may also have logged (`codexGuardianCopy`).
        var isGuardian = false
        // Auto-review requests the parent thread logged. They are not this
        // thread's requests, so they never pair with its `token_count`s.
        var guardianCopies: [CodexEvent] = []
        var guardianCopyIDs: Set<String> = []
        let didRead = forEachJSONLLine(in: file) { lineData in
            // Every line allocates a `JSONSerialization` object graph of
            // autoreleased Foundation values. Without a pool per line they
            // accumulate for the whole file — and, on the detached scan task,
            // for the whole pass.
            autoreleasepool {
                guard !lineData.isEmpty else { return }
                // Request boundaries come from the lines the usage parse
                // skips (prompts, tool outputs, response items, usage
                // records); read their tag and timestamp from the first bytes.
                let probe = CodexRequestTimingTracker.classify(lineData)
                if let date = probe.date {
                    timing.observe(probe.kind, at: date)
                    recordTiming.observe(probe.kind, at: date)
                }
                if !sawTurn, lineData.contains(asciiSequence: "\"task_started\"") { sawTurn = true }
                guard lineData.contains(asciiSequence: "token_count") ||
                        lineData.contains(asciiSequence: "token_usage_record") ||
                        lineData.contains(asciiSequence: "raw_response_completed") ||
                        lineData.contains(asciiSequence: "session_meta") ||
                        lineData.contains(asciiSequence: "model") ||
                        lineData.contains(asciiSequence: "service_tier") ||
                        lineData.contains(asciiSequence: "originator") else { return }
                guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { return }

                if !sawMeta,
                   obj["type"] as? String == "session_meta",
                   let payload = obj["payload"] as? [String: Any] {
                    sawMeta = true
                    originator = normalizedNonEmpty(payload["originator"] as? String)
                    nativeSessionId = payload["id"] as? String
                    projectPath = UsageProjectIdentity.normalizedPath(payload["cwd"] as? String)
                    inheritedBelowOrdinal = codexInheritedHistoryCut(meta: payload)
                    isGuardian = codexIsGuardian(meta: payload)
                }
                if let payload = obj["payload"] as? [String: Any] {
                    if obj["type"] as? String == "turn_context",
                       let tier = CostUsagePricing.normalizedCodexServiceTier(payload["service_tier"] as? String) {
                        currentTier = tier
                    }
                    // The thread's service tier as Codex applied it; it holds
                    // from here until the thread's settings change again.
                    if payload["type"] as? String == "thread_settings_applied",
                       let settings = payload["thread_settings"] as? [String: Any],
                       let tier = CostUsagePricing.normalizedCodexServiceTier(settings["service_tier"] as? String) {
                        currentTier = tier
                    }
                    if let m = payload["model"] as? String { currentModel = m }
                    if let info = payload["info"] as? [String: Any],
                       let m = info["model"] as? String ?? info["model_name"] as? String {
                        currentModel = m
                    }
                }
                if let m = obj["model"] as? String { currentModel = m }

                if obj["type"] as? String == "token_usage_record",
                   let payload = obj["payload"] as? [String: Any],
                   let recorded = payload["usage"] as? [String: Any] {
                    if let cut = inheritedBelowOrdinal,
                       let ordinal = codexOrdinal(obj["ordinal"]), ordinal < cut {
                        _ = recordTiming.close()
                        return
                    }
                    if let responseID = normalizedNonEmpty(payload["response_id"] as? String),
                       !recordIDs.insert(responseID).inserted {
                        return
                    }
                    let totals = CodexEvent.Totals(
                        input: max(0, anyInt(recorded["input_tokens"])),
                        cached: max(0, anyInt(recorded["cached_input_tokens"] ?? recorded["cache_read_input_tokens"])),
                        output: max(0, anyInt(recorded["output_tokens"]))
                    )
                    let closed = recordTiming.close()
                    guard !totals.isEmpty else { return }
                    let timestamp = (obj["timestamp"] as? String).flatMap(parseISO) ?? fileMTime(file) ?? Date()
                    let explicit = CostUsagePricing.normalizedCodexServiceTier(
                        recorded["service_tier"] as? String ?? payload["service_tier"] as? String ?? obj["service_tier"] as? String
                    )
                    var event = CodexEvent(date: timestamp, model: currentModel, delta: totals, serviceTier: explicit ?? currentTier)
                    event.explicitServiceTier = explicit
                    event.requestStartedAt = closed.start
                    event.firstBlockAt = closed.firstBlock
                    event.completedAt = closed.completed
                    event.nativeIdentity = UsageNativeIdentity("response", payload["response_id"] as? String)
                    records.append(event)
                    return
                }

                if let copy = codexGuardianCopy(
                    obj, currentTier: currentTier, fallbackDate: { fileMTime(file) ?? Date() }
                ) {
                    if let cut = inheritedBelowOrdinal,
                       let ordinal = codexOrdinal(obj["ordinal"]), ordinal < cut {
                        return
                    }
                    if let id = copy.nativeIdentity?.ids.first, guardianCopyIDs.insert(id).inserted {
                        guardianCopies.append(copy)
                    }
                    return
                }

                guard obj["type"] as? String == "event_msg",
                      let payload = obj["payload"] as? [String: Any],
                      payload["type"] as? String == "token_count",
                      let info = payload["info"] as? [String: Any]
                else { return }
                let lastUsage = (info["last_token_usage"] as? [String: Any]).map { last in
                    CodexEvent.Totals(
                        input: max(0, anyInt(last["input_tokens"])),
                        cached: max(0, anyInt(last["cached_input_tokens"] ?? last["cache_read_input_tokens"])),
                        output: max(0, anyInt(last["output_tokens"]))
                    )
                }
                let total = (info["total_token_usage"] as? [String: Any]).map { total in
                    CodexEvent.Totals(
                        input: anyInt(total["input_tokens"]),
                        cached: anyInt(total["cached_input_tokens"] ?? total["cache_read_input_tokens"]),
                        output: anyInt(total["output_tokens"])
                    )
                }
                guard total != nil || lastUsage != nil else { return }
                let source = ((payload["rate_limits"] as? [String: Any])?["limit_id"] as? String)
                    .flatMap(normalizedNonEmpty)
                if let cut = inheritedBelowOrdinal,
                   let ordinal = codexOrdinal(obj["ordinal"]), ordinal < cut {
                    usage.inherit(total: total, last: lastUsage, source: source)
                    // The parent's request is over; whatever it opened must
                    // not become the start of this rollout's first request.
                    _ = timing.close()
                    return
                }
                let delta = usage.delta(total: total, last: lastUsage, source: source)
                // A re-sent `token_count` (a rate-limit refresh, a duplicate
                // at turn end) closes nothing: the request still in flight
                // keeps its start for the `token_count` that does record it.
                guard !delta.isEmpty else { return }
                let timestamp = (obj["timestamp"] as? String).flatMap(parseISO) ?? fileMTime(file) ?? Date()
                let explicitTier = CostUsagePricing.normalizedCodexServiceTier(
                    info["service_tier"] as? String ?? payload["service_tier"] as? String ?? obj["service_tier"] as? String
                )
                var event = CodexEvent(date: timestamp, model: currentModel, delta: delta,
                                       serviceTier: explicitTier ?? currentTier)
                // Legacy snapshots have no response ID. A thread can
                // resume in a new file with its own prefix, so the position
                // of this record cannot identify a request across files.
                event.explicitServiceTier = explicitTier
                event.beforeFirstTurn = !sawTurn
                let closed = timing.close()
                event.requestStartedAt = closed.start
                event.firstBlockAt = closed.firstBlock
                event.completedAt = closed.completed
                events.append(event)
            }
        }
        // Known boundary: only a guardian request recorded with a response
        // id is marked as the guardian's copy and meets the parent's
        // `raw_response_completed` copy on one `r:` row. A request this
        // rollout counts from a `token_count` alone (a guardian rollout with
        // no `token_usage_record`, or an unpaired snapshot) has no id to meet
        // it by, so if the parent also wrote a copy both would count. On real
        // data (30 days: 400 guardian rollouts, 8,543 parent copies, 2,433 of
        // them without a guardian record) no such request matched a parent
        // copy by input / cached / output at any time distance, so no
        // heuristic pairing by tokens and time is attempted here.
        if isGuardian {
            for index in records.indices where records[index].nativeIdentity != nil {
                records[index].guardianCopy = .subagent
            }
        }
        var counted = codexMergeUsage(records: records, snapshots: events, fileStartedTurn: sawTurn)
        // A copy of a response this file records itself is that record.
        guardianCopies.removeAll { $0.nativeIdentity.flatMap(\.ids.first).map(recordIDs.contains) ?? false }
        // Appended after the thread's own requests, not merged by date: a
        // Codex row without a response key is keyed by its position in the
        // batch (`UsageEventLedger.dedupeKey`), and a copy sorted in among
        // them would move every later one's key and row id. The copies are
        // keyed by response id, so their own position never matters.
        counted += guardianCopies
        return CodexRolloutUsage(
            events: didRead ? counted : [], originator: originator, projectPath: projectPath,
            nativeSessionId: nativeSessionId, didRead: didRead
        )
    }

    /// One rollout's requests from its two readings. A response with a
    /// `token_usage_record` is counted from the record; the `token_count`
    /// that reports the same response (the same input / cached / output)
    /// is that response again and is dropped. A `token_count` no record
    /// matches — a turn written before Codex recorded usage, or a response
    /// whose record is missing — still counts, unless it was written before
    /// any turn of the file started: in a rollout that records usage, that
    /// snapshot is the state a resumed or forked thread carried in (every
    /// such snapshot on this machine was), and counting it would bill the
    /// parent's last request again. Each record covers one snapshot at
    /// most, so two equal responses stay two.
    ///
    /// A record carries only the thread's current tier. When the
    /// `token_count` it pairs with named the response's tier itself, that
    /// tier is the response's and moves to the record.
    ///
    /// A rollout without records is counted from its `token_count`s. Where
    /// a turn did start in it (`fileStartedTurn`), a snapshot written before
    /// that turn is the carried-in state as above — a compacted guardian
    /// reviewer opens with its previous thread's last request — and is
    /// dropped too. A rollout in which no turn ever started keeps them all:
    /// that is the oldest format, which has nothing to tell them apart by.
    static func codexMergeUsage(
        records: [CodexEvent], snapshots: [CodexEvent], fileStartedTurn: Bool = false
    ) -> [CodexEvent] {
        guard !records.isEmpty else {
            return fileStartedTurn ? snapshots.filter { !$0.beforeFirstTurn } : snapshots
        }
        struct Key: Hashable { let input: Int; let cached: Int; let output: Int }
        // Each key's records not yet paired, oldest first.
        var unmatched: [Key: [Int]] = [:]
        for (index, record) in records.enumerated() {
            unmatched[Key(input: record.delta.input, cached: record.delta.cached, output: record.delta.output), default: []]
                .append(index)
        }
        var merged = records.enumerated().map { (index: $0.offset, event: $0.element) }
        // The carried-in snapshots go first, before any pairing: one that
        // happens to equal a later response would otherwise take that
        // response's record, and the response's own `token_count` would
        // then be counted as extra usage.
        for snapshot in snapshots where !snapshot.beforeFirstTurn {
            let key = Key(input: snapshot.delta.input, cached: snapshot.delta.cached, output: snapshot.delta.output)
            if var left = unmatched[key], !left.isEmpty {
                let paired = left.removeFirst()
                unmatched[key] = left
                if merged[paired].event.explicitServiceTier == nil, let tier = snapshot.explicitServiceTier {
                    merged[paired].event.explicitServiceTier = tier
                    merged[paired].event.serviceTier = tier
                }
                continue
            }
            merged.append((index: merged.count, event: snapshot))
        }
        // In time order; ties keep the order read, so the result is stable.
        return merged.sorted { ($0.event.date, $0.index) < ($1.event.date, $1.index) }.map(\.event)
    }

    /// The ordinal below which a rollout's lines are its parent's history,
    /// or `nil` when nothing in it is inherited. Mirrors
    /// `CodexSessionStructureParser`: guardian reviewers are never cut.
    static func codexInheritedHistoryCut(meta: [String: Any]) -> Int? {
        guard !codexIsGuardian(meta: meta) else { return nil }
        return codexOrdinal(meta["subagent_history_start_ordinal"])
    }

    /// Whether a rollout's `session_meta` is an auto-review (guardian)
    /// reviewer's.
    static func codexIsGuardian(meta: [String: Any]) -> Bool {
        let subagent = (meta["source"] as? [String: Any])?["subagent"] as? [String: Any]
        return (subagent?["other"] as? String)?.lowercased() == "guardian"
            || (meta["thread_source"] as? String)?.lowercased() == "guardian_review"
    }

    private static func codexOrdinal(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            // `JSONSerialization` hands booleans over as NSNumber too.
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.intValue
        case let string as String:
            return Int(string)
        default:
            return nil
        }
    }

    // MARK: - Claude

    private static func scanClaude(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot? {
        let projectsRoot = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".claude/projects")
        let altRoot = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".config/claude/projects")
        let coworkRoot = claudeCoworkRoot(homeDirectory: homeDirectory)
        // A projects directory that exists but cannot be listed hides
        // transcripts this pass then never reads: the pass is incomplete,
        // as for every scanner whose history a correction replaces.
        var discovery = DiscoveryOutcome()
        let files = collectJSONL(under: projectsRoot, includingCompressed: false, discovery: &discovery,
                                 alsoIncluding: isClaudeModelCallsRecord)
            + collectJSONL(under: altRoot, includingCompressed: false, discovery: &discovery,
                           alsoIncluding: isClaudeModelCallsRecord)
            + collectClaudeCoworkJSONL(under: coworkRoot)
        var aggregator = CostAggregator(tool: .claude, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .claude, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let projection = UsageIdentityProjection(.claude, now: now)
        guard let deduplication = CostUsageScanScratch(claude: true) else { return nil }
        var deduplicationFailed = false
        func record(_ events: [CostUsageScanCache.ParsedEvent]) {
            guard !deduplicationFailed else { return }
            for event in events {
                let cost = costUSD(tool: .claude, event: event, pricing: pricing)
                if !deduplication.record(event, cost: cost) {
                    deduplicationFailed = true
                    return
                }
            }
        }
        let shouldReparse = cache.parserVersion != claudeParserVersion
        // Same completeness record as the other corrected scanners: the
        // history correction for Claude waits on it.
        var allFilesRead = discovery.isComplete
        var coverage = ScanCoverageRecorder(now: now)

        for file in files {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .claude)
                var partial = aggregator.snapshot(jsonlFilesFound: files.count)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            let (mtime, size) = fileFingerprint(file)
            if !shouldReparse, var entry = cache.reusableEntry(for: file.path, mtime: mtime, size: size) {
                // A cached Claude event already holds both of the ids its
                // identity is made of, so an entry from before the identity
                // existed is completed in place. Transcripts are the largest
                // logs there are; none is re-read for this.
                if (entry.usageParserVersion ?? 1) < projection.version {
                    cache.store(
                        // Only an event without one: a model call already
                        // has its own (request id alone), which a
                        // message-request identity cannot express — it
                        // would come back `nil` and turn the call's `r:`
                        // row into a second, positional one.
                        entry.events.map {
                            $0.nativeIdentity != nil ? $0
                                : $0.withNativeIdentity(UsageNativeIdentity("message-request", $0.messageId, $0.requestId))
                        },
                        for: file.path, mtime: mtime, size: size, usageParserVersion: projection.version
                    )
                    entry = cache.reusableEntry(for: file.path, mtime: mtime, size: size) ?? entry
                }
                coverage.record(eventDates: entry.events.lazy.map(\.date), lastWrite: mtime)
                let retained: [CostUsageScanCache.ParsedEvent] = autoreleasepool {
                    let retained = retainedEvents(entry.events, cutoff: cutoff)
                    if retained.count != entry.events.count {
                        cache.store(retained, for: file.path, mtime: mtime, size: size)
                    }
                    record(retained)
                    return retained
                }
                guard !deduplicationFailed else { return nil }
                await emitClaude(eventSink, file: file, mtime: mtime, size: size, events: retained, pricing: pricing,
                                 usageParserVersion: entry.usageParserVersion)
                continue
            }

            let outcome: (parsed: [CostUsageScanCache.ParsedEvent], didRead: Bool) = autoreleasepool {
                if isClaudeModelCallsRecord(file) {
                    let calls = parseClaudeModelCalls(file: file, cutoff: cutoff)
                    guard calls.didRead else { return ([], false) }
                    coverage.record(eventDates: calls.events.map(\.date), lastWrite: mtime)
                    cache.store(calls.events, for: file.path, mtime: mtime, size: size, usageParserVersion: projection.version)
                    record(calls.events)
                    return (calls.events, true)
                }
                let sourceKey = CostUsageScanCache.entryKey(for: file.path)
                let pathRole = claudePathRole(file: file)
                let harness = claudeHarness(file: file)
                var keyedRows: [String: CostUsageScanCache.ParsedEvent] = [:]
                var unkeyedRows: [CostUsageScanCache.ParsedEvent] = []
                var timing = ClaudeRequestTimingTracker()
                let didRead = forEachJSONLLine(in: file) { lineData in
                    // See `parseCodexFile`: one pool per line keeps the
                    // per-line JSON graph from accumulating for the pass.
                    autoreleasepool {
                        guard !lineData.isEmpty else { return }
                        guard lineData.contains(asciiSequence: "assistant"),
                              lineData.contains(asciiSequence: "usage")
                        else {
                            // Prompts, tool results and attachments are never
                            // JSON-parsed; their timestamp is read from bytes
                            // because the next response's start is the last
                            // of them.
                            timing.observeUnparsedLine(lineData)
                            return
                        }
                        guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                            return
                        }
                        let lineDate = (obj["timestamp"] as? String).flatMap(parseISO)
                        guard obj["type"] as? String == "assistant",
                              let message = obj["message"] as? [String: Any]
                        else {
                            // A prompt or tool result that merely mentions
                            // both words still opens the next request.
                            if obj["parentUuid"] != nil, let lineDate {
                                timing.observeConversationLine(at: lineDate)
                            }
                            return
                        }
                        let messageId = message["id"] as? String
                        let requestId = obj["requestId"] as? String
                        if let lineDate {
                            if let messageId, let requestId {
                                timing.observeBlock(key: "\(messageId)\u{0}\(requestId)", at: lineDate)
                            } else {
                                timing.observeConversationLine(at: lineDate)
                            }
                        }
                        guard let usage = message["usage"] as? [String: Any] else { return }

                        let model = (message["model"] as? String) ?? "claude-sonnet-4-5"
                        let input = anyInt(usage["input_tokens"])
                        let cacheRead = anyInt(usage["cache_read_input_tokens"])
                        let cacheCreation = anyInt(usage["cache_creation_input_tokens"])
                        let output = anyInt(usage["output_tokens"])
                        // The write split by lifetime, when the log has it;
                        // without it every write is a five-minute one.
                        let oneHourWrites = (usage["cache_creation"] as? [String: Any])
                            .map { min(cacheCreation, max(0, anyInt($0["ephemeral_1h_input_tokens"]))) }
                        // A request the API refused: Claude Code records it
                        // as an assistant message flagged
                        // `isApiErrorMessage`, with no usage. It is a failed
                        // request of no tokens.
                        let failed = anyBool(obj["isApiErrorMessage"]) == true
                        if input == 0, cacheRead == 0, cacheCreation == 0, output == 0, !failed { return }
                        // Per-message billing tier. Claude Code writes
                        // `usage.speed` ("standard"/"fast"); `service_tier` is a
                        // fallback. A fast/priority value applies the model's
                        // fast-tier multiplier at costing time.
                        let serviceTier = (usage["speed"] as? String) ?? (usage["service_tier"] as? String)
                        let date = lineDate ?? fileMTime(file) ?? Date()
                        let sessionId = obj["sessionId"] as? String
                            ?? obj["session_id"] as? String
                            ?? (obj["metadata"] as? [String: Any])?["sessionId"] as? String
                            ?? (message["metadata"] as? [String: Any])?["sessionId"] as? String
                        let parsedEvent = CostUsageScanCache.ParsedEvent(
                            date: date,
                            model: model,
                            input: input,
                            output: output,
                            cache: cacheRead + cacheCreation,
                            cacheCreation: cacheCreation,
                            sessionId: sessionId,
                            messageId: messageId,
                            requestId: requestId,
                            isSidechain: anyBool(obj["isSidechain"]),
                            pathRole: pathRole,
                            sourceKey: sourceKey,
                            serviceTier: serviceTier,
                            harness: harness,
                            projectPath: UsageProjectIdentity.normalizedPath(obj["cwd"] as? String),
                            cacheCreation1h: (oneHourWrites ?? 0) > 0 ? oneHourWrites : nil,
                            requestStatus: failed ? .failed : .succeeded,
                            nativeIdentity: UsageNativeIdentity("message-request", messageId, requestId)
                        )
                        guard isRetained(parsedEvent.date, cutoff: cutoff) else { return }
                        if failed {
                            unkeyedRows.append(parsedEvent)
                        } else if let messageId, let requestId {
                            keyedRows["\(messageId)\u{0}\(requestId)"] = parsedEvent
                        } else {
                            unkeyedRows.append(parsedEvent)
                        }
                    }
                }
                // Same rule as codex: a file that could not be read must not
                // be cached as empty against its live fingerprint, or the
                // next pass replays the empty result forever.
                guard didRead else { return ([], false) }
                coverage.record(
                    eventDates: (keyedRows.values.map(\.date) + unkeyedRows.map(\.date)), lastWrite: mtime
                )
                let parsed = keyedRows.keys.sorted().compactMap { key -> CostUsageScanCache.ParsedEvent? in
                    guard let row = keyedRows[key] else { return nil }
                    let measured = timing.timing(for: key)
                    return row.withTiming(
                        requestStartedAt: measured.start,
                        firstBlockAt: measured.firstBlock,
                        completedAt: measured.completed
                    )
                } + unkeyedRows
                cache.store(parsed, for: file.path, mtime: mtime, size: size, usageParserVersion: projection.version)
                record(parsed)
                return (parsed, true)
            }
            guard !deduplicationFailed else { return nil }
            if outcome.didRead {
                await emitClaude(
                    eventSink, file: file, mtime: mtime, size: size,
                    events: outcome.parsed, pricing: pricing, usageParserVersion: projection.version
                )
            } else {
                allFilesRead = false
                if !shouldReparse, let entry = cache.reusableEntry(for: file.path, mtime: mtime, size: size) {
                    record(retainedEvents(entry.events, cutoff: cutoff))
                }
            }
            guard !deduplicationFailed else { return nil }
        }
        if discovery.isComplete { cache.prune(known: Set(files.map(\.path)), cutoff: cutoff) }
        if !shouldReparse || allFilesRead {
            cache.parserVersion = claudeParserVersion
        }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .claude)
        guard deduplication.aggregate(into: &aggregator) else { return nil }
        var snapshot = aggregator.snapshot(jsonlFilesFound: files.count)
        snapshot.scanCoverage = coverage.coverage(isComplete: allFilesRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        return snapshot
    }

    /// Version of the Claude transcript projection, in
    /// `CostUsageScanCache.parserVersion`. v1 keeps the one-hour part of
    /// each cache write (`usage.cache_creation.ephemeral_1h_input_tokens`),
    /// priced above a five-minute write, and records refused requests
    /// (`isApiErrorMessage`) as failed.
    static let claudeParserVersion = 1

    /// `UsageNativeIdentity.kind` of a Claude Code model call: one request
    /// id, no message id (`UsageEventLedger.sharedResponseKey`).
    static let claudeModelCallIdentityKind = "model-call"

    /// Claude Code logs the requests it makes outside the conversation —
    /// the summary a compaction asks for — to
    /// `<project>/<session>/subagents/model-calls/calls.jsonl.record`, and
    /// to no transcript. Only that one file name is read; any other
    /// `.record` file is not a usage log.
    static func isClaudeModelCallsRecord(_ url: URL) -> Bool {
        let folder = url.deletingLastPathComponent()
        return url.lastPathComponent == "calls.jsonl.record"
            && folder.lastPathComponent == "model-calls"
            && folder.deletingLastPathComponent().lastPathComponent == "subagents"
    }

    /// The model calls of one `calls.jsonl.record`. Each call is an
    /// `attachment` line of type `model_call` with the request (`sent`,
    /// which names the model), then a line with the response (`came`,
    /// with `requestId` and `usage`). A call that was aborted, or that came
    /// back without usage or a request id, cost nothing on record and is
    /// left out. `sessionId` is the conversation's; the row is a sidechain
    /// under `/subagents/`, like a subagent transcript's.
    static func parseClaudeModelCalls(
        file: URL, cutoff: Date?
    ) -> (events: [CostUsageScanCache.ParsedEvent], didRead: Bool) {
        let sourceKey = CostUsageScanCache.entryKey(for: file.path)
        let harness = claudeHarness(file: file)
        let pathRole = claudePathRole(file: file)
        var events: [CostUsageScanCache.ParsedEvent] = []
        var seen: Set<String> = []
        var pending: (model: String?, at: Date?)?
        let didRead = forEachJSONLLine(in: file) { lineData in
            autoreleasepool {
                guard !lineData.isEmpty, lineData.contains(asciiSequence: "model_call"),
                      let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                      obj["type"] as? String == "attachment",
                      let attachment = obj["attachment"] as? [String: Any],
                      attachment["type"] as? String == "model_call"
                else { return }
                let lineDate = (obj["timestamp"] as? String).flatMap(parseISO)
                if let request = attachment["sent"] as? [String: Any] {
                    pending = (normalizedNonEmpty(request["model"] as? String), lineDate)
                    return
                }
                guard let response = attachment["came"] as? [String: Any] else { return }
                let request = pending
                pending = nil
                guard !anyBool(response["isAborted"]),
                      let usage = response["usage"] as? [String: Any],
                      let requestId = normalizedNonEmpty(response["requestId"] as? String),
                      seen.insert(requestId).inserted
                else { return }
                let input = anyInt(usage["input_tokens"])
                let cacheRead = anyInt(usage["cache_read_input_tokens"])
                let cacheCreation = anyInt(usage["cache_creation_input_tokens"])
                let output = anyInt(usage["output_tokens"])
                guard input > 0 || cacheRead > 0 || cacheCreation > 0 || output > 0 else { return }
                let oneHourWrites = (usage["cache_creation"] as? [String: Any])
                    .map { min(cacheCreation, max(0, anyInt($0["ephemeral_1h_input_tokens"]))) }
                let date = lineDate ?? fileMTime(file) ?? Date()
                let event = CostUsageScanCache.ParsedEvent(
                    date: date,
                    model: request?.model ?? "claude-sonnet-4-5",
                    input: input,
                    output: output,
                    cache: cacheRead + cacheCreation,
                    cacheCreation: cacheCreation,
                    sessionId: obj["sessionId"] as? String,
                    requestId: requestId,
                    isSidechain: anyBool(obj["isSidechain"]),
                    pathRole: pathRole,
                    sourceKey: sourceKey,
                    serviceTier: (usage["speed"] as? String) ?? (usage["service_tier"] as? String),
                    harness: harness,
                    projectPath: UsageProjectIdentity.normalizedPath(obj["cwd"] as? String),
                    requestStartedAt: request?.at,
                    completedAt: lineDate,
                    cacheCreation1h: (oneHourWrites ?? 0) > 0 ? oneHourWrites : nil,
                    requestStatus: .succeeded,
                    nativeIdentity: UsageNativeIdentity(claudeModelCallIdentityKind, requestId)
                )
                guard isRetained(event.date, cutoff: cutoff) else { return }
                events.append(event)
            }
        }
        return (didRead ? events : [], didRead)
    }

    // MARK: - Gemini CLI (OpenTelemetry log file)
    //
    // Gemini CLI writes telemetry as **newline-delimited JSON** to
    // `~/.gemini/telemetry.log` when the user opts in via
    // `~/.gemini/settings.json` (`{"telemetry":{"enabled":true,"target":
    // "local","outfile":".gemini/telemetry.log"}}`). Each line is one
    // OpenTelemetry log record. The event we care about is
    // `gemini_cli.api_response` — its attributes carry per-call
    // `input_token_count`, `output_token_count`,
    // `cached_content_token_count`, `model`, `prompt_id`, and a
    // session-wide `session.id`. We aggregate into the same
    // `CostSnapshot` shape Codex / Claude produce.
    //
    // OpenTelemetry SDKs serialise log records in several shapes; we
    // probe `attributes`, `body`, and top-level fallback keys so the
    // scanner survives version drift. When the file isn't there yet
    // (user hasn't enabled telemetry) we return an empty snapshot —
    // the UI will show "no Gemini CLI cost data yet, enable telemetry"
    // copy.

    private static let geminiCLIEventName = "gemini_cli.api_response"
    private static let geminiCLIFallbackBodies: Set<String> = [
        "gemini_cli.api_response",
        "ApiResponse",
        "api_response"
    ]

    private static func scanGemini(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot? {
        let telemetryCandidates = geminiTelemetryFileCandidates(homeDirectory: homeDirectory)
        var discovery = DiscoveryOutcome()
        let chatCandidates = geminiChatFileCandidates(homeDirectory: homeDirectory, discovery: &discovery)
        let telemetryFiles = telemetryCandidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        let chatFiles = chatCandidates // chat enumerator only returns existing files
        // Chat files first: a request recorded in both a chat file and the
        // telemetry log is counted from the chat file, which every Gemini CLI
        // writes (telemetry is opt-in) and which keeps the thinking and tool
        // tokens. The telemetry log then only adds sessions no chat file
        // holds.
        let allFiles = chatFiles + telemetryFiles
        var aggregator = CostAggregator(tool: .gemini, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .gemini, retentionDays: retentionDays, now: now
        )
        // The ledger retains chat rows after the source file is deleted.
        // An unknown coverage set makes even max-merging unsafe.
        guard cache.hasTrustedGeminiCoverage else { return nil }
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        // Every session a chat file has ever held, kept in the scan cache.
        // A session a chat file covered stays covered after the file is
        // gone: its chat rows stay in the ledger (a source that is gone
        // keeps its rows), so letting the telemetry log count it again
        // would count it twice. The set only grows.
        var chatSessions = Set(cache.coveredSessions ?? [])
        // The same completeness record as the other corrected scanners: the
        // recent-day correction for Gemini waits on it. A chat directory
        // that exists but cannot be listed hides sessions, so it counts.
        var allFilesRead = discovery.isComplete
        var coverage = ScanCoverageRecorder(now: now)

        for file in allFiles {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .gemini)
                return nil
            }
            let isChatFile = file.path.contains("/chats/")
            let (mtime, size) = fileFingerprint(file)
            let events: [CostUsageScanCache.ParsedEvent]
            if let cached = cache.reusable(for: file.path, mtime: mtime, size: size) {
                events = retainedEvents(cached, cutoff: cutoff)
                if events.count != cached.count {
                    cache.store(events, for: file.path, mtime: mtime, size: size)
                }
            } else {
                let outcome: ([PricedUsageEvent], Bool) = autoreleasepool {
                    // The parsers' own running totals are not used: the
                    // events are counted below, once the two sources are
                    // reconciled.
                    var scratch = CostAggregator(tool: .gemini, now: now)
                    if isChatFile {
                        return parseGeminiChatFile(file: file, cutoff: cutoff, pricing: pricing, aggregator: &scratch)
                    }
                    return parseGeminiTelemetryFile(
                        file: file, now: now, cutoff: cutoff, pricing: pricing, aggregator: &scratch
                    )
                }
                guard outcome.1 else {
                    allFilesRead = false
                    continue
                }
                events = outcome.0.map(\.event)
                cache.store(events, for: file.path, mtime: mtime, size: size)
            }
            let counted: [CostUsageScanCache.ParsedEvent]
            // The telemetry batch depends on which of its sessions the chat
            // files cover, not only on the log's own bytes: a chat file that
            // appears later must make the unchanged log re-ingest, or its
            // stored rows would stay beside the chat rows. That set is
            // folded into the batch's fingerprint.
            var batchSize = size
            if isChatFile {
                chatSessions.formUnion(events.compactMap(\.sessionId))
                if chatSessions.count != cache.coveredSessions?.count {
                    // Commit the suppression evidence before the chat batch
                    // can enter the ledger, including on an interrupted pass.
                    cache.coveredSessions = chatSessions.sorted()
                    cache.saveIfDirty(homeDirectory: homeDirectory, tool: .gemini)
                    guard cache.hasTrustedGeminiCoverage else { return nil }
                }
                counted = events
            } else {
                counted = events.filter { event in
                    guard let session = event.sessionId else { return true }
                    return !chatSessions.contains(session)
                }
                let covered = Set(events.compactMap(\.sessionId)).intersection(chatSessions)
                batchSize = geminiTelemetryFingerprint(size: size, coveredSessions: covered)
            }
            coverage.record(eventDates: counted.lazy.map(\.date), lastWrite: mtime)
            var priced: [PricedUsageEvent] = []
            priced.reserveCapacity(eventSink == nil ? 0 : counted.count)
            for event in counted {
                let optionalCost = costUSDIfPriceable(tool: .gemini, event: event, pricing: pricing)
                if eventSink != nil {
                    priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                }
                aggregator.add(at: event.date, model: event.model, input: event.input,
                               output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
            }
            await emit(eventSink, tool: .gemini, file: file, mtime: mtime, size: batchSize, events: priced,
                       retainedSince: cutoff)
        }
        if discovery.isComplete { cache.prune(known: Set(allFiles.map(\.path)), cutoff: cutoff) }
        if cache.coveredSessions == nil, !allFiles.isEmpty { cache.coveredSessions = [] }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .gemini)
        guard cache.hasTrustedGeminiCoverage else { return nil }
        var snapshot = aggregator.snapshot(jsonlFilesFound: allFiles.count)
        snapshot.scanCoverage = coverage.coverage(isComplete: allFilesRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        return snapshot
    }

    /// The telemetry log's ingest fingerprint size: its byte size, mixed
    /// with the set of its sessions the chat files cover. Unchanged when no
    /// session is covered; never negative (`staleFallbackSize`).
    static func geminiTelemetryFingerprint(size: Int64, coveredSessions: Set<String>) -> Int64 {
        guard !coveredSessions.isEmpty else { return size }
        let digest = PrivacyPreservingHash.fileComponent(
            prefix: "gemini-covered-v1", rawValue: coveredSessions.sorted().joined(separator: "\u{0}")
        )
        let mix = Int64(bitPattern: UInt64(digest.suffix(12), radix: 16) ?? 1)
        return (size ^ (mix << 20)) & Int64.max
    }

    /// Parse the original Gemini CLI OpenTelemetry telemetry-log
    /// format — `gemini_cli.api_response` events whose attributes
    /// carry per-call token counts. Returns the cached events
    /// (still subject to retention) plus a `didRead` bool the
    /// caller uses to decide whether to update the per-file cache.
    private static func parseGeminiTelemetryFile(
        file: URL,
        now: Date,
        cutoff: Date?,
        pricing: CostPricingContext,
        aggregator: inout CostAggregator
    ) -> ([PricedUsageEvent], Bool) {
        var parsed: [PricedUsageEvent] = []
        let fileMTimeFallback = fileMTime(file) ?? now
        let didRead = forEachJSONLLine(in: file) { lineData in
            autoreleasepool {
                guard !lineData.isEmpty,
                      lineData.contains(asciiSequence: "gemini_cli")
                else { return }
                guard let raw = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { return }
                guard isGeminiApiResponse(raw) else { return }
                let attributes = geminiAttributes(raw)
                let model = (attributes["model"] as? String)
                    ?? (attributes["gen_ai.request.model"] as? String)
                    ?? (attributes["gen_ai.response.model"] as? String)
                    ?? "gemini-unknown"
                let input = anyInt(attributes["input_token_count"]
                                   ?? attributes["gen_ai.usage.input_tokens"]
                                   ?? attributes["prompt_token_count"])
                let cached = anyInt(attributes["cached_content_token_count"]
                                    ?? attributes["gen_ai.usage.cached_tokens"])
                let output = anyInt(attributes["output_token_count"]
                                    ?? attributes["gen_ai.usage.output_tokens"]
                                    ?? attributes["candidates_token_count"])
                if input == 0, cached == 0, output == 0 { return }
                let timestamp = geminiTimestamp(raw) ?? fileMTimeFallback
                let promptId = attributes["prompt_id"] as? String
                    ?? attributes["gen_ai.prompt_id"] as? String
                let sessionId = attributes["session.id"] as? String
                    ?? attributes["session_id"] as? String
                let inputNonCached = max(0, input - cached)
                let parsedEvent = CostUsageScanCache.ParsedEvent(
                    date: timestamp,
                    model: model,
                    input: inputNonCached,
                    output: output,
                    cache: cached,
                    sessionId: sessionId,
                    messageId: promptId,
                    harness: .geminiCLI
                )
                guard isRetained(parsedEvent.date, cutoff: cutoff) else { return }
                let optionalCost = pricing.geminiEntry(for: model).map {
                    CostUsagePricing.geminiCostUSD(
                        pricing: $0,
                        inputTokens: input,
                        cacheReadInputTokens: cached,
                        outputTokens: output
                    )
                }
                parsed.append(PricedUsageEvent(event: parsedEvent, costUSD: optionalCost))
                aggregator.add(at: parsedEvent.date, model: parsedEvent.model,
                               input: parsedEvent.input, output: parsedEvent.output,
                               cache: parsedEvent.cache, costUSD: optionalCost ?? 0)
            }
        }
        return (parsed, didRead)
    }

    /// Parse a Gemini CLI chat-history JSONL file from
    /// `~/.gemini/tmp/<project>/chats/session-*.jsonl`. Each line is
    /// one chat message; the `type: "gemini"` records carry a
    /// `tokens` object with `input` / `output` / `cached` / `thoughts`
    /// / `tool` / `total`. This is the format AQ's installation uses
    /// instead of the OpenTelemetry log; once a project enables
    /// telemetry the OTLP path takes over again.
    private static func parseGeminiChatFile(
        file: URL,
        cutoff: Date?,
        pricing: CostPricingContext,
        aggregator: inout CostAggregator
    ) -> ([PricedUsageEvent], Bool) {
        var parsed: [PricedUsageEvent] = []
        var sessionIdFromHeader: String? = nil
        let didRead = forEachJSONLLine(in: file) { lineData in
            autoreleasepool {
                guard !lineData.isEmpty,
                      lineData.contains(asciiSequence: "\"tokens\"")
                        || lineData.contains(asciiSequence: "\"sessionId\"")
                else { return }
                guard let raw = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { return }
                if let sid = raw["sessionId"] as? String, sessionIdFromHeader == nil {
                    sessionIdFromHeader = sid
                }
                guard raw["type"] as? String == "gemini",
                      let tokens = raw["tokens"] as? [String: Any]
                else { return }
                let model = (raw["model"] as? String) ?? "gemini-unknown"
                let inputTotal = anyInt(tokens["input"])
                let cached = anyInt(tokens["cached"])
                let output = anyInt(tokens["output"])
                let thoughts = anyInt(tokens["thoughts"])
                let tool = anyInt(tokens["tool"])
                if inputTotal == 0, cached == 0, output == 0, thoughts == 0, tool == 0 { return }
                let timestamp = (raw["timestamp"] as? String).flatMap(parseISO)
                    ?? fileMTime(file) ?? Date()
                let inputNonCached = max(0, inputTotal - cached)
                // Gemini bills reasoning ("thoughts") and tool tokens at
                // output rates, so fold them into output for cost — matches
                // the CLI's own usage page totals.
                let outputBilled = output + thoughts + tool
                let parsedEvent = CostUsageScanCache.ParsedEvent(
                    date: timestamp,
                    model: model,
                    input: inputNonCached,
                    output: outputBilled,
                    cache: cached,
                    sessionId: sessionIdFromHeader,
                    messageId: raw["id"] as? String,
                    harness: .geminiCLI
                )
                guard isRetained(parsedEvent.date, cutoff: cutoff) else { return }
                let optionalCost = pricing.geminiEntry(for: model).map {
                    CostUsagePricing.geminiCostUSD(
                        pricing: $0,
                        inputTokens: inputTotal,
                        cacheReadInputTokens: cached,
                        outputTokens: outputBilled
                    )
                }
                parsed.append(PricedUsageEvent(event: parsedEvent, costUSD: optionalCost))
                aggregator.add(at: parsedEvent.date, model: parsedEvent.model,
                               input: parsedEvent.input, output: parsedEvent.output,
                               cache: parsedEvent.cache, costUSD: optionalCost ?? 0)
            }
        }
        return (parsed, didRead)
    }

    /// Gather all `~/.gemini/tmp/<project>/chats/session-*.jsonl`
    /// files. Each chat file is one conversation; an installation
    /// can have hundreds across multiple project hashes.
    private static func geminiChatFileCandidates(
        homeDirectory: String, discovery: inout DiscoveryOutcome
    ) -> [URL] {
        let tmp = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".gemini/tmp")
        guard FileManager.default.fileExists(atPath: tmp.path) else { return [] }
        let projects: [URL]
        do {
            projects = try FileManager.default.contentsOfDirectory(
                at: tmp, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
            )
        } catch {
            discovery.note(error)
            return []
        }
        var out: [URL] = []
        for project in projects {
            let values = try? project.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            let chats = project.appendingPathComponent("chats")
            // A project with no chats directory is a project without chats.
            guard FileManager.default.fileExists(atPath: chats.path) else { continue }
            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(
                    at: chats,
                    includingPropertiesForKeys: [
                        .isRegularFileKey, .isSymbolicLinkKey,
                        .contentModificationDateKey, .fileSizeKey
                    ],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                discovery.note(error)
                continue
            }
            for url in entries
            where url.pathExtension == "jsonl" && url.lastPathComponent.hasPrefix("session-")
            {
                let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                if values?.isSymbolicLink == true { continue }
                if values?.isRegularFile == false { continue }
                out.append(url)
            }
        }
        return out
    }

    private static func geminiTelemetryFileCandidates(homeDirectory: String) -> [URL] {
        // Default outfile is `.gemini/telemetry.log` (configurable in
        // settings.json). The OTLP-via-local-collector setup also drops
        // a per-project `tmp/<projectHash>/otel/collector-gcp.log`.
        let root = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".gemini")
        var out: [URL] = [root.appendingPathComponent("telemetry.log")]
        let tmp = root.appendingPathComponent("tmp")
        if let projects = try? FileManager.default.contentsOfDirectory(atPath: tmp.path) {
            for project in projects {
                let otel = tmp.appendingPathComponent(project).appendingPathComponent("otel")
                let log = otel.appendingPathComponent("collector-gcp.log")
                out.append(log)
            }
        }
        return out
    }

    private static func isGeminiApiResponse(_ raw: [String: Any]) -> Bool {
        if let name = raw["name"] as? String, name == geminiCLIEventName { return true }
        if let eventName = raw["event_name"] as? String, eventName == geminiCLIEventName { return true }
        if let body = raw["body"] as? String, geminiCLIFallbackBodies.contains(body) { return true }
        if let body = raw["body"] as? [String: Any] {
            if let n = body["name"] as? String, n == geminiCLIEventName { return true }
            if let n = body["event_name"] as? String, n == geminiCLIEventName { return true }
        }
        // OTLP-style: `attributes` may carry an `event.name` key.
        let attrs = geminiAttributes(raw)
        if let n = attrs["event.name"] as? String, n == geminiCLIEventName { return true }
        if let n = attrs["event_name"] as? String, n == geminiCLIEventName { return true }
        return false
    }

    /// Flatten OpenTelemetry attribute representations into a plain
    /// `[String: Any]` dictionary. OTel attributes may be a flat object
    /// (`{"key":value}`) or an OTLP-style array
    /// (`[{"key":"foo","value":{"intValue":42}}]`).
    private static func geminiAttributes(_ raw: [String: Any]) -> [String: Any] {
        if let attrs = raw["attributes"] as? [String: Any] { return attrs }
        if let array = raw["attributes"] as? [[String: Any]] {
            var out: [String: Any] = [:]
            for entry in array {
                guard let key = entry["key"] as? String else { continue }
                if let v = entry["value"] as? [String: Any] {
                    if let i = v["intValue"] as? Int { out[key] = i }
                    else if let s = v["intValue"] as? String, let i = Int(s) { out[key] = i }
                    else if let d = v["doubleValue"] as? Double { out[key] = d }
                    else if let s = v["stringValue"] as? String { out[key] = s }
                    else if let b = v["boolValue"] as? Bool { out[key] = b }
                } else if let v = entry["value"] {
                    out[key] = v
                }
            }
            return out
        }
        // Some SDKs embed flat top-level attribute keys; fall back
        // to the raw envelope so callers see `input_token_count`
        // even if the writer didn't put them under `attributes`.
        return raw
    }

    private static func geminiTimestamp(_ raw: [String: Any]) -> Date? {
        if let s = raw["timestamp"] as? String, let d = parseISO(s) { return d }
        if let s = raw["time"] as? String, let d = parseISO(s) { return d }
        if let n = raw["observedTimeUnixNano"] as? Int {
            return Date(timeIntervalSince1970: TimeInterval(n) / 1_000_000_000)
        }
        if let n = raw["timeUnixNano"] as? Int {
            return Date(timeIntervalSince1970: TimeInterval(n) / 1_000_000_000)
        }
        if let s = raw["observedTimeUnixNano"] as? String, let n = Int(s) {
            return Date(timeIntervalSince1970: TimeInterval(n) / 1_000_000_000)
        }
        return nil
    }

    // MARK: - Grok Build (per-session updates.jsonl)
    //
    // Grok CLI stores each session as a directory under
    // `~/.grok/sessions/<urlEncodedCwd>/<sessionUUID>/` and appends one ACP
    // `session/update` notification per line to `updates.jsonl`. What a turn
    // cost is in its `turn_completed` line:
    //
    //   params._meta.eventId / agentTimestampMs   identity and time
    //   params.update.usage                       the turn's own totals
    //     .modelUsage[<model>]                    the same, per model
    //       inputTokens         prompt, cache reads and writes included
    //       cachedReadTokens    the cached part of it
    //       cacheCreationTokens the cache writes in it (0 on xAI's path)
    //       outputTokens        output, reasoning included
    //       reasoningTokens     the reasoning part of it (not added again)
    //       costUsdTicks        Grok's own price of it, in 1e-10 USD
    //
    // Each turn is its own total, not a running one, so every
    // `turn_completed` is counted as it stands: one event per model. Its
    // `eventId` is unique per turn; a repeated (eventId, model) counts once.
    // A turn that errored carries no `usage` and costs nothing here.
    //
    // `_meta.totalTokens` on the other lines is NOT usage: it is the size of
    // the context window at that model call, and it falls back whenever the
    // session compacts. Differencing it (the previous rule) counted every
    // context re-send as new tokens, missed the cache split, and read the
    // `turn_completed` line — which has `_meta` but no `totalTokens` — as a
    // zero that made the next line count the whole context again.
    //
    // A fork (`summary.json` `parent_session_id`) starts with a copy of its
    // source's lines; only the lines written from its `created_at` on are
    // its own. The cost is Grok's `costUsdTicks` when present, else the
    // price table's estimate for the same tokens.

    /// Version of the `updates.jsonl` projection used to cook cached Grok
    /// events, stored in `CostUsageScanCache.parserVersion`. v1 reads
    /// `turn_completed.usage` instead of differencing `_meta.totalTokens`.
    /// Internal (not private) so tests assert against the constant.
    /// v2 records a turn that ended in an error (`stop_reason: "error"`,
    /// no usage) as a failed request, and a counted turn as succeeded.
    static let grokParserVersion = 2

    private static func scanGrok(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot {
        let root = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".grok/sessions")
        var discovery = DiscoveryOutcome()
        let legacy = collectGrokUpdatesFiles(under: root, discovery: &discovery)
        let host = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".grok/agent-host/sessions")
        let unified = grokHostUsageFiles(under: host, discovery: &discovery)
        // Both CLI names share this store. A migrated session has one
        // authoritative turn list, even if its old stream still exists.
        let migrated = Set(unified.map { $0.deletingLastPathComponent().lastPathComponent })
        let files = grokOwnershipOrder(unified + legacy.filter {
            !migrated.contains($0.deletingLastPathComponent().lastPathComponent)
        })
        var aggregator = CostAggregator(tool: .grok, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .grok, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let projection = UsageIdentityProjection(.grok, now: now)
        let shouldReparse = cache.parserVersion != grokParserVersion
        // Whether every session was read; it decides both the parser-version
        // stamp and `CostScanCoverage.isComplete`. The whole-history
        // correction needs every covered day, so coverage is untracked.
        var allSessionsRead = discovery.isComplete
        var coverage = ScanCoverageRecorder(now: now, trackedDays: nil)
        // A turn copied into a second session (a fork whose summary lost its
        // `created_at`, a restored session) still counts once.
        let epoch = GrokDesktopHook.epoch(homeDirectory)
        var cliTurns = Set<String>()
        var countedTurns: Set<String> = []

        for file in files {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .grok)
                var partial = aggregator.snapshot(jsonlFilesFound: files.count)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            let hostUsage = file.lastPathComponent == "usage.json"
            let (mtime, size) = hostUsage ? fileFingerprint(file) : grokFingerprint(file)
            let sourceKey = grokSourceKey(for: file)
            var events: [CostUsageScanCache.ParsedEvent]
            var emitBatch = true
            var usageParserVersion: Int?
            if !shouldReparse, let entry = cache.reusableEntry(for: file.path, mtime: mtime, size: size, projection: projection) {
                usageParserVersion = entry.usageParserVersion
                events = retainedEvents(entry.events, cutoff: cutoff)
                if events.count != entry.events.count {
                    cache.store(events, for: file.path, mtime: mtime, size: size)
                }
            } else if let parsed = autoreleasepool(invoking: {
                hostUsage ? parseGrokHostUsage(file, cutoff: cutoff) : parseGrokUpdatesFile(file: file, cutoff: cutoff)
            }) {
                usageParserVersion = projection.version
                events = parsed
                cache.store(
                    parsed, for: file.path, mtime: mtime, size: size, usageParserVersion: projection.version
                )
            } else {
                // Unreadable right now (locked, vanished mid-pass). Nothing
                // is cached against the live fingerprint and nothing reaches
                // the ledger; the last good read still counts in this
                // snapshot when it was cooked by the current parser.
                allSessionsRead = false
                events = shouldReparse ? [] : retainedEvents(cache.lastKnownEvents(for: file.path) ?? [], cutoff: cutoff)
                emitBatch = false
            }
            // A session counts as covered only when it has usage to count: a
            // log from before Grok CLI wrote usage on `turn_completed` gives
            // no evidence about its days, so their stored totals stay.
            if emitBatch, let first = events.lazy.map(\.date).min() {
                coverage.record(start: first, lastWrite: mtime)
            }
            var priced: [PricedUsageEvent] = []
            priced.reserveCapacity(eventSink == nil ? 0 : events.count)
            for event in events {
                if let eventID = event.messageId,
                   !countedTurns.insert("\(eventID)\u{0}\(event.model)").inserted {
                    continue
                }
                let optionalCost = costUSDIfPriceable(tool: .grok, event: event, pricing: pricing)
                if eventSink != nil {
                    priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                }
                guard event.requestStatus != .failed else { continue }
                if emitBatch, !(eventSink is UsageEventLedger),
                   let session = event.sessionId, let id = event.messageId {
                    cliTurns.insert(GrokDesktopTurn.source(session, id))
                }
                aggregator.add(at: event.date, model: event.model, input: event.input,
                               output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
            }
            if emitBatch {
                // A migrated or restored sibling may change which turns this
                // unchanged file owns. Only the ledger needs this fingerprint.
                let signature = priced.map { row in
                    let id = row.event.messageId ?? ""
                    return "\(id.utf8.count):\(id)\(row.event.model.utf8.count):\(row.event.model)"
                }.joined()
                let digest = PrivacyPreservingHash.fileComponent(
                    prefix: hostUsage ? "grok-host-batch-v2" : "grok-batch-v1", rawValue: "\(size)|\(signature)")
                let value = Int64(bitPattern: UInt64(digest.suffix(16), radix: 16) ?? 0)
                let ownedSize = value == UsageEventFileBatch.staleFallbackSize ? -2 : value
                await emit(eventSink, tool: .grok, file: file, mtime: mtime, size: ownedSize, events: priced,
                           sourceKey: sourceKey, retainedSince: cutoff, usageParserVersion: usageParserVersion)
            }
        }
        let drained = await drainGrokDesktop(homeDirectory: homeDirectory, now: now, cutoff: cutoff,
            pricing: pricing, eventSink: eventSink, epoch: epoch, version: projection.version,
            initial: aggregator, cliTurns: cliTurns, summarize: true)
        let (desktopDays, hasDesktop) = (drained.days, drained.hasDesktop)
        aggregator = drained.aggregator
        allSessionsRead = allSessionsRead && drained.complete
        if discovery.isComplete { cache.prune(known: Set(files.map(\.path)), cutoff: cutoff) }
        if !shouldReparse || allSessionsRead {
            cache.parserVersion = grokParserVersion
        }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .grok)
        var snapshot = aggregator.snapshot(jsonlFilesFound: files.count + (desktopDays.isEmpty && !hasDesktop ? 0 : 1))
        snapshot.scanCoverage = coverage.coverage(isComplete: allSessionsRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        snapshot.scanCoverage?.grokDesktopShares = desktopDays
        return snapshot
    }

    // A final pass during shutdown consumes only the inbox, without starting
    // another CLI discovery pass or publishing an incomplete daily snapshot.
    @discardableResult
    static func drainBeforeDisabling(home: String, ledger: UsageEventLedger, retentionDays: Int) async -> Bool {
        let now = Date()
        let result = await drainGrokDesktop(homeDirectory: home, now: now,
            cutoff: retentionCutoff(now: now, retentionDays: retentionDays), pricing: CostPricingContext(),
            eventSink: ledger, epoch: GrokDesktopHook.epoch(home), version: UsageIdentityProjection(.grok, now: now).version,
            initial: CostAggregator(tool: .grok, now: now), cliTurns: [], summarize: false)
        return result.complete
    }

    private static func drainGrokDesktop(
        homeDirectory: String, now: Date, cutoff: Date?, pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)?, epoch: GrokDesktopHook.Epoch, version: Int,
        initial: CostAggregator, cliTurns: Set<String>, summarize: Bool
    ) async -> (aggregator: CostAggregator, days: [Date: DailyCostPoint], hasDesktop: Bool, complete: Bool) {
        var aggregator = initial
        var complete = true
        var desktopDays: [Date: DailyCostPoint] = [:]
        var hasDesktop = false
        var cursor: Int64 = 0
        repeat {
            let page = GrokDesktopHook.pending(home: homeDirectory, after: cursor, now: now)
            if page.recovered { SafeLog.warn("Quarantined damaged Grok desktop inbox and requested rebuild") }
            if !summarize && !page.complete { complete = false }
            cursor = page.next
            var rows: [PricedUsageEvent] = []
            var loops: [String: Int] = [:]
            for record in page.records where isRetained(record.date, cutoff: cutoff) {
                loops[record.turn.source] = record.turn.loop_count ?? 0
                let event = record.turn.event(at: record.date)
                rows.append(.init(event: event, costUSD: costUSDIfPriceable(tool: .grok, event: event, pricing: pricing)))
            }
            hasDesktop = hasDesktop || !rows.isEmpty
            if let ledger = eventSink as? UsageEventLedger {
                do {
                    let result = try await ledger.reconcileGrokDesktop(
                        rows, home: homeDirectory, epoch: epoch, now: now, cutoff: cutoff,
                        version: version, summarize: summarize && cursor == 0, loops: loops
                    )
                    if let result { (aggregator, desktopDays) = result }
                    let expired = GrokDesktopHook.acknowledge(page, home: homeDirectory)
                    if expired > 0 { SafeLog.warn("Expired unverified Grok desktop stops: \(expired)") }
                } catch {
                    complete = false
                    break
                }
            } else {
                for row in rows where !cliTurns.contains(row.event.sourceKey ?? "") {
                    let event = row.event
                    aggregator.add(at: event.date, model: event.model, input: event.input, output: event.output,
                                   cache: event.cache, costUSD: Double(row.costMicros ?? 0) / 1e6)
                }
            }
        } while cursor != 0 && !Task.isCancelled
        if hasDesktop || !desktopDays.isEmpty {
            do {
                try GrokDesktopHook.commit(home: homeDirectory, epoch: epoch, requireEnabled: false) {}
            } catch {
                return (initial, [:], false, false)
            }
        }
        return (aggregator, desktopDays, hasDesktop, complete && cursor == 0 && !Task.isCancelled)
    }

    /// The order sessions are read in, which decides who keeps a turn two
    /// sessions share: the session whose `updates.jsonl` was created first
    /// (then the path, for a tie). A fork or a restored session is always
    /// created after the session it copied, so it never takes a turn that
    /// was already counted in its source — whatever its path sorts as, and
    /// whenever it appears. Ownership that moved to a newcomer would leave
    /// the source's rows in the ledger (its unchanged file is never
    /// re-ingested) beside the newcomer's: one turn counted twice.
    static func grokOwnershipOrder(_ files: [URL]) -> [URL] {
        let keyed = files.map { file -> (Date, String, URL) in
            let values = try? file.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            return (values?.creationDate ?? values?.contentModificationDate ?? .distantFuture, file.path, file)
        }
        return keyed.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }

    /// The ledger identity of a Grok session: its id, which is its
    /// directory's name. Independent of the working-directory folder above
    /// it and of which stream file the session is read from.
    static func grokSourceKey(for file: URL) -> String {
        PrivacyPreservingHash.fileComponent(
            prefix: "grok-session-v1",
            rawValue: file.deletingLastPathComponent().lastPathComponent
        )
    }

    /// Muse Code: one append-only record log per conversation at
    /// `~/.local/share/muse/sessions/YYYY/MM/DD/<id>/session.jsonl`, plus
    /// the reminder / verifier children the CLI runs beside a turn under
    /// `<id>/subagent/<child>/session.jsonl`. Every model call writes one
    /// `model_completed` run event carrying the call's usage and model — the
    /// children's calls spend the same subscription, so both logs count.
    ///
    /// The log also carries a `goal_usage_attribution` event restating the
    /// same numbers; only `model_completed` is read, or every call would
    /// count twice. Muse reports usage the OpenAI way: `input_tokens`
    /// includes the cached prefix and `output_tokens` includes reasoning.
    /// A Muse Code subscription has no per-token bill; events are priced at
    /// the Meta Model API's published rates for the same model, as an
    /// API-equivalent cost.
    private static func scanMuse(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot {
        let root = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".local/share/muse/sessions")
        let files = collectMuseSessionLogs(under: root)
        var aggregator = CostAggregator(tool: .muse, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .muse, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let projection = UsageIdentityProjection(.muse, now: now)

        for file in files {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .muse)
                return aggregator.snapshot(jsonlFilesFound: files.count)
            }
            let (mtime, size) = fileFingerprint(file)
            if let entry = cache.reusableEntry(for: file.path, mtime: mtime, size: size, projection: projection) {
                let priced: [PricedUsageEvent] = autoreleasepool {
                    let retained = retainedEvents(entry.events, cutoff: cutoff)
                    if retained.count != entry.events.count {
                        cache.store(retained, for: file.path, mtime: mtime, size: size)
                    }
                    var priced: [PricedUsageEvent] = []
                    priced.reserveCapacity(eventSink == nil ? 0 : retained.count)
                    for event in retained {
                        let optionalCost = costUSDIfPriceable(tool: .muse, event: event, pricing: pricing)
                        if eventSink != nil {
                            priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                        }
                        aggregator.add(at: event.date, model: event.model, input: event.input,
                                       output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
                    }
                    return priced
                }
                await emit(eventSink, tool: .muse, file: file, mtime: mtime, size: size, events: priced,
                           retainedSince: cutoff, usageParserVersion: entry.usageParserVersion)
                continue
            }

            let outcome: ([PricedUsageEvent], Bool) = autoreleasepool {
                let (parsed, didRead) = parseMuseSessionLog(file: file, cutoff: cutoff)
                var priced: [PricedUsageEvent] = []
                priced.reserveCapacity(eventSink == nil ? 0 : parsed.count)
                for event in parsed {
                    let optionalCost = costUSDIfPriceable(tool: .muse, event: event, pricing: pricing)
                    if eventSink != nil {
                        priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                    }
                    aggregator.add(at: event.date, model: event.model, input: event.input,
                                   output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
                }
                if didRead {
                    cache.store(parsed, for: file.path, mtime: mtime, size: size, usageParserVersion: projection.version)
                }
                return (priced, didRead)
            }
            if outcome.1 {
                await emit(eventSink, tool: .muse, file: file, mtime: mtime, size: size, events: outcome.0,
                           retainedSince: cutoff, usageParserVersion: projection.version)
            } else if let entry = cache.reusableEntry(for: file.path, mtime: mtime, size: size) {
                addCachedUsage(entry.events, tool: .muse, cutoff: cutoff, pricing: pricing, to: &aggregator)
            }
        }
        cache.prune(known: Set(files.map(\.path)), cutoff: cutoff)
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .muse)
        return aggregator.snapshot(jsonlFilesFound: files.count)
    }

    // MARK: - Devin

    /// Devin: the CLI and the desktop app write every session into one
    /// SQLite database, `~/.local/share/devin/cli/sessions.db`. Each model
    /// response is an assistant row in `message_nodes` whose
    /// `metadata.metrics` carries `input_tokens` (cached prefix included),
    /// `cache_read_tokens`, `cache_creation_tokens` and `output_tokens`, with
    /// the model id in `metadata.generation_model`.
    ///
    /// Compaction copies nodes, so one response can sit in several rows; the
    /// response's `request_id` is what counts once. Each response is priced by
    /// its model through the pricing pipeline (`CostUsagePricing.devinCostUSD`);
    /// a model no price list knows yet stays unpriced until one does.
    private static func scanDevin(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot {
        let database = devinDatabaseURL(homeDirectory: homeDirectory)
        var aggregator = CostAggregator(tool: .devin, now: now)
        guard FileManager.default.fileExists(atPath: database.path) else {
            return aggregator.snapshot(jsonlFilesFound: 0)
        }
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .devin, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let projection = UsageIdentityProjection(.devin, now: now)
        let (mtime, size) = sqliteDatabaseFingerprint(database)

        let events: [CostUsageScanCache.ParsedEvent]
        var didRead = true
        var usageParserVersion: Int?
        // A cache cooked before each session became its own ledger source
        // (`devinParserVersion` 1) is not replayed: its events carry no
        // `sourceKey`, and their rows would land on the database's key.
        if cache.parserVersion == devinParserVersion,
           let entry = cache.reusableEntry(for: database.path, mtime: mtime, size: size, projection: projection) {
            usageParserVersion = entry.usageParserVersion
            events = retainedEvents(entry.events, cutoff: cutoff)
            if events.count != entry.events.count {
                cache.store(events, for: database.path, mtime: mtime, size: size)
            }
        } else if let parsed = parseDevinDatabase(database, cutoff: cutoff) {
            usageParserVersion = projection.version
            events = parsed
            cache.store(
                parsed, for: database.path, mtime: mtime, size: size, usageParserVersion: projection.version
            )
            cache.parserVersion = devinParserVersion
        } else {
            // A failed metadata refresh can keep the numerics of a
            // matching cache from the current costing parser.
            if cache.parserVersion == devinParserVersion,
               let entry = cache.reusableEntry(for: database.path, mtime: mtime, size: size) {
                events = retainedEvents(entry.events, cutoff: cutoff)
            } else {
                events = []
            }
            didRead = false
        }

        var priced: [PricedUsageEvent] = []
        priced.reserveCapacity(eventSink == nil ? 0 : events.count)
        for event in events {
            let optionalCost = costUSDIfPriceable(tool: .devin, event: event, pricing: pricing)
            if eventSink != nil {
                priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
            }
            aggregator.add(at: event.date, model: event.model, input: event.input,
                           output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
        }
        if didRead {
            await emit(eventSink, tool: .devin, file: database, mtime: mtime, size: size, events: priced,
                       retainedSince: cutoff, usageParserVersion: usageParserVersion)
        }
        cache.prune(known: [database.path], cutoff: cutoff)
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .devin)
        return aggregator.snapshot(jsonlFilesFound: didRead || !events.isEmpty ? 1 : 0)
    }

    static func devinDatabaseURL(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".local/share/devin/cli/sessions.db")
    }

    /// The database and its `-wal` together: a response lands in the WAL
    /// long before a checkpoint touches the main file.
    private static func sqliteDatabaseFingerprint(_ database: URL) -> (Date, Int64) {
        let (mainTime, mainSize) = fileFingerprint(database)
        let wal = database.deletingLastPathComponent().appendingPathComponent(database.lastPathComponent + "-wal")
        guard FileManager.default.fileExists(atPath: wal.path) else { return (mainTime, mainSize) }
        let (walTime, walSize) = fileFingerprint(wal)
        return (max(mainTime, walTime), mainSize + walSize)
    }

    /// Every assistant response with token metrics, one per session and
    /// request. `nil` when the database could not be read.
    static func parseDevinDatabase(_ database: URL, cutoff: Date?) -> [CostUsageScanCache.ParsedEvent]? {
        let sql = """
            SELECT m.session_id,
                   json_extract(m.chat_message, '$.metadata.request_id'),
                   json_extract(m.chat_message, '$.metadata.metrics.input_tokens'),
                   json_extract(m.chat_message, '$.metadata.metrics.cache_read_tokens'),
                   json_extract(m.chat_message, '$.metadata.metrics.cache_creation_tokens'),
                   json_extract(m.chat_message, '$.metadata.metrics.output_tokens'),
                   json_extract(m.chat_message, '$.metadata.generation_model'),
                   json_extract(m.chat_message, '$.metadata.created_at'),
                   m.created_at,
                   m.node_id,
                   s.working_directory
            FROM message_nodes m
            JOIN sessions s ON s.id = m.session_id
            WHERE json_extract(m.chat_message, '$.role') = 'assistant'
              AND json_type(m.chat_message, '$.metadata.metrics') = 'object'
            ORDER BY m.row_id
            """
        return LiveSQLiteReader.read(at: database) { handle -> [CostUsageScanCache.ParsedEvent] in
            let statement = try LiveSQLiteReader.prepare(handle, sql)
            defer { sqlite3_finalize(statement) }
            var seen = Set<String>()
            var events: [CostUsageScanCache.ParsedEvent] = []
            var rows = 0
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
                rows += 1
                if rows > devinMaxRows { break }
                guard let sessionID = LiveSQLiteReader.text(statement, 0), !sessionID.isEmpty else { continue }
                let requestID = LiveSQLiteReader.text(statement, 1)
                let nodeID = sqlite3_column_int64(statement, 9)
                let key = "\(sessionID)|\(requestID ?? "node-\(nodeID)")"
                guard seen.insert(key).inserted else { continue }

                let inputTotal = max(0, Int(sqlite3_column_int64(statement, 2)))
                let cacheRead = max(0, Int(sqlite3_column_int64(statement, 3)))
                let cacheCreation = max(0, Int(sqlite3_column_int64(statement, 4)))
                let output = max(0, Int(sqlite3_column_int64(statement, 5)))
                guard inputTotal > 0 || output > 0 else { continue }

                let stamped = LiveSQLiteReader.text(statement, 7).flatMap(SessionParsing.date)
                let rowSeconds = sqlite3_column_int64(statement, 8)
                let date = stamped ?? Date(timeIntervalSince1970: TimeInterval(rowSeconds))
                if let cutoff, date < cutoff { continue }

                let model = LiveSQLiteReader.text(statement, 6)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : $0 } ?? "devin-unknown"
                let cached = min(inputTotal, cacheRead + cacheCreation)
                events.append(CostUsageScanCache.ParsedEvent(
                    date: date,
                    model: model,
                    input: inputTotal - cached,
                    output: output,
                    cache: cached,
                    cacheCreation: cacheCreation > 0 ? min(cacheCreation, cached) : nil,
                    sessionId: sessionID,
                    messageId: requestID ?? "node-\(nodeID)",
                    requestId: requestID,
                    // One database holds every session; each session is its
                    // own source in the ledger, replaced as a set.
                    sourceKey: devinSourceKey(sessionID: sessionID),
                    harness: .devin,
                    projectPath: LiveSQLiteReader.text(statement, 10).flatMap { $0.isEmpty ? nil : $0 },
                    nativeIdentity: UsageNativeIdentity("session-request", sessionID, requestID)
                ))
            }
            return events
        }
    }

    /// Version of the Devin projection, in `CostUsageScanCache.parserVersion`.
    /// v1 gives each event its session's `sourceKey`.
    static let devinParserVersion = 1

    static func devinSourceKey(sessionID: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "devin-session-v1", rawValue: sessionID)
    }

    /// A ceiling on rows read per pass; a local session store past it is
    /// pathological, and the pass stays bounded.
    static let devinMaxRows = 2_000_000

    // MARK: - Harnesses without a quota

    /// DeepSeek Harness, OpenCode, WorkBuddy and CodeBuddy Code draw on no
    /// quota Vibe Bar tracks (`Harness.quotaTool == nil`); their rows live
    /// under `ToolType.noQuotaHarness` and each names its harness. The token
    /// counts are agent-session-kit's (`SessionUsageReporting.tokenUsage`),
    /// read from the same session files the Sessions page lists:
    ///
    /// - DeepSeek Harness: one record per `assistant/message` the session
    ///   produced itself (a fork's inherited prefix is its source's).
    /// - OpenCode: one record per assistant message in `opencode.db`.
    /// - WorkBuddy / CodeBuddy Code: one record per reply from a log's
    ///   `providerData.usage`. **Not verified against real data** — no local
    ///   WorkBuddy session existed when this was written — so a reply whose
    ///   raw usage does not add up (`workBuddyImplausibleReplies`) is not
    ///   counted at all rather than counted wrong.
    ///
    /// Each session is a ledger source (`noQuotaHarnessSourceKey`), replaced
    /// as a set whenever its file changes. Records carry no cost; each is
    /// priced by its `<provider>/<model>` label
    /// (`CostUsagePricing.noQuotaHarnessPricing`), and a model no price table
    /// knows stays unpriced.
    ///
    /// `noQuotaHarnessParserVersion` is stored in
    /// `CostUsageScanCache.parserVersion`; v1 is the first projection.
    static let noQuotaHarnessParserVersion = 1

    /// The kit adapters whose sessions make up `.noQuotaHarness`.
    /// `WorkBuddySessionAdapter` covers CodeBuddy Code too (`~/.codebuddy`).
    static func noQuotaHarnessAdapters() -> [any SessionUsageReporting] {
        [DeepSeekHarnessSessionAdapter(), OpenCodeSessionAdapter(), WorkBuddySessionAdapter()]
    }

    static func scanNoQuotaHarnesses(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil,
        adapters: [any SessionUsageReporting] = noQuotaHarnessAdapters()
    ) async -> CostSnapshot {
        var discovery = DiscoveryOutcome()
        var files: [(adapter: any SessionUsageReporting, url: URL)] = []
        for adapter in adapters {
            noteRootsReadable(adapter.roots(homeDirectory: homeDirectory), discovery: &discovery)
            files += adapter.discoverSessionFiles(homeDirectory: homeDirectory).map { (adapter, $0) }
        }
        var aggregator = CostAggregator(tool: .noQuotaHarness, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .noQuotaHarness, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let projection = UsageIdentityProjection(.noQuotaHarness, now: now)
        let shouldReparse = cache.parserVersion != noQuotaHarnessParserVersion
        var allSessionsRead = discovery.isComplete
        var coverage = ScanCoverageRecorder(now: now, trackedDays: nil)

        for (adapter, file) in files {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .noQuotaHarness)
                var partial = aggregator.snapshot(jsonlFilesFound: files.count)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            var events: [CostUsageScanCache.ParsedEvent]
            var emitBatch = true
            var usageParserVersion: Int?
            var sessionSourceKey: String?
            var fingerprint: (mtime: Date, size: Int64)?
            if let print = adapter.changeFingerprint(fileURL: file) {
                fingerprint = (Date(timeIntervalSince1970: TimeInterval(print.mtimeNanos) / 1_000_000_000), print.size)
            }
            if let fingerprint, !shouldReparse,
               let entry = cache.reusableEntry(
                   for: file.path, mtime: fingerprint.mtime, size: fingerprint.size, projection: projection
               ) {
                usageParserVersion = entry.usageParserVersion
                events = retainedEvents(entry.events, cutoff: cutoff)
                if events.count != entry.events.count {
                    cache.store(events, for: file.path, mtime: fingerprint.mtime, size: fingerprint.size)
                }
            } else if let fingerprint, let parsed = parseNoQuotaHarnessSessionKeyed(adapter: adapter, file: file, cutoff: cutoff) {
                usageParserVersion = projection.version
                events = parsed.events
                sessionSourceKey = parsed.sourceKey
                cache.store(
                    parsed.events, for: file.path, mtime: fingerprint.mtime, size: fingerprint.size, usageParserVersion: projection.version
                )
            } else {
                // Unreadable, locked or gone: never cache an empty result and
                // never tell the ledger the session is empty.
                allSessionsRead = false
                events = shouldReparse ? [] : retainedEvents(cache.lastKnownEvents(for: file.path) ?? [], cutoff: cutoff)
                emitBatch = false
            }
            let lastWrite = fingerprint?.mtime ?? now
            if emitBatch { coverage.record(eventDates: events.lazy.map(\.date), lastWrite: lastWrite) }
            var priced: [PricedUsageEvent] = []
            priced.reserveCapacity(eventSink == nil ? 0 : events.count)
            for event in events {
                let optionalCost = costUSDIfPriceable(tool: .noQuotaHarness, event: event, pricing: pricing)
                if eventSink != nil {
                    priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                }
                aggregator.add(at: event.date, model: event.model, input: event.input,
                               output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
            }
            if emitBatch, let fingerprint {
                // The batch always names its session, even when the session
                // has nothing left to count: a batch under the file's own key
                // would never reach the rows stored under the session's.
                let sourceKey = events.first?.sourceKey ?? sessionSourceKey
                    ?? noQuotaHarnessSourceKey(adapter: adapter, file: file)
                await emit(eventSink, tool: .noQuotaHarness, file: file, mtime: fingerprint.mtime,
                           size: fingerprint.size, events: priced,
                           sourceKey: sourceKey, retainedSince: cutoff, usageParserVersion: usageParserVersion)
            }
        }
        if discovery.isComplete { cache.prune(known: Set(files.map(\.url.path)), cutoff: cutoff) }
        if !shouldReparse || allSessionsRead {
            cache.parserVersion = noQuotaHarnessParserVersion
        }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .noQuotaHarness)
        var snapshot = aggregator.snapshot(jsonlFilesFound: files.count)
        snapshot.scanCoverage = coverage.coverage(isComplete: allSessionsRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        return snapshot
    }

    /// The kit's discovery says nothing about directories it could not
    /// list, so each existing root is listed once here: a root that exists
    /// but cannot be read makes the pass incomplete. A missing root is a
    /// harness that is not installed.
    static func noteRootsReadable(_ roots: [URL], discovery: inout DiscoveryOutcome) {
        for root in roots {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                do {
                    _ = try FileManager.default.contentsOfDirectory(atPath: root.path)
                } catch {
                    discovery.note(error)
                }
            } else if !FileManager.default.isReadableFile(atPath: root.path) {
                discovery.isComplete = false
            }
        }
    }

    /// One session's events, or `nil` when it could not be read. A session
    /// with no usage yet is `[]`, which empties its rows like any source
    /// read empty.
    static func parseNoQuotaHarnessSession(
        adapter: any SessionUsageReporting,
        file: URL,
        cutoff: Date?
    ) -> [CostUsageScanCache.ParsedEvent]? {
        parseNoQuotaHarnessSessionKeyed(adapter: adapter, file: file, cutoff: cutoff)?.events
    }

    static func parseNoQuotaHarnessSessionKeyed(
        adapter: any SessionUsageReporting,
        file: URL,
        cutoff: Date?
    ) -> KitUsageSession? {
        parseKitUsageSessionKeyed(
            adapter: adapter, file: file, cutoff: cutoff,
            sourceKey: noQuotaHarnessSourceKey(harness:sessionID:),
            modelLabel: { record, harness in
                noQuotaHarnessModelLabel(provider: record.modelProvider, model: record.model, harness: harness)
            }
        )
    }

    /// A session's ledger source from its own identity, for a batch with no
    /// event to carry it; `nil` when the session cannot be read.
    static func noQuotaHarnessSourceKey(adapter: any SessionUsageReporting, file: URL) -> String? {
        guard let summary = try? adapter.extractMetadata(fileURL: file) else { return nil }
        return noQuotaHarnessSourceKey(harness: summary.effectiveHarness, sessionID: summary.sessionID)
    }

    /// One read session: its events and its ledger source, which a session
    /// with nothing left to count still has.
    struct KitUsageSession {
        let events: [CostUsageScanCache.ParsedEvent]
        let sourceKey: String
        /// Records the kit returned, counted ones or not. The kit answers
        /// `[]` both for a session with no usage and for one whose usage it
        /// could not read; a store that always records a total (Mistral
        /// Vibe's unified snapshot) treats `0` as not read.
        var recordCount = 0
    }

    /// One kit session's usage records as scanner events, each stamped with
    /// the session's source and project. `nil` when the session could not be
    /// read.
    static func parseKitUsageSession(
        adapter: any SessionUsageReporting,
        file: URL,
        cutoff: Date?,
        sourceKey makeSourceKey: (Harness, String) -> String,
        modelLabel: (SessionTokenUsage, Harness) -> String
    ) -> [CostUsageScanCache.ParsedEvent]? {
        parseKitUsageSessionKeyed(
            adapter: adapter, file: file, cutoff: cutoff, sourceKey: makeSourceKey, modelLabel: modelLabel
        )?.events
    }

    static func parseKitUsageSessionKeyed(
        adapter: any SessionUsageReporting,
        file: URL,
        cutoff: Date?,
        sourceKey makeSourceKey: (Harness, String) -> String,
        modelLabel: (SessionTokenUsage, Harness) -> String
    ) -> KitUsageSession? {
        guard let summary = try? adapter.extractMetadata(fileURL: file),
              let records = try? adapter.tokenUsage(fileURL: file)
        else { return nil }
        let harness = summary.effectiveHarness
        let sourceKey = makeSourceKey(harness, summary.sessionID)
        // A reply with no id cannot be matched to its raw line; when any such
        // line of the log is implausible (`""`), every id-less reply is
        // dropped too.
        let workBuddy: WorkBuddyUsageProjection?
        if adapter.provider == .workBuddy, file.pathExtension == "jsonl" {
            guard let replies = workBuddyUsageProjection(in: file) else { return nil }
            workBuddy = replies
        } else {
            workBuddy = nil
        }
        let implausible = workBuddy?.implausible ?? []
        var events: [CostUsageScanCache.ParsedEvent] = []
        for (index, record) in records.enumerated() {
            if !implausible.isEmpty {
                if let id = record.requestID {
                    if implausible.contains(id) { continue }
                } else if implausible.contains("") {
                    continue
                }
            }
            let fresh = record.inputTokens
            let output = record.outputTokens + record.reasoningTokens
            let cache = record.cacheReadTokens + record.cacheWriteTokens
            guard fresh > 0 || output > 0 || cache > 0 else { continue }
            // A running session total is dated at the session's start, the
            // one date that does not move as the session grows.
            let stamped = record.isSessionTotal
                ? (summary.createdAt ?? record.timestamp)
                : (record.timestamp ?? summary.lastActiveAt ?? summary.createdAt)
            guard let date = stamped else { continue }
            if let cutoff, date < cutoff { continue }
            let requestID = record.requestID ?? (record.isSessionTotal ? summary.sessionID : "record-\(index)")
            let rawWorkBuddySession = record.requestID.flatMap { workBuddy?.sessionsByReply[$0] }
            let nativeSession = workBuddy == nil ? summary.sessionID : rawWorkBuddySession
            let nativeIdentity: UsageNativeIdentity?
            switch harness {
            case .openCode, .workBuddy, .codeBuddy:
                nativeIdentity = record.isSessionTotal ? nil
                    : UsageNativeIdentity("session-reply", nativeSession, record.requestID)
            default:
                nativeIdentity = nil
            }
            events.append(CostUsageScanCache.ParsedEvent(
                date: date,
                model: modelLabel(record, harness),
                input: fresh,
                output: output,
                cache: cache,
                cacheCreation: record.cacheWriteTokens > 0 ? record.cacheWriteTokens : nil,
                sessionId: summary.sessionID,
                messageId: requestID,
                requestId: record.requestID,
                sourceKey: sourceKey,
                harness: harness,
                projectPath: summary.projectDir.flatMap { $0.isEmpty ? nil : $0 },
                nativeIdentity: nativeIdentity,
                nativeSessionId: rawWorkBuddySession
            ))
        }
        return KitUsageSession(events: events, sourceKey: sourceKey, recordCount: records.count)
    }

    /// The ledger identity of one session of a harness without a quota.
    static func noQuotaHarnessSourceKey(harness: Harness, sessionID: String) -> String {
        PrivacyPreservingHash.fileComponent(
            prefix: "no-quota-harness-session-v1", rawValue: "\(harness.rawValue)|\(sessionID)"
        )
    }

    /// `<provider>/<model>` as the store recorded them, the label a row is
    /// shown and priced by (`CostUsagePricing.noQuotaHarnessPricing`). A
    /// model id that already leads with its provider is not prefixed twice;
    /// a record without a model is `<harness>-unknown`, never priced.
    static func noQuotaHarnessModelLabel(provider: String?, model: String?, harness: Harness) -> String {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedModel.isEmpty else { return "\(harness.rawValue)-unknown" }
        let trimmedProvider = provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedProvider.isEmpty,
              !trimmedModel.lowercased().hasPrefix(trimmedProvider.lowercased() + "/")
        else { return trimmedModel }
        return "\(trimmedProvider)/\(trimmedModel)"
    }

    /// Ceiling on one WorkBuddy log read for the plausibility check.
    static let workBuddyMaxLogBytes: Int64 = 512 * 1_048_576

    private struct WorkBuddyUsageProjection {
        let implausible: Set<String>
        let sessionsByReply: [String: String]
    }

    /// The native session IDs and the `providerData.messageId`s whose usage
    /// does not add up, or `nil` when the log could not be read. The kit's
    /// token mapping for WorkBuddy is unverified, so a shape that cannot be
    /// a real bill is left out rather than priced: cached plus written input
    /// above the whole input, a `totalTokens` that matches neither
    /// `input + output` nor the parts summed, or a negative count. A
    /// reply without an id that is implausible is reported under `""`.
    private static func workBuddyUsageProjection(in file: URL) -> WorkBuddyUsageProjection? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value,
              size <= workBuddyMaxLogBytes
        else { return nil }
        // The kit keeps the last usage line of a reply, so that line is the
        // one judged.
        var lastPlausible: [String: Bool] = [:]
        var sessionsByReply: [String: String] = [:]
        var implausibleWithoutID = false
        let completed = forEachJSONLLine(in: file) { line in
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let providerData = object["providerData"] as? [String: Any],
                  let usage = providerData["usage"] as? [String: Any]
            else { return }
            let plausible = workBuddyUsageIsPlausible(usage)
            if let id = providerData["messageId"] as? String, !id.isEmpty {
                lastPlausible[id] = plausible
                sessionsByReply[id] = object["sessionId"] as? String
            } else if !plausible {
                implausibleWithoutID = true
            }
        }
        guard completed else { return nil }
        var implausible = Set(lastPlausible.filter { !$0.value }.keys)
        if implausibleWithoutID { implausible.insert("") }
        return WorkBuddyUsageProjection(implausible: implausible, sessionsByReply: sessionsByReply)
    }

    static func workBuddyUsageIsPlausible(_ usage: [String: Any]) -> Bool {
        func count(_ keys: String...) -> Int? {
            for key in keys {
                if let value = usage[key] { return anyIntOrNil(value) }
            }
            return nil
        }
        func detail(_ key: String) -> Int {
            var total = 0
            for container in ["inputTokensDetails", "input_tokens_details"] {
                if let one = usage[container] as? [String: Any] {
                    total += anyIntOrNil(one[key]) ?? 0
                } else if let list = usage[container] as? [[String: Any]] {
                    total += list.reduce(0) { $0 + (anyIntOrNil($1[key]) ?? 0) }
                }
            }
            return total
        }
        let input = count("inputTokens", "input_tokens") ?? 0
        let output = count("outputTokens", "output_tokens") ?? 0
        let cached = detail("cached_tokens")
        let written = count("cacheCreationTokens", "cache_creation_input_tokens") ?? 0
        guard input >= 0, output >= 0, cached >= 0, written >= 0 else { return false }
        guard cached + written <= input else { return false }
        if let total = count("totalTokens", "total_tokens") {
            guard total == input + output || total == input + output + written else { return false }
        }
        return true
    }

    private static func anyIntOrNil(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            guard double.isFinite, double.rounded() == double, abs(double) < 1e15 else { return nil }
            return Int(double)
        case let string as String:
            return Int(string)
        default:
            return nil
        }
    }

    // MARK: - Mistral Vibe

    /// Mistral Vibe: each session is a directory
    /// `~/.vibe/logs/session/session_<utc>_<id8>/` whose `meta.json` holds the
    /// session's running totals (`stats.session_prompt_tokens`, cached prefix
    /// included, `session_cached_tokens`, `session_completion_tokens`) and the
    /// model its alias resolved to (`config.models[active_model].name`).
    /// Sub-agents run their own loop and keep their own totals in
    /// `<parent>/agents/<agent>_<utc>_<id8>/meta.json`, so both count.
    ///
    /// The log has no per-turn usage — `messages.jsonl` carries neither
    /// usage nor timestamps, and `stats.last_turn_*` is only the latest turn
    /// — so a session is one event holding its running totals. That event is
    /// dated at the session's `start_time`, which never moves: dated at its
    /// last save, a session that grew past midnight moved to the new day,
    /// and the cost history's max-merge kept the old day's total as well. A
    /// long session's whole usage therefore lands on the day it began. The
    /// ledger replaces the session's row whenever `meta.json` changes (one
    /// row per session, see `UsageEventLedger.ingest`). Priced at Mistral's
    /// API rates as an API-equivalent cost.
    ///
    /// `mistralVibeParserVersion` v1 is the move from `end_time` to
    /// `start_time`, stored in `CostUsageScanCache.parserVersion`.
    static let mistralVibeParserVersion = 1

    private static func scanMistralVibe(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil
    ) async -> CostSnapshot {
        let root = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".vibe/logs/session", isDirectory: true)
        var discovery = DiscoveryOutcome()
        let files = collectMistralVibeMetaFiles(under: root, discovery: &discovery)
        let unifiedAdapter = MistralVibeSessionAdapter()
        let unifiedRoot = root.appendingPathComponent(mistralVibeUnifiedDirectoryName, isDirectory: true)
        noteRootsReadable([unifiedRoot], discovery: &discovery)
        let unifiedFiles = unifiedAdapter.discoverSessionFiles(homeDirectory: homeDirectory)
            .filter { $0.lastPathComponent == mistralVibeUnifiedCurrentFileName }
        var aggregator = CostAggregator(tool: .mistralVibe, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .mistralVibe, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let shouldReparse = cache.parserVersion != mistralVibeParserVersion
        var allSessionsRead = discovery.isComplete
        var coverage = ScanCoverageRecorder(now: now, trackedDays: nil)

        // The unified copies first: a legacy session counts as moved only
        // once its unified copy was actually read this pass.
        var readUnifiedIDs: Set<String> = []
        var unreadUnified: [String: [CostUsageScanCache.ParsedEvent]] = [:]
        for file in unifiedFiles {
            let sessionID = file.deletingLastPathComponent().lastPathComponent.lowercased()
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .mistralVibe)
                var partial = aggregator.snapshot(jsonlFilesFound: files.count + unifiedFiles.count)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            guard let print = unifiedAdapter.changeFingerprint(fileURL: file) else {
                allSessionsRead = false
                unreadUnified[sessionID] = shouldReparse
                    ? [] : retainedEvents(cache.lastKnownEvents(for: file.path) ?? [], cutoff: cutoff)
                continue
            }
            let mtime = Date(timeIntervalSince1970: TimeInterval(print.mtimeNanos) / 1_000_000_000)
            var events: [CostUsageScanCache.ParsedEvent]
            var emitBatch = true
            if !shouldReparse, let cached = cache.reusable(for: file.path, mtime: mtime, size: print.size) {
                events = retainedEvents(cached, cutoff: cutoff)
                if events.count != cached.count {
                    cache.store(events, for: file.path, mtime: mtime, size: print.size)
                }
            } else if let parsed = parseKitUsageSessionKeyed(
                adapter: unifiedAdapter, file: file, cutoff: cutoff,
                sourceKey: { _, sessionID in mistralVibeUnifiedSourceKey(sessionID: sessionID) },
                modelLabel: { record, _ in
                    // The store keeps an alias, not a model id, unless a
                    // `meta.json` names one; an alias is never priced.
                    record.model.flatMap { $0.isEmpty ? nil : $0 } ?? "mistral-vibe-unknown"
                }
            ), parsed.recordCount > 0 {
                // A unified snapshot always carries the session's running
                // total; none at all means its projection was not read.
                events = parsed.events
                cache.store(parsed.events, for: file.path, mtime: mtime, size: print.size)
            } else {
                // Not readable this pass: the legacy copy, if any, keeps
                // standing in for it (below), and the pass is incomplete.
                allSessionsRead = false
                unreadUnified[sessionID] = shouldReparse
                    ? [] : retainedEvents(cache.lastKnownEvents(for: file.path) ?? [], cutoff: cutoff)
                emitBatch = false
                continue
            }
            readUnifiedIDs.insert(sessionID)
            if emitBatch, let first = events.lazy.map(\.date).min() {
                coverage.record(start: first, lastWrite: mtime)
            }
            var priced: [PricedUsageEvent] = []
            priced.reserveCapacity(eventSink == nil ? 0 : events.count)
            for event in events {
                let optionalCost = costUSDIfPriceable(tool: .mistralVibe, event: event, pricing: pricing)
                if eventSink != nil {
                    priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                }
                aggregator.add(at: event.date, model: event.model, input: event.input,
                               output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
            }
            if emitBatch {
                await emit(eventSink, tool: .mistralVibe, file: file, mtime: mtime, size: print.size,
                           events: priced, sourceKey: mistralVibeUnifiedSourceKey(sessionID: sessionID),
                           retainedSince: cutoff)
            }
        }
        var legacyCountedIDs: Set<String> = []
        for file in files {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .mistralVibe)
                var partial = aggregator.snapshot(jsonlFilesFound: files.count)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            let (mtime, size) = fileFingerprint(file)
            var events: [CostUsageScanCache.ParsedEvent]
            var emitBatch = true
            if !shouldReparse, let cached = cache.reusable(for: file.path, mtime: mtime, size: size) {
                events = retainedEvents(cached, cutoff: cutoff)
                if events.count != cached.count {
                    cache.store(events, for: file.path, mtime: mtime, size: size)
                }
            } else {
                switch parseMistralVibeMeta(file: file, cutoff: cutoff) {
                case .session(let parsed):
                    events = parsed
                    cache.store(parsed, for: file.path, mtime: mtime, size: size)
                case .unreadable:
                    // A `meta.json` caught mid-write, locked or gone: the
                    // same rule as every other scanner — never cache an
                    // empty result against the live fingerprint, never tell
                    // the ledger the session is empty.
                    allSessionsRead = false
                    events = shouldReparse ? [] : retainedEvents(cache.lastKnownEvents(for: file.path) ?? [], cutoff: cutoff)
                    emitBatch = false
                case .unusable:
                    // Read, but nothing this parser can count: a session
                    // that has not saved its totals yet, one with no date,
                    // or one that began before the retention cutoff. That
                    // is not "the session is now empty", so the ledger is
                    // not told anything and its rows stay; the pass is still
                    // complete, since there is nothing more to read.
                    events = shouldReparse ? [] : retainedEvents(cache.lastKnownEvents(for: file.path) ?? [], cutoff: cutoff)
                    emitBatch = false
                }
            }
            let legacyID = events.first?.sessionId?.lowercased()
            if let legacyID, readUnifiedIDs.contains(legacyID) {
                // Superseded by its unified-store copy. An empty batch under a
                // fixed fingerprint clears the rows this source wrote before
                // the move, once; the unified source carries the session now.
                await emit(eventSink, tool: .mistralVibe, file: file,
                           mtime: Self.mistralVibeSupersededFingerprint.mtime,
                           size: Self.mistralVibeSupersededFingerprint.size, events: [],
                           sourceKey: mistralVibeSourceKey(for: file), retainedSince: cutoff)
                continue
            }
            if let legacyID { legacyCountedIDs.insert(legacyID) }
            // A session covers its start day (where its event is dated)
            // through its last save — the days the old end-dated rule could
            // have put it on.
            if emitBatch, let first = events.lazy.map(\.date).min() {
                coverage.record(start: first, lastWrite: mtime)
            }
            var priced: [PricedUsageEvent] = []
            priced.reserveCapacity(eventSink == nil ? 0 : events.count)
            for event in events {
                let optionalCost = costUSDIfPriceable(tool: .mistralVibe, event: event, pricing: pricing)
                if eventSink != nil {
                    priced.append(PricedUsageEvent(event: event, costUSD: optionalCost))
                }
                aggregator.add(at: event.date, model: event.model, input: event.input,
                               output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
            }
            if emitBatch {
                await emit(eventSink, tool: .mistralVibe, file: file, mtime: mtime, size: size, events: priced,
                           sourceKey: mistralVibeSourceKey(for: file), retainedSince: cutoff)
            }
        }
        // A unified session that could not be read keeps its last known
        // usage in the total — unless its legacy copy already stood in.
        for (sessionID, events) in unreadUnified where !legacyCountedIDs.contains(sessionID) {
            for event in events {
                let optionalCost = costUSDIfPriceable(tool: .mistralVibe, event: event, pricing: pricing)
                aggregator.add(at: event.date, model: event.model, input: event.input,
                               output: event.output, cache: event.cache, costUSD: optionalCost ?? 0)
            }
        }
        if discovery.isComplete { cache.prune(known: Set((files + unifiedFiles).map(\.path)), cutoff: cutoff) }
        if !shouldReparse || allSessionsRead {
            cache.parserVersion = mistralVibeParserVersion
        }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .mistralVibe)
        var snapshot = aggregator.snapshot(jsonlFilesFound: files.count + unifiedFiles.count)
        snapshot.scanCoverage = coverage.coverage(isComplete: allSessionsRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        return snapshot
    }

    static let mistralVibeUnifiedDirectoryName = "unified"
    static let mistralVibeUnifiedCurrentFileName = "CURRENT"

    /// The fingerprint a superseded legacy session is re-ingested under. No
    /// real file has it, so the empty batch reaches the ledger once and every
    /// later pass is a no-op.
    static let mistralVibeSupersededFingerprint = (mtime: Date(timeIntervalSince1970: 0), size: Int64(-1))

    /// The ledger identity of a unified-store session (`unified/<id>/`):
    /// its session id, which is also its directory's name.
    static func mistralVibeUnifiedSourceKey(sessionID: String) -> String {
        PrivacyPreservingHash.fileComponent(prefix: "mistral-vibe-unified-v1", rawValue: sessionID.lowercased())
    }

    /// The ledger identity of a Vibe session: its directory's name
    /// (`session_<utc>_<id8>`, or `<agent>_<utc>_<id8>` for a sub-agent),
    /// which stays the same wherever the directory is moved.
    static func mistralVibeSourceKey(for file: URL) -> String {
        PrivacyPreservingHash.fileComponent(
            prefix: "mistral-vibe-session-v1",
            rawValue: file.deletingLastPathComponent().lastPathComponent
        )
    }

    /// Every session `meta.json`, sub-agent sessions included; the `active/`
    /// lease directory and anything symlinked are not sessions.
    static func collectMistralVibeMetaFiles(under root: URL) -> [URL] {
        var discovery = DiscoveryOutcome()
        return collectMistralVibeMetaFiles(under: root, discovery: &discovery)
    }

    static func collectMistralVibeMetaFiles(under root: URL, discovery: inout DiscoveryOutcome) -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let failures = DiscoveryOutcome.Recorder()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles],
            errorHandler: failures.handler
        ) else {
            discovery.isComplete = false
            return []
        }
        defer { discovery.merge(failures) }
        var out: [URL] = []
        for case let url as URL in enumerator {
            if url.lastPathComponent == "active" {
                enumerator.skipDescendants()
                continue
            }
            guard url.lastPathComponent == "meta.json" else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            out.append(url)
        }
        return out.sorted { $0.path < $1.path }
    }

    static let mistralVibeMaxMetaBytes = 16 * 1_048_576

    /// What one `meta.json` says.
    enum MistralVibeMeta {
        /// The session's one event — `[]` for a session whose saved totals
        /// are genuinely zero, which empties its rows like any source read
        /// empty.
        case session([CostUsageScanCache.ParsedEvent])
        /// Not readable as JSON: empty, oversized, locked, half-written.
        case unreadable
        /// Read, but nothing to count and nothing said about the session's
        /// rows: no `session_id` / `stats` yet, no date, or a session that
        /// began before the retention cutoff.
        case unusable
    }

    static func parseMistralVibeMeta(file: URL, cutoff: Date?) -> MistralVibeMeta {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue,
              size > 0, size <= mistralVibeMaxMetaBytes,
              let data = try? Data(contentsOf: file),
              let meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .unreadable }
        guard let sessionID = (meta["session_id"] as? String).flatMap({ $0.isEmpty ? nil : $0 }),
              let stats = meta["stats"] as? [String: Any]
        else { return .unusable }
        // `start_time` first: it is the one date that does not move as the
        // session grows (see `scanMistralVibe`).
        guard let date = [meta["start_time"], meta["end_time"]]
            .compactMap({ ($0 as? String).flatMap(SessionParsing.date) })
            .first
        else { return .unusable }
        if let cutoff, date < cutoff { return .unusable }
        let prompt = max(0, anyInt(stats["session_prompt_tokens"]))
        let cached = min(prompt, max(0, anyInt(stats["session_cached_tokens"])))
        let completion = max(0, anyInt(stats["session_completion_tokens"]))
        guard prompt > 0 || completion > 0 else { return .session([]) }

        let config = meta["config"] as? [String: Any]
        let alias = (config?["active_model"] as? String) ?? ""
        // Vibe writes `models` keyed by alias; a list of `{alias, name}`
        // entries is the other spelling its config accepts.
        let entry: [String: Any]?
        if let keyed = config?["models"] as? [String: Any] {
            entry = keyed[alias] as? [String: Any]
        } else if let listed = config?["models"] as? [[String: Any]] {
            entry = listed.first { ($0["alias"] as? String) == alias }
        } else {
            entry = nil
        }
        let resolved = (entry?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let environment = meta["environment"] as? [String: Any]
        return .session([CostUsageScanCache.ParsedEvent(
            date: date,
            model: resolved ?? (alias.isEmpty ? "mistral-vibe-unknown" : alias),
            input: prompt - cached,
            output: completion,
            cache: cached,
            sessionId: sessionID,
            messageId: sessionID,
            harness: .mistralVibe,
            projectPath: (environment?["working_directory"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )])
    }

    static let museSubagentDirectoryName = "subagent"

    /// Every `session.jsonl` under the Muse sessions root, children included.
    /// Hidden directories (`.msp-view-v1`, lock markers) are skipped and
    /// symlinks are never followed.
    static func collectMuseSessionLogs(under root: URL) -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path),
              let enumerator = FileManager.default.enumerator(
                  at: root,
                  includingPropertiesForKeys: [
                      .isRegularFileKey, .isSymbolicLinkKey,
                      .contentModificationDateKey, .fileSizeKey
                  ],
                  options: [.skipsHiddenFiles]
              )
        else { return [] }
        var out: [URL] = []
        for case let url as URL in enumerator where url.lastPathComponent == "session.jsonl" {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            out.append(url)
        }
        return out.sorted { $0.path < $1.path }
    }

    /// The conversation a log belongs to: its own directory, or — for a
    /// child under `<parent>/subagent/<child>/` — the parent's.
    static func museConversationDirectory(for log: URL) -> URL {
        let directory = log.deletingLastPathComponent()
        let container = directory.deletingLastPathComponent()
        guard container.lastPathComponent == museSubagentDirectoryName else { return directory }
        return container.deletingLastPathComponent()
    }

    static func parseMuseSessionLog(
        file: URL,
        cutoff: Date?
    ) -> ([CostUsageScanCache.ParsedEvent], Bool) {
        let conversation = museConversationDirectory(for: file)
        let sessionId = conversation.lastPathComponent
        // A child's log carries no workspace of its own; the parent's does.
        var projectPath: String? = conversation.path == file.deletingLastPathComponent().path
            ? nil
            : museWorkspaceRoot(in: conversation.appendingPathComponent("session.jsonl"))
        var parsed: [CostUsageScanCache.ParsedEvent] = []
        let didRead = forEachJSONLLine(in: file) { lineData in
            autoreleasepool {
                // Unquoted: inside a `retained_frame` the record travels as an
                // escaped string, where the name sits between `\"` pairs.
                let isUsage = lineData.contains(asciiSequence: "model_completed")
                let isMetadata = projectPath == nil
                    && lineData.contains(asciiSequence: "runtime.session.metadata")
                guard isUsage || isMetadata,
                      let raw = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
                else { return }
                for record in museRecords(in: raw) {
                    if projectPath == nil, let root = museWorkspaceRoot(record) {
                        projectPath = root
                    }
                    guard let event = museUsageEvent(
                        record, sessionId: sessionId, projectPath: projectPath
                    ), isRetained(event.date, cutoff: cutoff) else { continue }
                    parsed.append(event)
                }
            }
        }
        return (parsed, didRead)
    }

    /// The records one log line holds: itself, or a `retained_frame`'s
    /// children, which travel as `record_json` strings.
    private static func museRecords(in line: [String: Any]) -> [[String: Any]] {
        guard let children = line["children"] as? [[String: Any]] else { return [line] }
        return children.compactMap { child in
            guard let json = child["record_json"] as? String else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
    }

    private static func museWorkspaceRoot(_ record: [String: Any]) -> String? {
        guard record["payload_type"] as? String == "runtime.session.metadata",
              let payload = record["payload"] as? [String: Any],
              let inner = payload["record"] as? [String: Any]
        else { return nil }
        return UsageProjectIdentity.normalizedPath(inner["workspace_root"] as? String)
    }

    /// The parent's workspace, read from the head of its log only.
    private static func museWorkspaceRoot(in log: URL) -> String? {
        for line in JSONLHeadTail.headLines(url: log, count: 8) {
            guard let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            for record in museRecords(in: raw) {
                if let root = museWorkspaceRoot(record) { return root }
            }
        }
        return nil
    }

    private static func museUsageEvent(
        _ record: [String: Any],
        sessionId: String,
        projectPath: String?
    ) -> CostUsageScanCache.ParsedEvent? {
        guard record["payload_type"] as? String == "runtime.session",
              let payload = record["payload"] as? [String: Any],
              payload["kind"] as? String == "run",
              let event = payload["event"] as? [String: Any],
              event["kind"] as? String == "model_completed",
              let usage = event["usage"] as? [String: Any],
              let recordedAt = record["recorded_at"] as? NSNumber
        else { return nil }
        let inputTotal = anyInt(usage["input_tokens"])
        let cached = max(anyInt(usage["cached_tokens"]), anyInt(usage["cache_read_tokens"]))
        let output = anyInt(usage["output_tokens"])
        guard inputTotal > 0 || output > 0 else { return nil }
        let stream = record["stream"] as? [String: Any]
        let nativeSessionId = stream?["kind"] as? String == "session" ? stream?["id"] as? String : nil
        return CostUsageScanCache.ParsedEvent(
            date: Date(timeIntervalSince1970: recordedAt.doubleValue / 1_000_000),
            model: (event["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "muse-unknown",
            input: max(0, inputTotal - cached),
            output: output,
            cache: cached,
            sessionId: sessionId,
            messageId: record["id"] as? String,
            harness: .museCode,
            projectPath: projectPath,
            nativeIdentity: UsageNativeIdentity("stream-record", nativeSessionId, record["id"] as? String),
            nativeSessionId: nativeSessionId
        )
    }

    /// What `summary.json` says about a session that its usage needs.
    private struct GrokSessionSummary {
        var sessionId: String?
        var cwd: String?
        var createdAt: Date?
        var parentSessionId: String?
        var currentModel: String?
    }

    private struct GrokModelChange {
        let date: Date
        let model: String
    }

    /// Grok CLI's normal layout is
    /// `<root>/<url-encoded cwd>/<session uuid>/{updates,events}.jsonl`, but a
    /// tree can also hold migrated or legacy entries at other depths, and the
    /// two shapes coexist.
    ///
    /// So this is a depth-first walk that **stops at the first directory that
    /// is itself a session** — one that holds an `updates.jsonl` /
    /// `events.jsonl` — and otherwise descends into that directory's
    /// subdirectories, up to `grokMaxSearchDepth`. In the common tree that
    /// costs exactly one listing per cwd directory plus one per session and
    /// never opens a session's contents, where the previous recursive
    /// enumerator visited all ~54k entries (every `chat_history.jsonl`,
    /// `summary.json`, `signals.json` and nested artefact) and asked the
    /// filesystem for symlink / regular-file flags on each. A deeper entry
    /// alongside standard ones is still found: the old "recurse only when the
    /// fast walk found nothing" fallback silently dropped it, and the cache
    /// prune that follows then deleted its previously cached events.
    private static func collectGrokUpdatesFiles(under root: URL, discovery: inout DiscoveryOutcome) -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        var out: [URL] = []
        collectGrokStreams(in: root, depth: 0, into: &out, discovery: &discovery)
        return out
    }

    /// Depth bound on the walk above. The real layout needs 2 (cwd, then
    /// session); the headroom covers migrated trees without letting a
    /// pathological directory turn this back into an unbounded sweep.
    private static let grokMaxSearchDepth = 6

    private static let grokDirectoryKeys: [URLResourceKey] = [
        .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
        .contentModificationDateKey, .fileSizeKey
    ]

    private static func collectGrokStreams(
        in directory: URL, depth: Int, into out: inout [URL], discovery: inout DiscoveryOutcome
    ) {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: grokDirectoryKeys,
                options: [.skipsHiddenFiles]
            )
        } catch {
            discovery.note(error)
            return
        }
        // A directory holding a stream *is* the session; its own contents are
        // transcript artefacts, not more sessions.
        if let stream = grokPreferredStream(in: entries) {
            out.append(stream)
            return
        }
        guard depth < grokMaxSearchDepth else { return }
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            // Symlinked directories are skipped for the same reason
            // `collectJSONL` skips symlinked files — they can resolve outside
            // `~/.grok`, and they are how a walk finds a cycle.
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            collectGrokStreams(in: entry, depth: depth + 1, into: &out, discovery: &discovery)
        }
    }

    /// Prefer `updates.jsonl` when both streams exist for one session.
    private static func grokPreferredStream(in entries: [URL]) -> URL? {
        var events: URL?
        for url in entries {
            let name = url.lastPathComponent
            guard name == "updates.jsonl" || name == "events.jsonl" else { continue }
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isRegularFile == false { continue }
            if name == "updates.jsonl" { return url }
            events = url
        }
        return events
    }

    private static func grokHostUsageFiles(under root: URL, discovery: inout DiscoveryOutcome) -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path),
              (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return [] }
        do {
            let directories = try FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: grokDirectoryKeys, options: [.skipsHiddenFiles])
            return directories.compactMap { directory in
                guard let entry = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      entry.isDirectory == true, entry.isSymbolicLink != true else { return nil }
                let url = directory.appendingPathComponent("usage.json")
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return url
            }
        } catch { discovery.note(error); return [] }
    }

    /// Unified Grok Build stores cumulative session totals alongside its
    /// turns. Only the per-turn model rows are additive. Reasoning and cache
    /// reads are already part of output and input respectively.
    private static func parseGrokHostUsage(_ file: URL, cutoff: Date?) -> [CostUsageScanCache.ParsedEvent]? {
        guard fileFingerprint(file).1 <= 64 * 1024 * 1024,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let session = root["sessionId"] as? String,
              session == file.deletingLastPathComponent().lastPathComponent,
              let turns = root["turns"] as? [[String: Any]] else { return nil }
        var events: [CostUsageScanCache.ParsedEvent] = []
        for turn in turns {
            guard let id = normalizedNonEmpty(turn["turnId"] as? String),
                  let stamp = turn["endedAt"] as? String, let date = parseISO(stamp) else { return nil }
            guard isRetained(date, cutoff: cutoff) else { continue }
            var rows = turn["modelUsage"] as? [String: [String: Any]] ?? [:]
            if rows.isEmpty, let model = turn["primaryModelId"] as? String { rows[model] = turn }
            for model in rows.keys.sorted() {
                guard let counts = rows[model], !model.isEmpty else { continue }
                let calls = anyInt(counts["modelCalls"] ?? turn["modelCalls"])
                if let event = grokUsageEvent(counts, date: date, model: model, eventId: id,
                    sessionId: session, projectPath: nil, nativeIdentity: UsageNativeIdentity("event-model", id, model),
                    aggregatesCalls: calls > 1) {
                    events.append(event)
                }
            }
        }
        return events
    }

    /// Every `turn_completed` usage of one session, one event per model, or
    /// `nil` when the file could not be read. One pass over the file; only
    /// lines naming `turn_completed` are JSON-decoded.
    private static func parseGrokUpdatesFile(
        file: URL,
        cutoff: Date?
    ) -> [CostUsageScanCache.ParsedEvent]? {
        let sessionDirectory = file.deletingLastPathComponent()
        let summary = grokSessionSummary(in: sessionDirectory)
        let fallbackSessionId = summary.sessionId ?? sessionDirectory.lastPathComponent
        let projectPath = UsageProjectIdentity.normalizedPath(summary.cwd)
        // What a fork copied from its source is older than the fork; Grok
        // stamps `created_at` with sub-second precision and the lines with
        // whole seconds, so compare at whole seconds.
        let ownLinesSince: Date? = summary.parentSessionId == nil
            ? nil
            : summary.createdAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
        // Only a turn without `modelUsage` needs the session's model, and
        // finding it may read other files; do that at most once.
        var resolvedFallbackModel: String?
        func fallbackModel() -> String {
            if let resolvedFallbackModel { return resolvedFallbackModel }
            let model = summary.currentModel ?? grokSessionModel(in: sessionDirectory) ?? "grok-build"
            resolvedFallbackModel = model
            return model
        }
        var seen: Set<String> = []
        var events: [CostUsageScanCache.ParsedEvent] = []
        let didRead = forEachJSONLLine(in: file) { lineData in
            autoreleasepool {
                guard !lineData.isEmpty,
                      lineData.contains(asciiSequence: "turn_completed"),
                      let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                      let params = obj["params"] as? [String: Any],
                      let update = params["update"] as? [String: Any],
                      update["sessionUpdate"] as? String == "turn_completed"
                else { return }
                let meta = params["_meta"] as? [String: Any]
                guard let date = grokLineDate(meta: meta, line: obj) else { return }
                if let ownLinesSince, date < ownLinesSince { return }
                guard isRetained(date, cutoff: cutoff) else { return }
                let eventId = normalizedNonEmpty(meta?["eventId"] as? String)
                let sessionId = firstNonEmptyString(params["sessionId"]) ?? fallbackSessionId
                guard let usage = update["usage"] as? [String: Any] else {
                    // A turn that ended in an error carries no usage: one
                    // failed request of no tokens, under the session's model.
                    guard update["stop_reason"] as? String == "error" else { return }
                    let model = fallbackModel()
                    if let eventId, !seen.insert("\(eventId)\u{0}\(model)").inserted { return }
                    events.append(CostUsageScanCache.ParsedEvent(
                        date: date, model: model, input: 0, output: 0, cache: 0,
                        sessionId: sessionId, messageId: eventId, harness: .grokBuild,
                        projectPath: projectPath, requestStatus: .failed
                    ))
                    return
                }
                let rows: [(String, [String: Any])]
                let perModel = usage["modelUsage"] as? [String: Any]
                let hasNativeModels = perModel?.isEmpty == false
                if let perModel, hasNativeModels {
                    rows = perModel.keys.sorted().compactMap { name in
                        (perModel[name] as? [String: Any]).map { (name, $0) }
                    }
                } else {
                    rows = [(fallbackModel(), usage)]
                }
                for (name, counts) in rows {
                    let model = normalizedNonEmpty(name) ?? fallbackModel()
                    guard let event = grokUsageEvent(
                        counts, date: date, model: model, eventId: eventId,
                        sessionId: sessionId, projectPath: projectPath,
                        nativeIdentity: UsageNativeIdentity(
                            "event-model", meta?["eventId"] as? String, hasNativeModels ? name : nil
                        )
                    ) else { continue }
                    if let eventId, !seen.insert("\(eventId)\u{0}\(model)").inserted { continue }
                    events.append(event)
                }
            }
        }
        // Sorted by time to absorb out-of-order writes.
        return didRead ? events.sorted { $0.date < $1.date } : nil
    }

    /// One model's share of a turn, in the ledger's non-overlapping columns:
    /// `input` is the prompt minus what the cache served or stored, `cache`
    /// is reads plus writes, and `cacheCreation` the writes alone.
    private static func grokUsageEvent(
        _ counts: [String: Any],
        date: Date,
        model: String,
        eventId: String?,
        sessionId: String,
        projectPath: String?,
        nativeIdentity: UsageNativeIdentity?,
        aggregatesCalls: Bool = false
    ) -> CostUsageScanCache.ParsedEvent? {
        let prompt = max(0, anyInt(counts["inputTokens"]))
        let cacheRead = min(prompt, max(0, anyInt(counts["cachedReadTokens"])))
        let cacheWrite = min(prompt - cacheRead, max(0, anyInt(counts["cacheCreationTokens"])))
        let output = max(0, anyInt(counts["outputTokens"]))
        guard prompt > 0 || output > 0 else { return nil }
        let ticks = max(0, anyInt(counts["costUsdTicks"]))
        return CostUsageScanCache.ParsedEvent(
            date: date,
            model: model,
            input: prompt - cacheRead - cacheWrite,
            output: output,
            cache: cacheRead + cacheWrite,
            cacheCreation: cacheWrite > 0 ? cacheWrite : nil,
            sessionId: sessionId,
            messageId: eventId,
            serviceTier: aggregatesCalls ? "turn-aggregate" : nil,
            harness: .grokBuild,
            projectPath: projectPath,
            reportedCostUSD: ticks > 0 ? Double(ticks) / grokCostTicksPerUSD : nil,
            requestStatus: .succeeded,
            nativeIdentity: nativeIdentity
        )
    }

    /// `costUsdTicks` is in units of 1e-10 USD.
    static let grokCostTicksPerUSD: Double = 10_000_000_000

    /// `_meta.agentTimestampMs` (milliseconds), else the line's `timestamp`
    /// (whole seconds, or ISO-8601 in older writers).
    private static func grokLineDate(meta: [String: Any]?, line: [String: Any]) -> Date? {
        switch meta?["agentTimestampMs"] {
        case let number as NSNumber:
            return Date(timeIntervalSince1970: number.doubleValue / 1000)
        case let string as String:
            if let ms = Double(string) { return Date(timeIntervalSince1970: ms / 1000) }
        default:
            break
        }
        switch line["timestamp"] {
        case let number as NSNumber:
            let value = number.doubleValue
            // Seconds; tolerate a writer that used milliseconds.
            return Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
        case let string as String:
            return parseISO(string)
        default:
            return nil
        }
    }

    private static func grokSessionSummary(in sessionDirectory: URL) -> GrokSessionSummary {
        var summary = GrokSessionSummary()
        let file = sessionDirectory.appendingPathComponent("summary.json")
        guard let data = try? Data(contentsOf: file),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return summary }
        let info = obj["info"] as? [String: Any]
        summary.sessionId = firstNonEmptyString(info?["id"])
        summary.cwd = firstNonEmptyString(info?["cwd"])
        summary.createdAt = (obj["created_at"] as? String).flatMap(SessionParsing.date)
        summary.parentSessionId = firstNonEmptyString(obj["parent_session_id"])
        summary.currentModel = firstNonEmptyString(obj["current_model_id"], obj["currentModelId"])
        return summary
    }

    private static func grokFingerprint(_ file: URL) -> (Date, Int64) {
        let sessionDirectory = file.deletingLastPathComponent()
        let siblings = [
            file,
            sessionDirectory.appendingPathComponent("events.jsonl"),
            sessionDirectory.appendingPathComponent("summary.json"),
            sessionDirectory.appendingPathComponent("signals.json")
        ]
        var latest = Date.distantPast
        var totalSize: Int64 = 0
        var seen: Set<String> = []
        for sibling in siblings where !seen.contains(sibling.path) {
            seen.insert(sibling.path)
            // One `resourceValues` per sibling: it answers "does this exist"
            // and "what are its mtime/size" together, where the previous
            // `fileExists` + `attributesOfItem` pair cost two syscall rounds
            // (the second including a per-file xattr listing) for four
            // siblings of every session.
            guard let values = try? sibling.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey]
            ) else { continue }
            if let mtime = values.contentModificationDate, mtime > latest { latest = mtime }
            totalSize += Int64(values.fileSize ?? 0)
        }
        return (latest, totalSize)
    }

    private static func grokModelTimeline(in sessionDirectory: URL) -> [GrokModelChange] {
        let eventsFile = sessionDirectory.appendingPathComponent("events.jsonl")
        guard FileManager.default.fileExists(atPath: eventsFile.path) else { return [] }
        var changes: [GrokModelChange] = []
        _ = forEachJSONLLine(in: eventsFile) { lineData in
            autoreleasepool {
                guard !lineData.isEmpty,
                      lineData.contains(asciiSequence: "model")
                else { return }
                guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                      let model = firstNonEmptyString(
                        obj["model_id"],
                        obj["modelId"],
                        obj["current_model_id"],
                        obj["currentModelId"]
                      )
                else { return }
                guard let date = firstDate(from: obj["ts"], obj["timestamp"], obj["createdAt"]) else {
                    return
                }
                changes.append(GrokModelChange(date: date, model: model))
            }
        }
        return changes.sorted { $0.date < $1.date }
    }

    private static func grokSessionModel(in sessionDirectory: URL) -> String? {
        if let model = grokModelFromJSON(
            sessionDirectory.appendingPathComponent("summary.json"),
            keys: ["current_model_id", "currentModelId", "model_id", "modelId"]
        ) {
            return model
        }
        if let model = grokModelFromJSON(
            sessionDirectory.appendingPathComponent("signals.json"),
            keys: ["primaryModelId", "primary_model_id", "current_model_id", "currentModelId"]
        ) {
            return model
        }
        if let model = grokModelFromJSONArray(
            sessionDirectory.appendingPathComponent("signals.json"),
            key: "modelsUsed"
        ) {
            return model
        }
        return grokModelTimeline(in: sessionDirectory).last?.model
    }

    private static func grokModelFromJSON(_ file: URL, keys: [String]) -> String? {
        guard let data = try? Data(contentsOf: file),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        for key in keys {
            if let value = firstNonEmptyString(obj[key]) {
                return value
            }
        }
        return nil
    }

    private static func grokModelFromJSONArray(_ file: URL, key: String) -> String? {
        guard let data = try? Data(contentsOf: file),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let values = obj[key] as? [Any]
        else { return nil }
        for value in values {
            if let model = firstNonEmptyString(value) {
                return model
            }
        }
        return nil
    }

    // MARK: - AntiGravity (per-trajectory SQLite + protobuf blobs / live RPC)
    //
    // The AntiGravity IDE / CLI write one conversation file per cascade
    // under `~/.gemini/antigravity{,-cli,-ide}/conversations/<UUID>.{db,pb}`.
    //
    // `.db` is a SQLite store whose `gen_metadata.data` BLOB is a
    // protobuf message we decode offline with a raw varint scanner
    // (`AntigravitySessionReader`, no SwiftProtobuf dependency). Per-row
    // token fields under path `1.4`:
    //   - field 1: constant system-prompt size (cached after turn 1)
    //   - field 2: fresh (non-cached) input tokens of this request
    //   - field 3: output tokens of this request, thinking included
    //   - field 5: this request's own cache read (not a running pool)
    //   - field 9: the reasoning part of field 3
    //   - field 10: the visible part of field 3 (9 + 10 = 3)
    // The reader names 5 and 10 `cacheReadTokens` and
    // `visibleOutputTokens`; see `antigravityEvents(fromDB:)`.
    // Model id lives at path `1.19`, timestamp at `1.9.4` (sec + nanos).
    //
    // `.pb` is an encrypted / opaque container we can't decode offline
    // (neither can codeburn). For those cascades we fall back to the
    // running language server's `GetCascadeTrajectoryGeneratorMetadata`
    // RPC (`AntigravityCascadeUsageFetcher`) and cache the result so it
    // survives Antigravity being closed. `.db` is always preferred when
    // it yields turns — it's authoritative and carries cache tokens the
    // RPC doesn't expose.

    /// Conversation roots scanned for AntiGravity usage. All three may
    /// coexist on one machine (IDE, CLI, and the legacy `-ide` layout).
    private static let antigravityConversationDirs = [
        ".gemini/antigravity/conversations",
        ".gemini/antigravity-cli/conversations",
        ".gemini/antigravity-ide/conversations"
    ]
    /// v2 reads the precise field-21 model label (or field-20
    /// `model_enum`) instead of grouping every routed field-19 alias such as
    /// `gemini-default`. The scan cache keeps this independent of its global
    /// schema so only `.db` events are reparsed once; `.pb` RPC events survive.
    ///
    /// v3 re-parses for agent-session-kit 0.6.2: agy CLI ~1.1.18 moved the
    /// per-turn wall clock to a relative offset, and stores scanned while the
    /// reader only understood the absolute form were cached as empty. The
    /// reader now resolves offset turns against the trajectory's own start
    /// time, so one re-parse recovers the usage those caches dropped.
    /// Internal (not private) so the migration tests assert against the
    /// constant itself instead of a literal that goes stale on every bump.
    ///
    /// v4 reads the `.db` usage fields by what they hold, checked against
    /// the same conversations' transcripts: field 3 is the whole output with
    /// the thinking in it (fields 9 and 10 are its reasoning and visible
    /// parts, so adding them counted every output twice), and field 5 is the
    /// request's own cache read — it falls back to 0 within a conversation —
    /// not a running pool to difference.
    /// v6 prefers the matched request step's wall time over a desktop
    /// generation duration previously interpreted as a conversation offset.
    /// v7 keeps the routed model id beside the label, so a request whose
    /// label names no price row is stored under the id that does.
    static let antigravityDBParserVersion = 7

    private static func scanAntigravity(
        homeDirectory: String,
        now: Date,
        retentionDays: Int?,
        pricing: CostPricingContext,
        eventSink: (any CostUsageEventSink)? = nil, historyStore: CostHistoryStore?
    ) async -> CostSnapshot {
        let roots = antigravityConversationDirs.map {
            URL(fileURLWithPath: homeDirectory).appendingPathComponent($0)
        }
        var discovery = DiscoveryOutcome()
        let cascades = collectAntigravityCascades(under: roots, discovery: &discovery)
        var aggregator = CostAggregator(tool: .antigravity, now: now)
        var cache = CostUsageScanCache.load(
            homeDirectory: homeDirectory, tool: .antigravity, retentionDays: retentionDays, now: now
        )
        let cutoff = retentionCutoff(now: now, retentionDays: retentionDays)
        let historyStart = Calendar.current.date(
            byAdding: .day, value: 1 - CostHistoryStore.recentDayReplacementDays,
            to: Calendar.current.startOfDay(for: now)
        ) ?? now
        let shouldReparseDatabases =
            cache.antigravityDBParserVersion != antigravityDBParserVersion
        // Resolve placeholder model ids (e.g. MODEL_PLACEHOLDER_M132) to
        // real names + rates using labels learned from GetUserStatus.
        let labels = AntigravityModelLabelStore.load(homeDirectory: homeDirectory)

        // The language server is probed lazily — only if a `.pb`-only
        // cascade actually needs an RPC, and at most once per scan.
        let lsClient = AntigravityLanguageServerClient()
        var endpoints: [AntigravityLanguageServerClient.Endpoint]?
        var serverUnavailable = false

        var knownPaths: Set<String> = []
        var fileCount = 0
        var completedRequiredDatabaseReparses = discovery.isComplete
        // Every conversation read (a locked `.db` is not); decides
        // `CostScanCoverage.isComplete`, which the recent-day correction
        // waits on.
        var allDatabasesRead = discovery.isComplete
        var coverage = ScanCoverageRecorder(now: now)

        let ledger = eventSink as? UsageEventLedger
        var canReclock = true
        var failedRecovery = Set<String>()
        var replayFiles = Set<String>()
        if let ledger {
            do {
                let legacy = try await ledger.legacyAntigravityFiles()
                if !legacy.isEmpty {
                    var completed = Set<String>()
                    var candidates: [AntigravityFoldHistory.Candidate] = []
                    for cascade in cascades {
                        for file in cascade.dbFiles {
                            let key = CostUsageScanCache.entryKey(for: file.path)
                            guard let stamp = legacy[key] else { continue }
                            try Task.checkCancellation()
                            let read = AntigravityLiveDatabaseReader.readTurns(at: file) { turn, step in
                                guard step <= stamp.addingTimeInterval(1) else { return }
                                candidates.append(.init(file: key, session: cascade.id, turn: turn, step: step))
                            }
                            if case .success = read { completed.insert(key) }
                            else { failedRecovery.insert(key) }
                        }
                    }
                    try await ledger.recoverAntigravityFolds(candidates, completed: completed)
                }
                replayFiles = try await ledger.antigravityReplayFiles()
            } catch {
                allDatabasesRead = false
                completedRequiredDatabaseReparses = false
                canReclock = false
            }
        }
        let savedMoves = await historyStore?.pendingStepReceipts() ?? [:]
        var movedUsage: [String: StepDateReceipt] = [:]
        var returningMoves = Set<String>()
        for cascade in cascades {
            if Task.isCancelled {
                cache.saveIfDirty(homeDirectory: homeDirectory, tool: .antigravity)
                var partial = aggregator.snapshot(jsonlFilesFound: fileCount)
                partial.scanCoverage = coverage.coverage(isComplete: false)
                return partial
            }
            // 1. Prefer the offline `.db` decode.
            var handledByDB = false
            for dbFile in cascade.dbFiles {
                fileCount += 1
                knownPaths.insert(dbFile.path)
                // A turn lands in the conversation's `-wal` long before a
                // checkpoint touches the main file.
                let (mtime, size) = sqliteDatabaseFingerprint(dbFile)
                let sourceKey = CostUsageScanCache.entryKey(for: dbFile.path)
                let cached = cache.reusable(for: dbFile.path, mtime: mtime, size: size)
                if size == 0, mtime != .distantPast,
                   !FileManager.default.fileExists(atPath: dbFile.path + "-wal") {
                    let known = cache.lastKnownEvents(for: dbFile.path)?.isEmpty == false
                        || savedMoves[sourceKey] != nil
                    let retained: Bool
                    if let ledger {
                        retained = (try? await ledger.hasAntigravityUsage(fileKey: sourceKey, sessionID: cascade.id)) ?? true
                    } else {
                        retained = false
                    }
                    if !known && !retained && !failedRecovery.contains(sourceKey) { continue }
                    failedRecovery.insert(sourceKey)
                }
                if failedRecovery.contains(sourceKey) {
                    allDatabasesRead = false
                    completedRequiredDatabaseReparses = false
                    if let cached {
                        _ = aggregateAntigravity(retainedEvents(cached, cutoff: cutoff), labels: labels,
                                                 pricing: pricing, into: &aggregator)
                    }
                    handledByDB = true
                    continue
                }
                let replay = replayFiles.contains(sourceKey)
                var receipt = savedMoves[sourceKey] ?? (historyStore == nil ? cache.movedUsage(forKey: sourceKey) : nil)
                if let cached, !shouldReparseDatabases, !replay {
                    let retained = retainedEvents(cached, cutoff: cutoff)
                    if retained.count != cached.count {
                        cache.store(retained, for: dbFile.path, mtime: mtime, size: size)
                    }
                    let priced = aggregateAntigravity(
                        retained, labels: labels, pricing: pricing,
                        into: &aggregator, collecting: eventSink != nil
                    )
                    if let receipt { movedUsage[sourceKey] = receipt }
                    coverage.record(eventDates: retained.lazy.map(\.date), lastWrite: mtime)
                    await emit(eventSink, tool: .antigravity, file: dbFile, mtime: mtime, size: size, events: priced,
                               retainedSince: cutoff)
                    if !cached.isEmpty { handledByDB = true }
                    continue
                }
                let folds: AntigravityFoldHistory?
                var previous = cache.lastKnownEvents(for: dbFile.path) ?? []
                do {
                    guard canReclock else { throw AntigravityLiveDatabaseReader.ReadError.unreadable }
                    folds = try await ledger?.antigravityFolds(sessionID: cascade.id)
                    if previous.isEmpty, let ledger {
                        previous = try await ledger.previousAntigravityEvents(fileKey: sourceKey)
                    }
                } catch {
                    // Missing evidence is not an empty ledger. Retry without
                    // committing a corrected date or an authoritative scan.
                    allDatabasesRead = false
                    completedRequiredDatabaseReparses = false
                    handledByDB = true
                    continue
                }
                let readResult = AntigravityLiveDatabaseReader.readTurns(at: dbFile, folds: folds)
                if case let .success(turns) = readResult, !turns.isEmpty {
                    // Keep already folded requests on their original days. We
                    // cannot subtract a single request from a historical rollup.
                    // A new request in the same old conversation has a new ID.
                    var frozen: [String: Date] = [:]
                    for event in previous where !replay && event.date < historyStart {
                        if let id = event.messageId { frozen[id] = event.date }
                    }
                    let parsed = antigravityEvents(
                        fromDB: turns, sessionId: cascade.id, cutoff: cutoff, frozenDates: frozen
                    )
                    // A second step can arrive while the first transfer
                    // is waiting on an unrelated source. Check every read.
                    let changes = displacedUsage(previous: previous, current: parsed,
                                                 since: historyStart, now: now, labels: labels, pricing: pricing)
                    let needsReceipt = !changes.isEmpty
                    if needsReceipt || receipt != nil {
                        if needsReceipt { returningMoves.insert(sourceKey) }
                        var live = CostAggregator(tool: .antigravity, now: now)
                        _ = aggregateAntigravity(parsed, labels: labels, pricing: pricing, into: &live)
                        let pending = receipt ?? StepDateReceipt(moves: [], observed: [])
                        let days = Set((pending.moves + changes).map(\.date))
                        let observed = days.map { date in
                            let amount = live.byDay[date]
                            return DailyCostPoint(date: date, costUSD: amount?.cost ?? 0,
                                                  totalTokens: amount?.tokens ?? 0)
                        }
                        receipt = pending.recording(changes, totals: observed)
                    }
                    // Journal the original dates before replacing either the
                    // ledger rows or the rebuildable projection.
                    if let receipt, let historyStore,
                       !(await historyStore.stageStepMoves(receipt, source: sourceKey, returning: needsReceipt)) {
                        allDatabasesRead = false
                        completedRequiredDatabaseReparses = false
                        handledByDB = true
                        continue
                    }
                    cache.store(parsed, for: dbFile.path, mtime: mtime, size: size)
                    if let receipt { cache.setMovedUsage(receipt, forKey: sourceKey) }
                    if let receipt { movedUsage[sourceKey] = receipt }
                    let priced = aggregateAntigravity(
                        parsed, labels: labels, pricing: pricing,
                        into: &aggregator, collecting: eventSink != nil
                    )
                    coverage.record(eventDates: parsed.lazy.map(\.date), lastWrite: mtime)
                    await emit(eventSink, tool: .antigravity, file: dbFile, mtime: mtime, size: size, events: priced,
                               retainedSince: cutoff)
                    handledByDB = true
                    continue
                }
                if case .failure = readResult {
                    allDatabasesRead = false
                    if shouldReparseDatabases {
                        completedRequiredDatabaseReparses = false
                    }
                    // A parser migration must never erase a previously
                    // readable conversation if SQLite is temporarily locked
                    // or malformed. Keep the old parser version so the next
                    // scan retries this database.
                    if let cached {
                        let retained = retainedEvents(cached, cutoff: cutoff)
                        let priced = aggregateAntigravity(
                            retained, labels: labels, pricing: pricing,
                            into: &aggregator, collecting: eventSink != nil
                        )
                        // Stale fingerprint: the cached rows did not come
                        // from the file as it exists right now, so record
                        // them under the sentinel size rather than blessing
                        // the current fingerprint as ingested.
                        coverage.record(eventDates: priced.lazy.map(\.event.date), lastWrite: mtime)
                        await emit(
                            eventSink, tool: .antigravity, file: dbFile, mtime: mtime,
                            size: UsageEventFileBatch.staleFallbackSize, events: priced,
                            retainedSince: cutoff
                        )
                        if !cached.isEmpty { handledByDB = true }
                    }
                    continue
                }
                // A parser migration must never erase a previously readable
                // conversation. A successful empty decode is authoritative,
                // so cache it and allow a `.pb` sibling to provide usage.
                cache.store([], for: dbFile.path, mtime: mtime, size: size)
                await emit(eventSink, tool: .antigravity, file: dbFile, mtime: mtime, size: size, events: [],
                               retainedSince: cutoff)
            }
            if handledByDB { continue }

            // 2. `.pb`-only (or empty `.db`): live-RPC fallback, cached
            //    so it persists across Antigravity restarts.
            for pbFile in cascade.pbFiles {
                fileCount += 1
                knownPaths.insert(pbFile.path)
                let (mtime, size) = fileFingerprint(pbFile)
                if let cached = cache.reusable(for: pbFile.path, mtime: mtime, size: size) {
                    let retained = retainedEvents(cached, cutoff: cutoff)
                    if retained.count != cached.count {
                        cache.store(retained, for: pbFile.path, mtime: mtime, size: size)
                    }
                    let priced = aggregateAntigravity(
                        retained, labels: labels, pricing: pricing,
                        into: &aggregator, collecting: eventSink != nil
                    )
                    coverage.record(eventDates: priced.lazy.map(\.event.date), lastWrite: mtime)
                    await emit(eventSink, tool: .antigravity, file: pbFile, mtime: mtime, size: size, events: priced,
                               retainedSince: cutoff)
                    continue
                }
                let fetched: [AntigravityCascadeUsageFetcher.Turn]?
                if let override = antigravityTurnFetcherForTesting {
                    fetched = await override(cascade.id)
                } else {
                    if endpoints == nil && !serverUnavailable {
                        do { endpoints = try await lsClient.connectedEndpoints() }
                        catch { serverUnavailable = true }
                    }
                    if let endpoints, !serverUnavailable {
                        fetched = try? await AntigravityCascadeUsageFetcher.fetchTurns(
                            cascadeId: cascade.id, client: lsClient, endpoints: endpoints
                        )
                    } else {
                        fetched = nil
                    }
                }
                if let turns = fetched {
                    let parsed = antigravityEvents(
                        fromRPC: turns,
                        sessionId: cascade.id,
                        fallbackDate: fileMTime(pbFile) ?? now,
                        cutoff: cutoff
                    )
                    cache.store(parsed, for: pbFile.path, mtime: mtime, size: size)
                    let priced = aggregateAntigravity(
                        parsed, labels: labels, pricing: pricing,
                        into: &aggregator, collecting: eventSink != nil
                    )
                    coverage.record(eventDates: priced.lazy.map(\.event.date), lastWrite: mtime)
                    await emit(eventSink, tool: .antigravity, file: pbFile, mtime: mtime, size: size, events: priced,
                               retainedSince: cutoff)
                    continue
                }
                // 3. RPC unavailable / failed → reuse the last good fetch
                //    (ignoring the fingerprint) so usage doesn't vanish
                //    while Antigravity is closed. The conversation was not
                //    read as it stands, so the pass is incomplete: a
                //    correction must not take another conversation's part
                //    of a day for the whole of it.
                allDatabasesRead = false
                if let stale = cache.lastKnownEvents(for: pbFile.path) {
                    let priced = aggregateAntigravity(
                        retainedEvents(stale, cutoff: cutoff), labels: labels, pricing: pricing,
                        into: &aggregator, collecting: eventSink != nil
                    )
                    // Sentinel size: these rows predate the file's current
                    // fingerprint, so the next successful RPC must still be
                    // allowed to ingest.
                    coverage.record(eventDates: priced.lazy.map(\.event.date), lastWrite: mtime)
                    await emit(
                        eventSink, tool: .antigravity, file: pbFile, mtime: mtime,
                        size: UsageEventFileBatch.staleFallbackSize, events: priced,
                        retainedSince: cutoff
                    )
                }
            }
        }
        if discovery.isComplete { cache.prune(known: knownPaths, cutoff: cutoff) }
        if !shouldReparseDatabases || completedRequiredDatabaseReparses {
            cache.antigravityDBParserVersion = antigravityDBParserVersion
        }
        cache.saveIfDirty(homeDirectory: homeDirectory, tool: .antigravity)
        var snapshot = aggregator.snapshot(jsonlFilesFound: fileCount)
        for point in movedUsage.values.flatMap(\.moves) where point.date >= historyStart {
            coverage.record(start: point.date, lastWrite: point.date)
        }
        if let ledger, await ledger.failedToIngestDuringPass(.antigravity) {
            allDatabasesRead = false
        }
        snapshot.scanCoverage = coverage.coverage(isComplete: allDatabasesRead && cache.canCompleteScan,
                                                  allowsHistoryReplacement: cache.allowsHistoryReplacement)
        snapshot.scanCoverage?.stepMoves = movedUsage
        snapshot.scanCoverage?.returningMoves = returningMoves
        return snapshot
    }

    /// Missing files can share a day with a moved request. Only a unique
    /// request authorizes a debit. Use its old counters for that debit and
    /// the corrected counters for the credit when upgrading older parsers.
    private static func displacedUsage(
        previous: [CostUsageScanCache.ParsedEvent], current: [CostUsageScanCache.ParsedEvent],
        since start: Date, now: Date, labels: AntigravityModelLabelStore, pricing: CostPricingContext
    ) -> [DailyCostPoint] {
        let calendar = Calendar.current
        let candidates = previous.filter { $0.date >= start && $0.messageId?.isEmpty == false }
        guard !candidates.isEmpty else { return [] }
        let before = Dictionary(grouping: candidates, by: \.messageId)
        let after = Dictionary(grouping: current, by: \.messageId)
        let shifted = candidates.filter { old in
            guard before[old.messageId]?.count == 1, let matches = after[old.messageId],
                  matches.count == 1, let new = matches.first, new.date >= start
            else { return false }
            // Same-day corrections must participate, too. A mixed day
            // may also contain a moved turn and usage from rotated files.
            return !calendar.isDate(old.date, inSameDayAs: new.date)
                || old.input != new.input || old.output != new.output || old.cache != new.cache
        }
        guard !shifted.isEmpty else { return [] }
        // Keep both sides of a move. A positive value is an amount to
        // remove, a negative value is a credit. Include newly seen requests
        // on the destination day so max-merge cannot hide rotated sessions.
        var totals = CostAggregator(tool: .antigravity, now: now)
        _ = aggregateAntigravity(shifted, labels: labels, pricing: pricing, into: &totals)
        let movedIDs = Set(shifted.compactMap(\.messageId))
        let destinations = Set(current.compactMap { event -> Date? in
            guard let id = event.messageId, movedIDs.contains(id) else { return nil }
            return calendar.startOfDay(for: event.date)
        })
        let incoming = current.filter { event in
            guard let id = event.messageId, !id.isEmpty, event.date >= start,
                  after[id]?.count == 1 else { return false }
            return movedIDs.contains(id)
                || (before[id] == nil && destinations.contains(calendar.startOfDay(for: event.date)))
        }
        var credits = CostAggregator(tool: .antigravity, now: now)
        _ = aggregateAntigravity(incoming, labels: labels, pricing: pricing, into: &credits)
        return Set(totals.byDay.keys).union(credits.byDay.keys).map { day in
            let debit = totals.byDay[day]
            let credit = credits.byDay[day]
            return DailyCostPoint(date: day, costUSD: (debit?.cost ?? 0) - (credit?.cost ?? 0),
                                  totalTokens: (debit?.tokens ?? 0) - (credit?.tokens ?? 0))
        }
    }

    /// One cascade (conversation), grouping the `.db` and `.pb` files
    /// that share a `<UUID>` filename across the AntiGravity roots.
    private struct AntigravityCascade {
        let id: String
        var dbFiles: [URL]
        var pbFiles: [URL]
    }

    private static func collectAntigravityCascades(
        under roots: [URL], discovery: inout DiscoveryOutcome
    ) -> [AntigravityCascade] {
        var byID: [String: AntigravityCascade] = [:]
        var order: [String] = []
        for root in roots {
            for file in collectAntigravityConversationFiles(under: root, discovery: &discovery) {
                let id = file.deletingPathExtension().lastPathComponent
                if byID[id] == nil {
                    byID[id] = AntigravityCascade(id: id, dbFiles: [], pbFiles: [])
                    order.append(id)
                }
                if file.pathExtension == "db" {
                    byID[id]?.dbFiles.append(file)
                } else {
                    byID[id]?.pbFiles.append(file)
                }
            }
        }
        return order.compactMap { byID[$0] }
    }

    private static func collectAntigravityConversationFiles(
        under root: URL, discovery: inout DiscoveryOutcome
    ) -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey,
                    .contentModificationDateKey, .fileSizeKey
                ],
                options: [.skipsHiddenFiles]
            )
        } catch {
            discovery.note(error)
            return []
        }
        return entries.filter { url in
            guard url.pathExtension == "db" || url.pathExtension == "pb" else { return false }
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values?.isSymbolicLink == true { return false }
            if values?.isRegularFile == false { return false }
            return true
        }
    }

    /// Convert decoded `.db` turns into cache events, one per request, in the
    /// ledger's non-overlapping columns. What each field holds was checked
    /// value by value against the same conversations' transcripts:
    ///
    /// - field 2 (`inputTokens`) is the fresh prompt: the cache read is
    ///   already taken out of it, so it is `input` as it stands.
    /// - field 3 (`outputTokens`) is the whole output, thinking included;
    ///   field 9 (`reasoningTokens`) is its reasoning part and field 10
    ///   (`visibleOutputTokens`) its visible part, so 9 + 10 = 3.
    ///   They are a split of field 3, never added to it; only a record whose
    ///   field 3 is missing falls back to their sum.
    /// - field 5 (`cacheReadTokens`) is this
    ///   request's own cache read — it falls back to 0 within a
    ///   conversation — so it is taken per request as it stands.
    ///
    /// The `.db` has no cache-write field the reader exposes, so creation
    /// stays nil.
    private static func antigravityEvents(
        fromDB turns: [AntigravitySessionReader.Turn],
        sessionId: String,
        cutoff: Date?,
        frozenDates: [String: Date]
    ) -> [CostUsageScanCache.ParsedEvent] {
        var parsed: [CostUsageScanCache.ParsedEvent] = []
        parsed.reserveCapacity(turns.count)
        for turn in turns {
            let cacheReadThisTurn = max(0, turn.cacheReadTokens)
            let input = max(0, turn.inputTokens)
            let output = antigravityOutputTokens(turn)
            guard input > 0 || output > 0 || cacheReadThisTurn > 0 else { continue }
            let model = normalizedNonEmpty(turn.model) ?? "antigravity-default"
            let fallback = normalizedNonEmpty(turn.routedModel)
                .flatMap { $0 == model ? nil : $0 }
            let event = CostUsageScanCache.ParsedEvent(
                date: turn.requestId.flatMap { frozenDates[$0] } ?? turn.date,
                model: model,
                modelFallback: fallback,
                input: input,
                output: output,
                cache: cacheReadThisTurn,
                cacheCreation: nil,
                sessionId: sessionId,
                messageId: turn.requestId,
                harness: .antigravity
            )
            guard isRetained(event.date, cutoff: cutoff) else { continue }
            parsed.append(event)
        }
        return parsed
    }

    /// A `.db` turn's output: field 3, or — only when a record lacks it —
    /// the reasoning and visible parts it would have been the sum of.
    static func antigravityOutputTokens(_ turn: AntigravitySessionReader.Turn) -> Int {
        let total = max(0, turn.outputTokens)
        if total > 0 { return total }
        return max(0, turn.reasoningTokens) + max(0, turn.visibleOutputTokens)
    }

    /// Convert RPC-fetched turns into cache events. The RPC exposes no
    /// cache tokens (`cache = 0`) and already folds thinking into
    /// `output`. A turn with no timestamp falls back to the `.pb` file's
    /// mtime so it still lands on a real day.
    private static func antigravityEvents(
        fromRPC turns: [AntigravityCascadeUsageFetcher.Turn],
        sessionId: String,
        fallbackDate: Date,
        cutoff: Date?
    ) -> [CostUsageScanCache.ParsedEvent] {
        var parsed: [CostUsageScanCache.ParsedEvent] = []
        parsed.reserveCapacity(turns.count)
        for turn in turns {
            guard turn.input > 0 || turn.output > 0 else { continue }
            let model = normalizedNonEmpty(turn.model) ?? "antigravity-default"
            let event = CostUsageScanCache.ParsedEvent(
                date: turn.date ?? fallbackDate,
                model: model,
                input: turn.input,
                output: turn.output,
                cache: 0,
                cacheCreation: nil,
                sessionId: sessionId,
                messageId: turn.responseId,
                harness: .antigravity
            )
            guard isRetained(event.date, cutoff: cutoff) else { continue }
            parsed.append(event)
        }
        return parsed
    }

    /// Resolve each event's model label, price it, and fold it into the
    /// aggregator. Returns the resolved + priced events when `collecting`
    /// is set so the scan can hand the same rows — same model name, same
    /// cost — to an event sink without re-deriving either.
    @discardableResult
    private static func aggregateAntigravity(
        _ events: [CostUsageScanCache.ParsedEvent],
        labels: AntigravityModelLabelStore,
        pricing: CostPricingContext,
        into aggregator: inout CostAggregator,
        collecting: Bool = false
    ) -> [PricedUsageEvent] {
        var priced: [PricedUsageEvent] = []
        priced.reserveCapacity(collecting ? events.count : 0)
        for event in events {
            // Resolve the raw model id to its real label (when known),
            // then price + group under that name. A placeholder id
            // normalizes to `antigravity-default` (Sonnet rate); the
            // resolved label (e.g. "Gemini 3.5 Flash") normalizes to the
            // correct — usually much cheaper — rate.
            let name = CostUsagePricing.antigravityStoredName(
                label: labels.resolve(event.model), routed: normalizedNonEmpty(event.modelFallback),
                dataSet: pricing.dataSet
            )
            let resolved = name == event.model ? event : CostUsageScanCache.ParsedEvent(
                date: event.date,
                model: name,
                modelFallback: event.modelFallback,
                input: event.input,
                output: event.output,
                cache: event.cache,
                cacheCreation: event.cacheCreation,
                sessionId: event.sessionId,
                messageId: event.messageId,
                harness: event.harness ?? .antigravity,
                projectPath: event.projectPath
            )
            let optionalCost = costUSDIfPriceable(tool: .antigravity, event: resolved, pricing: pricing)
            if collecting {
                priced.append(PricedUsageEvent(event: resolved, costUSD: optionalCost))
            }
            aggregator.add(at: resolved.date, model: resolved.model, input: resolved.input,
                           output: resolved.output, cache: resolved.cache, costUSD: optionalCost ?? 0)
        }
        return priced
    }

    static func retentionCutoff(now: Date, retentionDays: Int?) -> Date? {
        guard let retentionDays else { return nil }
        let normalized = CostDataSettings.normalizedRetentionDays(retentionDays)
        guard normalized > 0 else { return nil }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(normalized - 1), to: today)
    }

    private static func isRetained(_ date: Date, cutoff: Date?) -> Bool {
        guard let cutoff else { return true }
        return date >= cutoff
    }

    private static func retainedEvents(
        _ events: [CostUsageScanCache.ParsedEvent],
        cutoff: Date?
    ) -> [CostUsageScanCache.ParsedEvent] {
        guard let cutoff else { return events }
        return events.filter { $0.date >= cutoff }
    }

    /// Compatibility helper for existing callers. Ultrafast has a separate
    /// rate card and must never be collapsed into the Fast boolean.
    /// A failed identity-only reread still has the original matching cache
    /// to answer the local snapshot. The source remains pending for sync.
    private static func addCachedUsage(
        _ events: [CostUsageScanCache.ParsedEvent], tool: ToolType, cutoff: Date?,
        pricing: CostPricingContext, to aggregator: inout CostAggregator
    ) {
        autoreleasepool {
            for event in events where isRetained(event.date, cutoff: cutoff) {
                aggregator.add(
                    at: event.date, model: event.model, input: event.input, output: event.output,
                    cache: event.cache, costUSD: costUSD(tool: tool, event: event, pricing: pricing)
                )
            }
        }
    }

    static func codexFastServiceTier(homeDirectory: String) -> Bool {
        let tier = codexServiceTier(homeDirectory: homeDirectory)
        return tier == "fast" || tier == "priority"
    }

    /// Top-level config, with the selected profile taking precedence.
    /// Unselected profiles and nested provider tables do not change billing.
    static func codexServiceTier(homeDirectory: String) -> String? {
        let url = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".codex/config.toml")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var section = ""
        var rootTier: String?
        var profile: String?
        var profileTiers: [String: String] = [:]
        for rawLine in content.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            // Drop trailing `# comment`, then split on the first `=`.
            let setting = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            if setting.hasPrefix("["), setting.hasSuffix("]") {
                section = String(setting.dropFirst().dropLast())
                continue
            }
            guard let eq = setting.firstIndex(of: "=") else { continue }
            let key = setting[..<eq].trimmingCharacters(in: .whitespaces)
            let value = setting[setting.index(after: eq)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if section.isEmpty, key == "profile" { profile = value }
            guard key == "service_tier", let tier = CostUsagePricing.normalizedCodexServiceTier(value) else { continue }
            if section.isEmpty { rootTier = tier }
            else if section.hasPrefix("profiles.") {
                profileTiers[String(section.dropFirst("profiles.".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))] = tier
            }
        }
        return profile.flatMap { profileTiers[$0] } ?? rootTier
    }

    /// A per-event `"fast"`/`"priority"` tier (Claude `usage.speed` /
    /// `service_tier`) selects the model's fast-tier multiplier.
    static func eventIsFast(_ event: CostUsageScanCache.ParsedEvent) -> Bool {
        guard let tier = event.serviceTier else { return false }
        return tier == "fast" || tier == "priority"
    }

    private static func costUSD(
        tool: ToolType,
        event: CostUsageScanCache.ParsedEvent,
        pricing: CostPricingContext
    ) -> Double {
        costUSDIfPriceable(
            tool: tool, event: event, pricing: pricing
        ) ?? 0
    }

    /// Same pricing math as `costUSD`, but keeps the pricing table's `nil`
    /// instead of collapsing it to `0`. A `nil` means "this model / provider
    /// has no rate we can apply", which the usage ledger records as an
    /// unpriced request rather than as a free one.
    ///
    /// `pricing` carries the pass's already-resolved table plus its model
    /// normalisation memo; see `CostPricingContext`.
    private static func costUSDIfPriceable(
        tool: ToolType,
        event: CostUsageScanCache.ParsedEvent,
        pricing: CostPricingContext
    ) -> Double? {
        // A request that failed was not billed.
        if event.requestStatus == .failed { return 0 }
        // A cost the harness reported itself is the bill; the price table is
        // only an estimate for events that carry none.
        if let reported = event.reportedCostUSD { return reported }
        switch tool {
        case .codex:
            let tier = event.serviceTier ?? "default"
            guard let entry = pricing.codexEntry(for: event.model, serviceTier: tier) else { return nil }
            return CostUsagePricing.codexCostUSD(
                pricing: entry,
                inputTokens: event.input + event.cache,
                cachedInputTokens: event.cache,
                outputTokens: event.output,
                serviceTier: tier
            )
        case .claude:
            guard let entry = pricing.claudeEntry(for: event.model) else { return nil }
            let cacheCreation = max(0, event.cacheCreation ?? 0)
            let cacheRead = max(0, event.cache - cacheCreation)
            return CostUsagePricing.claudeCostUSD(
                pricing: entry,
                inputTokens: event.input,
                cacheReadInputTokens: cacheRead,
                cacheCreationInputTokens: cacheCreation,
                outputTokens: event.output,
                isFast: eventIsFast(event),
                cacheCreation1hInputTokens: event.cacheCreation1h ?? 0
            )
        case .gemini:
            guard let entry = pricing.geminiEntry(for: event.model) else { return nil }
            return CostUsagePricing.geminiCostUSD(
                pricing: entry,
                inputTokens: event.input + event.cache,
                cacheReadInputTokens: event.cache,
                outputTokens: event.output
            )
        case .grok:
            guard let entry = pricing.grokEntry(for: event.model) else { return nil }
            // A cache write is billed as uncached input, not as a read.
            return CostUsagePricing.grokCostUSD(
                pricing: entry,
                inputTokens: event.input + event.cache,
                cachedInputTokens: max(0, event.cache - max(0, event.cacheCreation ?? 0)),
                outputTokens: event.output, aggregate: event.serviceTier == "turn-aggregate"
            )
        case .antigravity:
            let cacheCreation = max(0, event.cacheCreation ?? 0)
            let cacheRead = max(0, event.cache - cacheCreation)
            return CostUsagePricing.antigravityCostUSD(
                model: event.model,
                inputTokens: event.input,
                cacheReadInputTokens: cacheRead,
                cacheCreationInputTokens: cacheCreation,
                outputTokens: event.output,
                dataSet: pricing.dataSet
            )
        case .muse:
            guard let entry = pricing.museEntry(for: event.model) else { return nil }
            return CostUsagePricing.grokCostUSD(
                pricing: entry,
                inputTokens: event.input + event.cache,
                cachedInputTokens: event.cache,
                outputTokens: event.output
            )
        case .mistralVibe:
            guard let entry = pricing.mistralEntry(for: event.model) else { return nil }
            return CostUsagePricing.grokCostUSD(
                pricing: entry,
                inputTokens: event.input + event.cache,
                cachedInputTokens: event.cache,
                outputTokens: event.output
            )
        case .devin:
            return CostUsagePricing.devinCostUSD(
                dataSet: pricing.dataSet,
                model: event.model,
                inputTokens: event.input,
                cacheTokens: event.cache,
                cacheCreationTokens: event.cacheCreation ?? 0,
                outputTokens: event.output
            )
        case .noQuotaHarness:
            let cacheWrite = min(max(0, event.cacheCreation ?? 0), max(0, event.cache))
            return CostUsagePricing.noQuotaHarnessCostUSD(
                dataSet: pricing.dataSet,
                model: event.model,
                inputTokens: event.input,
                cacheReadTokens: max(0, event.cache - cacheWrite),
                cacheWriteTokens: cacheWrite,
                outputTokens: event.output
            )
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi, .cursor, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp:
            return nil
        }
    }

    // MARK: - Event sink

    /// Hand one file's finished, priced events to the sink. A `nil` sink
    /// short-circuits before any allocation, so a scan without a ledger
    /// behaves exactly as it did before the sink existed.
    private static func emit(
        _ sink: (any CostUsageEventSink)?,
        tool: ToolType,
        file: URL,
        mtime: Date,
        size: Int64,
        events: [PricedUsageEvent],
        sourceKey: String? = nil,
        retainedSince: Date? = nil,
        usageParserVersion: Int? = nil
    ) async {
        guard let sink else { return }
        await sink.consume(
            UsageEventFileBatch(
                tool: tool, filePath: file.path, mtime: mtime, size: size, events: events,
                sourceKey: sourceKey, retainedSince: retainedSince, usageParserVersion: usageParserVersion
            )
        )
    }

    /// Claude events are priced per message, independently of the
    /// cross-file dedup the aggregator runs afterwards, so a per-file batch
    /// can be emitted as soon as the file is parsed. The ledger applies the
    /// same preference rules on its `dedupe_key` conflict.
    private static func emitClaude(
        _ sink: (any CostUsageEventSink)?,
        file: URL,
        mtime: Date,
        size: Int64,
        events: [CostUsageScanCache.ParsedEvent],
        pricing: CostPricingContext,
        usageParserVersion: Int?
    ) async {
        guard let sink else { return }
        let priced = events.map {
            PricedUsageEvent(
                event: $0,
                costUSD: costUSDIfPriceable(tool: .claude, event: $0, pricing: pricing)
            )
        }
        await emit(sink, tool: .claude, file: file, mtime: mtime, size: size, events: priced,
                   usageParserVersion: usageParserVersion)
    }

    private static func claudePathRole(file: URL) -> CostUsageScanCache.PathRole {
        file.path.contains("/subagents/") ? .subagent : .parent
    }

    // MARK: - Claude Cowork
    //
    // Cowork keeps one throwaway workspace per local agent run under
    // `~/Library/Application Support/Claude/local-agent-mode-sessions/
    //  <space>/<x>/local_<uuid>/.claude/projects/<encoded-cwd>/<uuid>.jsonl`.
    // The transcripts are byte-for-byte the same assistant/usage JSONL that
    // Claude Code writes, so the parser is shared; only the harness stamp
    // differs. Cowork is **read-only everywhere**: `ClaudeCoworkSessionAdapter`
    // lists and reads the same files for the Sessions manager, and refuses to
    // plan a delete, because nothing may remove files from inside Claude.app's
    // own container (AGENTS.md § 5). The root, the harness test and the
    // transcript walk are `ClaudeCoworkPaths` in agent-session-kit, reached
    // through the forwarders in `Compat/AgentSessionKitReexport.swift`.

    // MARK: - Aggregator

    /// Shared accumulator for local scans and authoritative remote usage rows.
    /// Cursor's dashboard is the latter: its local transcripts contain content
    /// but no stable token/cost counters, so the same snapshot math is fed from
    /// cursor.com's account usage events instead.
    struct CostAggregator {
        let tool: ToolType
        let now: Date
        let calendar: Calendar
        let startOfToday: Date
        let startOfYesterday: Date
        /// Midnight of the oldest day that still gets per-hour buckets.
        let hourlyCutoff: Date
        let weekCutoff: Date
        let monthCutoff: Date

        var totalCost: Double = 0, totalTokens: Int = 0, totalRequests: Int = 0
        var todayCost: Double = 0, todayTokens: Int = 0, todayRequests: Int = 0
        var weekCost: Double = 0, weekTokens: Int = 0, weekRequests: Int = 0
        var monthCost: Double = 0, monthTokens: Int = 0, monthRequests: Int = 0
        var byDay: [Date: (cost: Double, tokens: Int)] = [:]
        /// Per-hour buckets across the whole retained hourly window, not just
        /// yesterday and today — the chart's Hour mode needs evidence wherever
        /// the user can navigate to inside the window.
        var byHour: [Date: (cost: Double, tokens: Int)] = [:]
        /// Midnights inside the hourly window that saw at least one event. Days
        /// with nothing at all are left out of the emitted series entirely;
        /// `hourlyCoverageStart` is what tells the chart they were scanned.
        var hourlyDays: Set<Date> = []
        var heatmap: [[Int]] = Array(repeating: Array(repeating: 0, count: 24), count: 7)
        /// Model ranking across every scanned session.
        var byModelAllTime: [String: (cost: Double, tokens: Int)] = [:]
        /// Model leaderboard for the headline "Top Model" tile.
        var byModel7d: [String: (cost: Double, tokens: Int)] = [:]
        /// Per-day per-model breakdown. Keyed by `startOfDay` of the event so
        /// chart tooltips can show "On Mar 5: gpt-5 $1.20 · sonnet $0.40".
        var byDayModel: [Date: [String: (cost: Double, tokens: Int)]] = [:]
        var byHourModel: [Date: [String: (cost: Double, tokens: Int)]] = [:]

        /// Calendar bucketing is what a warm pass actually spends its time
        /// on: `startOfDay`, `component(.weekday:)` and up to two
        /// `dateInterval(of: .hour:)` calls per event, each a full calendar
        /// decomposition, times millions of cached events. Events arrive in
        /// near-chronological runs, so remembering the current day and hour
        /// windows turns almost all of that into two range comparisons.
        ///
        /// Both memos are exact by construction: `startOfDay` returns the
        /// same value for every instant inside `[dayStart, nextDayStart)`,
        /// the weekday is constant across a calendar day, and
        /// `dateInterval(of: .hour:)` returns the same interval for every
        /// instant inside it. The hour *component* is deliberately left
        /// uncached — an offset transition can put two different hour
        /// numbers inside one hour interval.
        private var dayWindow: (start: Date, end: Date, weekday: Int)?
        private var hourWindow: (start: Date, end: Date)?

        private mutating func dayBucket(for date: Date) -> (start: Date, weekday: Int) {
            if let window = dayWindow, date >= window.start, date < window.end {
                return (window.start, window.weekday)
            }
            let start = calendar.startOfDay(for: date)
            let weekday = calendar.component(.weekday, from: date) - 1  // 0..6, Sunday=0
            if let end = calendar.date(byAdding: .day, value: 1, to: start), end > start {
                dayWindow = (start, end, weekday)
            } else {
                dayWindow = nil
            }
            return (start, weekday)
        }

        private mutating func hourBucketStart(for date: Date) -> Date? {
            if let window = hourWindow, date >= window.start, date < window.end {
                return window.start
            }
            guard let interval = calendar.dateInterval(of: .hour, for: date) else {
                hourWindow = nil
                return nil
            }
            hourWindow = (interval.start, interval.end)
            return interval.start
        }

        init(tool: ToolType, now: Date) {
            self.tool = tool
            self.now = now
            var cal = Calendar(identifier: .gregorian)
            cal.locale = Locale(identifier: "en_US_POSIX")
            self.calendar = cal
            self.startOfToday = cal.startOfDay(for: now)
            self.startOfYesterday = cal.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
            self.hourlyCutoff = CostChartWindowPolicy.hourlyRetentionStart(now: now, calendar: cal)
            self.weekCutoff = cal.date(byAdding: .day, value: -6, to: startOfToday) ?? now
            self.monthCutoff = cal.date(byAdding: .day, value: -29, to: startOfToday) ?? now
        }

        mutating func add(at date: Date, model: String, input: Int, output: Int, cache: Int, costUSD: Double,
                          requests: Int = 1, dailyOnly: Bool = false) {
            let tokens = input + output + cache
            totalCost += costUSD
            totalTokens += tokens
            totalRequests += requests
            if date >= startOfToday {
                todayCost += costUSD
                todayTokens += tokens
                todayRequests += requests
            }
            if date >= weekCutoff {
                weekCost += costUSD
                weekTokens += tokens
                weekRequests += requests
            }
            if date >= monthCutoff {
                monthCost += costUSD
                monthTokens += tokens
                monthRequests += requests
            }
            let (dayKey, weekday) = dayBucket(for: date)
            var bucket = byDay[dayKey] ?? (0, 0)
            bucket.cost += costUSD
            bucket.tokens += tokens
            byDay[dayKey] = bucket

            // One hourly lane for the whole retained window. Events dated after
            // today are clock skew rather than history, and a future bucket
            // would push the lane past the chart's domain, so they stay out.
            let hourKey: Date? = (!dailyOnly && date >= hourlyCutoff && dayKey <= startOfToday)
                ? hourBucketStart(for: date)
                : nil
            if let hourKey {
                var hourBucket = byHour[hourKey] ?? (0, 0)
                hourBucket.cost += costUSD
                hourBucket.tokens += tokens
                byHour[hourKey] = hourBucket
                hourlyDays.insert(dayKey)
            }

            let hour = calendar.component(.hour, from: date)
            if !dailyOnly, weekday >= 0 && weekday < 7 && hour >= 0 && hour < 24 {
                heatmap[weekday][hour] += tokens
            }
            var allTimeModelEntry = byModelAllTime[model] ?? (0, 0)
            allTimeModelEntry.cost += costUSD
            allTimeModelEntry.tokens += tokens
            byModelAllTime[model] = allTimeModelEntry

            if date >= weekCutoff {
                var modelEntry = byModel7d[model] ?? (0, 0)
                modelEntry.cost += costUSD
                modelEntry.tokens += tokens
                byModel7d[model] = modelEntry
            }

            // Per-day per-model — fueled by the chart tooltip.
            var dayModels = byDayModel[dayKey] ?? [:]
            var dayModelEntry = dayModels[model] ?? (0, 0)
            dayModelEntry.cost += costUSD
            dayModelEntry.tokens += tokens
            dayModels[model] = dayModelEntry
            byDayModel[dayKey] = dayModels

            if let hourKey {
                var hourModels = byHourModel[hourKey] ?? [:]
                var hourModelEntry = hourModels[model] ?? (0, 0)
                hourModelEntry.cost += costUSD
                hourModelEntry.tokens += tokens
                hourModels[model] = hourModelEntry
                byHourModel[hourKey] = hourModels
            }
        }

        /// Zero-filled hourly buckets for one local day, oldest first.
        ///
        /// Walked with the calendar rather than by adding 24 fixed offsets to
        /// midnight: a spring-forward day is 23 hours long and a fall-back day
        /// 25, and offset arithmetic would spill the last bucket into the next
        /// day — where it would collide with that day's own midnight bucket in
        /// the combined series. `notAfter` stops today's lane at the hour in
        /// progress instead of drawing the rest of the day as zeros.
        func hourlyPoints(forDayStarting day: Date, notAfter limit: Date?) -> [HourlyCostPoint] {
            guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) else { return [] }
            var points: [HourlyCostPoint] = []
            var hour = day
            while hour < dayEnd {
                if let limit, hour > limit { break }
                let value = byHour[hour] ?? (0, 0)
                points.append(
                    HourlyCostPoint(date: hour, costUSD: value.cost, totalTokens: value.tokens)
                )
                guard let next = calendar.date(byAdding: .hour, value: 1, to: hour), next > hour else {
                    break
                }
                hour = next
            }
            return points
        }

        func snapshot(jsonlFilesFound: Int) -> CostSnapshot {
            let sortedDays = byDay
                .sorted { $0.key < $1.key }
                .map { DailyCostPoint(date: $0.key, costUSD: $0.value.cost, totalTokens: $0.value.tokens) }
            let currentHourStart = calendar.dateInterval(of: .hour, for: now)?.start ?? startOfToday
            let hourlyToday = hourlyPoints(forDayStarting: startOfToday, notAfter: currentHourStart)
            let hourlyYesterday = hourlyPoints(forDayStarting: startOfYesterday, notAfter: nil)
            // Today and yesterday are always emitted, even at zero, so a chart
            // opened on a quiet morning still reads as "covered, nothing spent"
            // rather than falling back to daily bars.
            let recentDays = hourlyDays
                .union([startOfToday, startOfYesterday])
                .filter { $0 >= hourlyCutoff && $0 <= startOfToday }
                .sorted()
            let hourlyRecent = recentDays.flatMap { day in
                hourlyPoints(
                    forDayStarting: day,
                    notAfter: day == startOfToday ? currentHourStart : nil
                )
            }
            let sevenDayBreakdowns = byModel7d
                .sorted { $0.value.cost > $1.value.cost }
                .prefix(20)
                .map { CostSnapshot.ModelBreakdown(modelName: $0.key, costUSD: $0.value.cost, totalTokens: $0.value.tokens) }
            // Full ranking: all scanned model usage, not just the 7-day window.
            let allTimeBreakdowns = byModelAllTime
                .sorted { $0.value.cost > $1.value.cost }
                .prefix(20)
                .map { CostSnapshot.ModelBreakdown(modelName: $0.key, costUSD: $0.value.cost, totalTokens: $0.value.tokens) }
            // Keep every per-period model. Hover remains intentionally compact,
            // while the inline inspector can show the complete model mix.
            var perDayModels: [Date: [CostSnapshot.ModelBreakdown]] = [:]
            for (day, models) in byDayModel {
                perDayModels[day] = models
                    .sorted { $0.value.cost > $1.value.cost }
                    .map { CostSnapshot.ModelBreakdown(modelName: $0.key, costUSD: $0.value.cost, totalTokens: $0.value.tokens) }
            }
            var perHourModels: [Date: [CostSnapshot.ModelBreakdown]] = [:]
            for (hour, models) in byHourModel {
                perHourModels[hour] = models
                    .sorted { $0.value.cost > $1.value.cost }
                    .map { CostSnapshot.ModelBreakdown(modelName: $0.key, costUSD: $0.value.cost, totalTokens: $0.value.tokens) }
            }
            return CostSnapshot(
                tool: tool,
                todayCostUSD: todayCost,
                last7DaysCostUSD: weekCost,
                last30DaysCostUSD: monthCost,
                allTimeCostUSD: totalCost,
                todayTokens: todayTokens,
                last7DaysTokens: weekTokens,
                last30DaysTokens: monthTokens,
                allTimeTokens: totalTokens,
                todayRequests: todayRequests,
                last7DaysRequests: weekRequests,
                last30DaysRequests: monthRequests,
                allTimeRequests: totalRequests,
                dailyHistory: sortedDays,
                todayHourlyHistory: hourlyToday,
                yesterdayHourlyHistory: hourlyYesterday,
                recentHourlyHistory: hourlyRecent,
                hourlyCoverageStart: hourlyCutoff,
                heatmap: UsageHeatmap(tool: tool, cells: heatmap, totalTokens: totalTokens),
                modelBreakdowns: Array(allTimeBreakdowns),
                last7DaysModelBreakdowns: Array(sevenDayBreakdowns),
                dailyModelBreakdown: perDayModels,
                hourlyModelBreakdown: perHourModels,
                jsonlFilesFound: jsonlFilesFound,
                updatedAt: now
            )
        }
    }

    private static func codexScanCacheKey(_ file: URL) -> String {
        let stem = CodexRolloutFile.stem(of: file)
        if CodexRolloutFile.isRollout(file), let id = UUID(uuidString: String(stem.suffix(36))) {
            return "codex-rollout:\(id.uuidString)"
        }
        return CodexRolloutFile.canonicalPath(file.path)
    }

    // MARK: - Helpers

    /// One file per rollout. Codex's compressor writes `rollout-X.jsonl.zst`
    /// and only then removes `rollout-X.jsonl`, so a scan that lands in
    /// between — or after an interrupted compression — finds both spellings
    /// of the same rollout and would count its requests twice (a doubling
    /// `CostHistoryStore`'s max-merge would then keep). The plain file is the
    /// one the compressor has not finished with, so it is the one kept.
    static func preferringPlainRollouts(_ files: [URL]) -> [URL] {
        var chosen: [String: URL] = [:]
        var order: [String] = []
        for file in files {
            let key = CodexRolloutFile.canonicalPath(file.path)
            if let existing = chosen[key] {
                if CodexRolloutFile.isCompressed(existing), !CodexRolloutFile.isCompressed(file) {
                    chosen[key] = file
                }
            } else {
                chosen[key] = file
                order.append(key)
            }
        }
        return order.compactMap { chosen[$0] }
    }

    /// `.jsonl` files under `root`; with `includingCompressed`, also the
    /// `.jsonl.zst` Codex leaves behind once `local_thread_store_compression`
    /// has compressed a rollout. Only the Codex scan asks for those: no
    /// other harness writes compressed logs, and a compressed copy a user
    /// keeps beside a Claude transcript must not be scanned as a second
    /// transcript.
    /// Whether a pass's discovery phase listed everything it walked. A
    /// directory that exists but could not be listed — no permission, an
    /// I/O error, an enumerator that would not start — hides sources the
    /// pass then never reads, so it makes the pass incomplete
    /// (`CostScanCoverage.isComplete`), keeps the parser-version stamp off,
    /// and keeps the cache from being pruned against a partial list. An entry
    /// that vanished between being listed and being opened is not a
    /// failure: it is gone, and the next pass agrees.
    struct DiscoveryOutcome {
        var isComplete = true

        mutating func note(_ error: Error) {
            if Self.isFailure(error) { isComplete = false }
        }

        mutating func merge(_ recorder: Recorder) {
            if recorder.failed { isComplete = false }
        }

        static func isFailure(_ error: Error) -> Bool {
            let error = error as NSError
            let missing: (NSError) -> Bool = {
                ($0.domain == NSCocoaErrorDomain
                    && ($0.code == NSFileReadNoSuchFileError || $0.code == NSFileNoSuchFileError))
                    || ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT))
            }
            if missing(error) { return false }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, missing(underlying) {
                return false
            }
            return true
        }

        /// Collects a `FileManager` enumerator's errors; the walk goes on
        /// past them, so the rest of the tree is still found.
        final class Recorder: @unchecked Sendable {
            private(set) var failed = false

            var handler: (URL, Error) -> Bool {
                { [self] _, error in
                    if DiscoveryOutcome.isFailure(error) { failed = true }
                    return true
                }
            }
        }
    }

    private static func collectJSONL(under root: URL, includingCompressed: Bool = false) -> [URL] {
        var discovery = DiscoveryOutcome()
        return collectJSONL(under: root, includingCompressed: includingCompressed, discovery: &discovery)
    }

    /// Every `.jsonl` under `root`, noting in `discovery` any directory the
    /// walk could not list. A missing `root` is not a failure: the harness
    /// is simply not installed.
    private static func collectJSONL(
        under root: URL, includingCompressed: Bool, discovery: inout DiscoveryOutcome,
        alsoIncluding extra: (URL) -> Bool = { _ in false }
    ) -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let failures = DiscoveryOutcome.Recorder()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [
                .isRegularFileKey, .isSymbolicLinkKey,
                .contentModificationDateKey, .fileSizeKey
            ],
            options: [.skipsHiddenFiles],
            errorHandler: failures.handler
        ) else {
            discovery.isComplete = false
            return []
        }
        defer { discovery.merge(failures) }
        var out: [URL] = []
        for case let url as URL in enumerator
        where (includingCompressed ? CodexRolloutFile.isJSONL(url) : url.pathExtension == CodexRolloutFile.plainExtension)
            || extra(url) {
            // Skip symlinks. They could resolve outside `~/.claude` /
            // `~/.codex` (e.g. an attacker with the user's UID seeding a link
            // to a different cache directory) and we don't want the scanner
            // to follow them silently.
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isRegularFile == false { continue }
            out.append(url)
        }
        return out
    }

    private static func fileMTime(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// (mtime, size) pair used as the per-file cache fingerprint. Falls back
    /// to `(distantPast, 0)` so a missing-attribute case never hits the
    /// cache, forcing a fresh parse rather than masking corruption.
    ///
    /// `URL.resourceValues`, not `FileManager.attributesOfItem`: the latter
    /// builds a full `NSFileAttribute` dictionary *and* lists the file's
    /// extended attributes, which showed up as ~23 % of background samples
    /// across ~15k files per pass. `resourceValues` also reads back the
    /// values the directory enumerators prefetch, so for enumerated files it
    /// costs no syscall at all — which is why `collectJSONL` and the
    /// AntiGravity/Grok listings ask for mtime and size up front.
    private static func fileFingerprint(_ url: URL) -> (Date, Int64) {
        guard let values = try? url.resourceValues(
            forKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else {
            return (.distantPast, 0)
        }
        return (values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
    }

    private static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseISO(_ raw: String) -> Date? {
        isoWithFraction.date(from: raw) ?? isoStandard.date(from: raw)
    }

    private static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    private static func firstNonEmptyString(_ values: Any?...) -> String? {
        for value in values {
            if let string = value as? String,
               let normalized = normalizedNonEmpty(string) {
                return normalized
            }
            if let number = value as? NSNumber {
                let string = number.stringValue
                if let normalized = normalizedNonEmpty(string) {
                    return normalized
                }
            }
        }
        return nil
    }

    private static func firstDate(from values: Any?...) -> Date? {
        for value in values {
            if let string = value as? String, let date = parseISO(string) {
                return date
            }
            if let number = value as? NSNumber {
                return Date(timeIntervalSince1970: number.doubleValue)
            }
        }
        return nil
    }

    private static func anyInt(_ value: Any?) -> Int {
        if let n = value as? NSNumber { return n.intValue }
        if let i = value as? Int { return i }
        return 0
    }

    private static func anyBool(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return false
    }
}

private extension Data {
    func contains(asciiSequence sequence: String) -> Bool {
        guard let needle = sequence.data(using: .ascii) else { return false }
        return self.range(of: needle) != nil
    }
}
