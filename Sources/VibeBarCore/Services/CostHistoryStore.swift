import Foundation
import VibeBarLocalKit

/// Persists daily cost samples with source-aware update semantics.
///
/// Local session scans use `max(saved, freshly-scanned)` for each (tool, day)
/// so old data isn't lost when Codex/Claude rotate their JSONL logs. This means:
///   - If Codex log rotation drops a session that occurred 28 days ago, the
///     saved value stays.
///   - If a fresh scan finds a higher cost (because the user added new sessions
///     that day), we replace with the higher number.
///   - If a scan returns a lower number (rotation removed entries), we keep
///     the saved one.
///
/// Authoritative account-wide sources such as Cursor use replacement semantics
/// through `replaceAndAugment`, so provider corrections can lower or remove a
/// previously reported day.
///
/// File: `~/.vibebar/cost_history.json` (mode 0600). Retention is controlled
/// by `AppSettings.costData.retentionDays`.
public actor CostHistoryStore {
    public static let shared = CostHistoryStore()

    private struct Entry: Codable {
        let tool: String
        let date: String      // YYYY-MM-DD
        var costUSD: Double
        var totalTokens: Int
        /// Top models for the day, by cost. Optional so pre-v3 files decode;
        /// nil on days recorded before the field existed. Persisted so the
        /// chart's day inspector keeps its model mix after the source logs
        /// rotate away — AntiGravity keeps ~9 days of conversations, and
        /// "Model detail is unavailable" for anything older was this.
        var models: [ModelEntry]?
        // The replaceable part of a Grok day. Pre-hook entries were all CLI.
        var grokDesktop: DailyCostPoint? = nil
    }

    struct ModelEntry: Codable, Equatable {
        let name: String
        var costUSD: Double
        var totalTokens: Int
    }

    /// Per-day cap: the inspector lists a handful, and eight covers every
    /// real mix seen so far without letting the file grow per model ever
    /// used on one day.
    private static let maxPersistedModelsPerDay = 8

    private static func persistedModels(
        from breakdowns: [CostSnapshot.ModelBreakdown]?
    ) -> [ModelEntry]? {
        guard let breakdowns, !breakdowns.isEmpty else { return nil }
        let capped = breakdowns
            .sorted { $0.costUSD > $1.costUSD }
            .prefix(maxPersistedModelsPerDay)
            .map { ModelEntry(name: $0.modelName, costUSD: $0.costUSD, totalTokens: $0.totalTokens) }
        return capped.isEmpty ? nil : Array(capped)
    }
    private struct Storage: Codable {
        var schemaVersion: Int
        var calculationVersion: Int?
        /// One-time data corrections already applied (see
        /// `applyHistoryCorrectionsIfNeeded`). Distinct from
        /// `calculationVersion`: those corrections fix bad *stored* values a
        /// re-scan can't lower under max-merge, without wiping every tool the
        /// way a `calculationVersion` bump does. `nil` on pre-correction files.
        var historyCorrectionVersion: Int?
        /// Tools whose recent days the next complete scan must *replace*
        /// rather than max-merge — a correction that needs fresh scan data,
        /// so it cannot finish at load time. See
        /// `applyHistoryCorrectionsIfNeeded` (v3) and `mergeAndAugment`.
        /// `nil` when nothing is pending.
        var pendingRecentDayReplacements: [String]?
        // nil once v7 is consumed. False means v7 overlaps an older
        // replacement, which still applies on days without any moves.
        var pendingStepDateRepair: Bool? = nil
        var pendingStepMoves: [String: StepDateReceipt]? = nil
        /// Tools whose whole retained history the next complete scan must
        /// replace — see `applyHistoryCorrectionsIfNeeded` (v4) and
        /// `mergeAndAugment`. `nil` when nothing is pending.
        var pendingFullHistoryReplacements: [String]?
        var entries: [Entry]

        init(
            schemaVersion: Int = CostHistoryStore.storageSchemaVersion,
            calculationVersion: Int? = CostUsagePricing.calculationVersion,
            historyCorrectionVersion: Int? = CostHistoryStore.currentHistoryCorrectionVersion,
            pendingRecentDayReplacements: [String]? = nil,
            pendingFullHistoryReplacements: [String]? = nil,
            entries: [Entry]
        ) {
            self.schemaVersion = schemaVersion
            self.calculationVersion = calculationVersion
            self.historyCorrectionVersion = historyCorrectionVersion
            self.pendingRecentDayReplacements = pendingRecentDayReplacements
            self.pendingFullHistoryReplacements = pendingFullHistoryReplacements
            self.entries = entries
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, calculationVersion, historyCorrectionVersion, pendingRecentDayReplacements
            case pendingFullHistoryReplacements, pendingStepDateRepair, pendingStepMoves, entries
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.calculationVersion = try c.decodeIfPresent(Int.self, forKey: .calculationVersion)
            self.historyCorrectionVersion = try c.decodeIfPresent(Int.self, forKey: .historyCorrectionVersion)
            self.pendingStepMoves = try c.decodeIfPresent([String: StepDateReceipt].self, forKey: .pendingStepMoves)
            self.pendingStepDateRepair = try c.decodeIfPresent(Bool.self, forKey: .pendingStepDateRepair)
            self.pendingRecentDayReplacements = try c.decodeIfPresent(
                [String].self, forKey: .pendingRecentDayReplacements
            )
            self.pendingFullHistoryReplacements = try c.decodeIfPresent(
                [String].self, forKey: .pendingFullHistoryReplacements
            )
            self.entries = try c.decode([Entry].self, forKey: .entries)
        }
    }

    private let fileURL: URL
    /// Last-good protection: this file is the only copy of days whose
    /// session logs have rotated away, so it cannot be rebuilt by a re-scan.
    private var stateFile: LastGoodStateFile
    /// The file is there but neither it nor its `.bak` decodes. Merges still
    /// update the in-memory copy so this launch shows what it scanned, but
    /// nothing is written over the file until it reads again.
    private var isFileUnreadable = false
    private let dateFormatter: DateFormatter
    private let legacyUTCDateFormatter: DateFormatter
    private let calendar: Calendar

    /// In-memory copy of the last loaded/saved storage. Refresh paths can
    /// merge against this without re-reading the file every time.
    private var cachedStorage: Storage?
    /// When we last persisted to disk. Used to throttle write-back so a
    /// burst of `mergeSeries` calls (one per tool, one per refresh) doesn't
    /// re-encode and rewrite ~200 KB of JSON for every call.
    private var lastSavedAt: Date?
    /// Coalesce throttled writes — pending edits are flushed via this task.
    private var pendingFlushTask: Task<Void, Never>?
    /// Pending edits to flush. Set whenever `save(_:)` is called inside the
    /// throttle window.
    private var pendingStorage: Storage?

    /// Flush the cache to disk at most once per this interval. Refresh runs
    /// fire roughly every 10 minutes (default `refreshIntervalSeconds`); 30
    /// seconds is fast enough to recover unsaved data after a crash but slow
    /// enough that a typical refresh round writes the file at most once.
    private static let saveThrottleInterval: TimeInterval = 30
    private static let storageSchemaVersion = 2
    /// Bumped to run a new one-time history correction on the next load.
    /// v1: drop legacy AntiGravity entries inflated by the cumulative
    /// cache-read over-count, so a corrected re-scan rebuilds them clean.
    /// v2: drop AntiGravity entries priced from coarse routed model aliases
    /// such as `gemini-default`, so the precise per-turn model labels can
    /// rebuild both the ranking and daily cost without max-merge pinning the
    /// old, usually higher Gemini Pro fallback price.
    /// v3: Codex counted a resumed / forked thread's whole history again on
    /// the first request of each new rollout file
    /// (`CostUsageScanner.codexParserVersion` 1). Max-merge can never lower
    /// those days, so the first complete Codex scan after this replaces the
    /// recent Codex days it re-derived (see `mergeAndAugment`). Older days
    /// are kept as they are.
    /// v4: three scanner corrections. Grok Build differenced the context
    /// size instead of reading `turn_completed.usage`, and Mistral Vibe
    /// dated a growing session at its last save, so one session landed on
    /// two days. Their logs are kept for good, so the first complete scan
    /// of each replaces every day of their retained history it covers (see
    /// `mergeAndAugment`). AntiGravity counted output twice and differenced
    /// its per-request cache read; it keeps only a few days of
    /// conversations, so its recent days are replaced the way v3 replaces
    /// Codex's. The v1/v2 AntiGravity drop is not repeated.
    /// v5: Codex counted from its per-response usage records and priced at
    /// the tier each thread ran on (not today's config), Claude priced with
    /// one-hour cache writes and counted once per response across copied
    /// sessions, AntiGravity priced at its Gemini / Claude list prices, and
    /// every long-context request billed whole; Gemini CLI counted once for
    /// a request both its chat files and its telemetry log recorded (the
    /// stored days hold the sum of both). Their recent days are
    /// replaced by the first complete scan, as v3 did for Codex.
    /// v7: move reopened AntiGravity desktop requests to their model-step days.
    /// v8: Codex auto-review responses. Rollouts the previous parser read
    /// counted some reviews twice (the ledger's `codex_guardian_copy_v1`
    /// re-read removed those rows), and a scan that met the parent thread's
    /// copy of a review before the guardian's priced it at the parent's tier
    /// — both only ever high, so max-merge kept them. The first complete
    /// Codex scan replaces its recent days, as v3 did.
    private static let currentHistoryCorrectionVersion = 8

    /// How far back a pending recent-day replacement reaches, counting
    /// today: the request ledger's detail window, so the cost cards and the
    /// Workbench are corrected over the same days.
    public static let recentDayReplacementDays = 30

    init(
        fileURL: URL = CostHistoryStore.defaultFileURL(),
        timeZone: TimeZone = .current
    ) {
        self.fileURL = fileURL
        self.stateFile = LastGoodStateFile(url: fileURL, maxBytes: Self.maxFileBytes)
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX")
        cal.timeZone = timeZone
        self.calendar = cal
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        self.dateFormatter = f
        let legacy = DateFormatter()
        legacy.dateFormat = "yyyy-MM-dd"
        legacy.calendar = Calendar(identifier: .gregorian)
        legacy.timeZone = TimeZone(identifier: "UTC")
        legacy.locale = Locale(identifier: "en_US_POSIX")
        self.legacyUTCDateFormatter = legacy
    }

    public static func defaultFileURL() -> URL {
        try? VibeBarLocalStore.ensureBaseDirectory()
        return VibeBarLocalStore.costHistoryURL
    }

    /// Bulk merge a series of daily samples for one tool. Each sample is
    /// max-merged with what's saved for the same (tool, date) key.
    public func mergeSeries(
        _ series: [DailyCostPoint],
        tool: ToolType,
        retentionDays: Int = CostDataSettings.defaultRetentionDays,
        dailyModels: [Date: [CostSnapshot.ModelBreakdown]] = [:]
    ) {
        mergeSeries(
            series, tool: tool, retentionDays: retentionDays,
            dailyModels: dailyModels, replacement: nil
        )
    }

    /// A one-time correction carried by a complete scan: from `fromKey` on,
    /// what the scan re-derived replaces what is stored.
    private struct DayReplacement {
        /// First day key (inclusive) the replacement reaches; `""` for a
        /// whole-history replacement.
        let fromKey: String
        /// Day keys the scan read source files for. A day here that the
        /// series has nothing for was re-derived as empty, so its stored
        /// entry goes; a day missing here may have lost its source files
        /// and keeps what is stored.
        let coveredKeys: Set<String>
        /// Which pending list this replacement clears.
        let wholeHistory: Bool
        var movedUsage: [DailyCostPoint]? = nil
        var repairOtherDays: Bool = false
        var clearsRecentReplacement: Bool = true
    }

    /// With a `replacement`, a day from its `fromKey` on that the series
    /// reports replaces the stored one instead of being max-merged, and a
    /// covered day the series has nothing for is removed (an absent day is
    /// a zero everywhere this store is read).
    private func mergeSeries(
        _ series: [DailyCostPoint],
        tool: ToolType,
        retentionDays: Int,
        dailyModels: [Date: [CostSnapshot.ModelBreakdown]],
        replacement: DayReplacement?,
        desktopShares: [Date: DailyCostPoint] = [:]
    ) {
        let replacingFrom = replacement?.movedUsage == nil || replacement?.repairOtherDays == true
            ? replacement?.fromKey : nil
        let adjusted = Set((replacement?.movedUsage ?? []).map { dateFormatter.string(from: $0.date) })
        var storage = load()
        if let replacement {
            // Cleared in the same write as the replacement it stands for. A
            // whole-history replacement covers the recent days too.
            if tool == .antigravity {
                storage.pendingStepDateRepair = nil
                storage.pendingStepMoves = nil
            }
            if replacement.clearsRecentReplacement {
                storage.pendingRecentDayReplacements?.removeAll { $0 == tool.rawValue }
                if storage.pendingRecentDayReplacements?.isEmpty == true {
                    storage.pendingRecentDayReplacements = nil
                }
            }
            if replacement.wholeHistory {
                storage.pendingFullHistoryReplacements?.removeAll { $0 == tool.rawValue }
                if storage.pendingFullHistoryReplacements?.isEmpty == true {
                    storage.pendingFullHistoryReplacements = nil
                }
            }
        }
        // A complete scan covers the remaining files, not every source
        // that contributed to a saved day. Subtract only proven moves,
        // then use the regular max merge for any unrelated usage.
        if let replacement, let moves = replacement.movedUsage {
            for point in moves {
                let key = dateFormatter.string(from: point.date)
                // The scanner established eligibility when it recorded both
                // sides. A retry after midnight must not drop only the debit.
                guard let i = storage.entries.firstIndex(where: { $0.tool == tool.rawValue && $0.date == key }) else {
                    // A vanished source cannot recreate the destination below.
                    if point.totalTokens < 0 {
                        storage.entries.append(Entry(tool: tool.rawValue, date: key,
                            costUSD: max(0, -point.costUSD), totalTokens: -point.totalTokens))
                    }
                    continue
                }
                guard storage.entries[i].totalTokens >= point.totalTokens else { continue }
                storage.entries[i].totalTokens -= point.totalTokens
                storage.entries[i].costUSD = max(0, storage.entries[i].costUSD - point.costUSD)
                storage.entries[i].models = nil
                if storage.entries[i].totalTokens == 0 { storage.entries.remove(at: i) }
            }
        }
        let toolKey = tool.rawValue
        let cutoffKey = retentionCutoffKey(retentionDays: retentionDays)
        var modelsByKey: [String: [CostSnapshot.ModelBreakdown]] = [:]
        for (day, breakdowns) in dailyModels {
            modelsByKey[dateFormatter.string(from: day)] = breakdowns
        }
        // Receipt days obey the same invariant on full and partial scans:
        // max(saved CLI, observed CLI) + current desktop, per metric. Only
        // the persisted desktop share is reversible. A zero receipt can
        // arrive without a series point when the CLI winner crossed midnight.
        var receiptDays = Set<String>()
        for (date, share) in desktopShares {
            let key = dateFormatter.string(from: date)
            receiptDays.insert(key)
            guard let i = storage.entries.firstIndex(where: { $0.tool == toolKey && $0.date == key }) else { continue }
            let previous = storage.entries[i].grokDesktop
            guard previous != share else { continue }
            storage.entries[i].totalTokens = max(0, storage.entries[i].totalTokens - (previous?.totalTokens ?? 0))
                + share.totalTokens
            storage.entries[i].costUSD = max(0, storage.entries[i].costUSD - (previous?.costUSD ?? 0))
                + share.costUSD
            storage.entries[i].grokDesktop = share
            storage.entries[i].models = nil
            if storage.entries[i].totalTokens == 0 && storage.entries[i].costUSD == 0 {
                storage.entries.remove(at: i)
            }
        }
        for point in series {
            let key = dateFormatter.string(from: point.date)
            if let cutoffKey, key < cutoffKey { continue }
            // A day is replaced only where the scan says it covered it: a
            // point alone (a session that ran past midnight) is not proof
            // the scan saw the whole day, and falls back to the max-merge.
            if let replacingFrom, key >= replacingFrom, !adjusted.contains(key), !receiptDays.contains(key),
               replacement?.coveredKeys.contains(key) ?? true,
               point.costUSD > 0 || point.totalTokens > 0,
               let idx = storage.entries.firstIndex(where: { $0.tool == toolKey && $0.date == key }) {
                storage.entries[idx].costUSD = point.costUSD
                storage.entries[idx].totalTokens = point.totalTokens
                storage.entries[idx].models = Self.persistedModels(from: modelsByKey[key])
                storage.entries[idx].grokDesktop = desktopShares[point.date]
            } else if let idx = storage.entries.firstIndex(where: { $0.tool == toolKey && $0.date == key }) {
                // The models follow whichever side won the token max: a
                // fresh scan that saw at least as much of the day is the
                // better witness; a rotated-away day keeps its stored mix.
                let freshWins = point.totalTokens >= storage.entries[idx].totalTokens
                storage.entries[idx].costUSD = max(storage.entries[idx].costUSD, point.costUSD)
                storage.entries[idx].totalTokens = max(storage.entries[idx].totalTokens, point.totalTokens)
                if freshWins, let fresh = Self.persistedModels(from: modelsByKey[key]) {
                    storage.entries[idx].models = fresh
                }
            } else if point.costUSD > 0 || point.totalTokens > 0 {
                storage.entries.append(Entry(
                    tool: toolKey,
                    date: key,
                    costUSD: point.costUSD,
                    totalTokens: point.totalTokens,
                    models: Self.persistedModels(from: modelsByKey[key]),
                    grokDesktop: desktopShares[point.date]
                ))
            }
        }
        if let replacement, replacingFrom != nil {
            let reported = Set(series.lazy
                .filter { $0.costUSD > 0 || $0.totalTokens > 0 }
                .map { self.dateFormatter.string(from: $0.date) })
            storage.entries.removeAll { entry in
                entry.tool == toolKey
                    && entry.date >= replacement.fromKey
                    && replacement.coveredKeys.contains(entry.date)
                    && !receiptDays.contains(entry.date)
                    && !adjusted.contains(entry.date)
                    && !reported.contains(entry.date)
            }
        }
        prune(&storage, retentionDays: retentionDays)
        save(storage, immediately: replacement?.movedUsage != nil)
    }

    /// Merge a CostSnapshot's daily history with stored data and return a fresh
    /// snapshot whose totals reflect the max-merged daily series.
    ///
    /// When a history correction left this tool pending and the snapshot
    /// says its scan was complete (`CostScanCoverage.isComplete`), the
    /// correction is applied once: for `pendingFullHistoryReplacements`
    /// every covered day of the retained history is replaced, for
    /// `pendingRecentDayReplacements` the covered days within
    /// `recentDayReplacementDays`. The marker is cleared in the same write —
    /// so the correction is applied exactly once, and re-applied (with the
    /// same result) only if that write never reached disk. An incomplete
    /// scan, or one that says nothing about its coverage, is max-merged and
    /// leaves the marker for the next pass.
    public func mergeAndAugment(
        _ snapshot: CostSnapshot,
        retentionDays: Int = CostDataSettings.defaultRetentionDays
    ) -> CostSnapshot {
        var replacement: DayReplacement?
        var storage = load()
        let toolKey = snapshot.tool.rawValue
        // Standalone scans may not have the history actor at ingest time.
        // Only a newly witnessed request transition may reopen a completed
        // repair. A warm cache alone cannot replay old credits.
        if snapshot.tool == .antigravity, storage.pendingStepDateRepair == nil,
           let coverage = snapshot.scanCoverage, !coverage.returningMoves.isEmpty {
            for key in coverage.returningMoves {
                if let receipt = coverage.stepMoves?[key] {
                    _ = stageStepMoves(receipt, source: key, returning: true)
                }
            }
            storage = load()
        }
        let dateRepair = snapshot.tool == .antigravity && storage.pendingStepDateRepair != nil
            && storage.pendingRecentDayReplacements?.contains(toolKey) == true
        var receipts = storage.pendingStepMoves ?? [:]
        if dateRepair, let incoming = snapshot.scanCoverage?.stepMoves {
            for (source, latest) in incoming {
                if let saved = receipts[source] {
                    receipts[source] = snapshot.scanCoverage?.returningMoves.contains(source) == true
                        ? latest : saved.advancing(with: latest.observed)
                } else if snapshot.scanCoverage?.returningMoves.isEmpty != false
                            || snapshot.scanCoverage?.returningMoves.contains(source) == true {
                    receipts[source] = latest
                }
            }
        }
        let totals = Dictionary(grouping: receipts.values.flatMap(\.moves), by: \.date).map { date, moves in
            DailyCostPoint(date: date, costUSD: moves.reduce(0) { $0 + $1.costUSD },
                           totalTokens: moves.reduce(0) { $0 + $1.totalTokens })
        }
        if dateRepair, snapshot.scanCoverage?.isComplete != true, !totals.isEmpty {
            if snapshot.scanCoverage?.liveSourcesComplete == true, storage.pendingStepMoves == receipts {
                // The durable journal proves both sides of these identified moves.
                // Leave any broader day correction queued until coverage can prove it.
                replacement = DayReplacement(
                    fromKey: "", coveredKeys: [], wholeHistory: false, movedUsage: totals,
                    clearsRecentReplacement: storage.pendingStepDateRepair == true
                )
            } else {
                // Defer only days with an outstanding transfer. Every other
                // day can still advance while a different source is offline.
                if storage.pendingStepMoves != receipts {
                    var staged = storage
                    staged.pendingStepMoves = receipts
                    save(staged, immediately: true)
                }
                let affected = Set(totals.map { dateFormatter.string(from: $0.date) })
                mergeSeries(snapshot.dailyHistory.filter { !affected.contains(dateFormatter.string(from: $0.date)) },
                            tool: snapshot.tool, retentionDays: retentionDays,
                            dailyModels: snapshot.dailyModelBreakdown, replacement: nil)
                return augmentedSnapshot(snapshot, retentionDays: retentionDays)
            }
        }
        if let coverage = snapshot.scanCoverage, coverage.isComplete {
            let coveredKeys = Set(coverage.coveredDays.map { dateFormatter.string(from: $0) })
            if storage.pendingFullHistoryReplacements?.contains(toolKey) == true {
                replacement = DayReplacement(fromKey: "", coveredKeys: coveredKeys, wholeHistory: true)
            } else if storage.pendingRecentDayReplacements?.contains(toolKey) == true {
                let today = calendar.startOfDay(for: snapshot.updatedAt)
                let start = calendar.date(
                    byAdding: .day, value: -(Self.recentDayReplacementDays - 1), to: today
                ) ?? today
                replacement = DayReplacement(
                    fromKey: dateFormatter.string(from: start),
                    coveredKeys: coveredKeys,
                    wholeHistory: false,
                    movedUsage: dateRepair ? totals : nil,
                    repairOtherDays: storage.pendingStepDateRepair == false
                )
            }
        }
        mergeSeries(
            snapshot.dailyHistory,
            tool: snapshot.tool,
            retentionDays: retentionDays,
            dailyModels: snapshot.dailyModelBreakdown,
            replacement: replacement,
            desktopShares: snapshot.scanCoverage?.grokDesktopShares ?? [:]
        )
        return augmentedSnapshot(snapshot, retentionDays: retentionDays)
    }

    /// Replace the complete retained series for an authoritative source, then
    /// rebuild its window totals from that corrected history. A successful
    /// Cursor dashboard response covers the requested retention interval in
    /// full, so omitted days are authoritative zeroes rather than rotated logs.
    public func replaceAndAugment(
        _ snapshot: CostSnapshot,
        retentionDays: Int = CostDataSettings.defaultRetentionDays
    ) -> CostSnapshot {
        guard snapshot.tool == .cursor else {
            return mergeAndAugment(snapshot, retentionDays: retentionDays)
        }
        replaceSeries(
            snapshot.dailyHistory,
            tool: snapshot.tool,
            now: snapshot.updatedAt,
            retentionDays: retentionDays,
            dailyModels: snapshot.dailyModelBreakdown
        )
        return augmentedSnapshot(snapshot, retentionDays: retentionDays)
    }

    private func replaceSeries(
        _ series: [DailyCostPoint],
        tool: ToolType,
        now: Date,
        retentionDays: Int,
        dailyModels: [Date: [CostSnapshot.ModelBreakdown]] = [:]
    ) {
        var storage = load()
        let toolKey = tool.rawValue
        let cutoffKey = retentionCutoffKey(now: now, retentionDays: retentionDays)
        var modelsByKey: [String: [CostSnapshot.ModelBreakdown]] = [:]
        for (day, breakdowns) in dailyModels {
            modelsByKey[dateFormatter.string(from: day)] = breakdowns
        }
        var replacements: [String: Entry] = [:]
        for point in series {
            let key = dateFormatter.string(from: point.date)
            if let cutoffKey, key < cutoffKey { continue }
            guard point.costUSD > 0 || point.totalTokens > 0 else { continue }
            replacements[key] = Entry(
                tool: toolKey,
                date: key,
                costUSD: point.costUSD,
                totalTokens: point.totalTokens,
                models: Self.persistedModels(from: modelsByKey[key])
            )
        }
        storage.entries.removeAll { $0.tool == toolKey }
        storage.entries.append(contentsOf: replacements.values)
        prune(&storage, retentionDays: retentionDays)
        save(storage)
    }

    private func augmentedSnapshot(
        _ snapshot: CostSnapshot,
        retentionDays: Int
    ) -> CostSnapshot {
        let storage = load()
        let toolKey = snapshot.tool.rawValue
        let today = calendar.startOfDay(for: snapshot.updatedAt)
        let weekCutoff = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let monthCutoff = calendar.date(byAdding: .day, value: -29, to: today) ?? today

        var todayCost = 0.0, todayTokens = 0
        var weekCost = 0.0, weekTokens = 0
        var monthCost = 0.0, monthTokens = 0
        var allCost = 0.0, allTokens = 0
        var dailyPoints: [DailyCostPoint] = []
        var persistedDayModels: [Date: [CostSnapshot.ModelBreakdown]] = [:]
        let cutoffKey = retentionCutoffKey(now: snapshot.updatedAt, retentionDays: retentionDays)
        for entry in storage.entries where entry.tool == toolKey {
            if let cutoffKey, entry.date < cutoffKey { continue }
            guard let day = dateFormatter.date(from: entry.date) else { continue }
            let normalizedDay = calendar.startOfDay(for: day)
            guard normalizedDay <= today else { continue }
            dailyPoints.append(DailyCostPoint(date: normalizedDay, costUSD: entry.costUSD, totalTokens: entry.totalTokens))
            if let models = entry.models, !models.isEmpty {
                persistedDayModels[normalizedDay] = models.map {
                    CostSnapshot.ModelBreakdown(modelName: $0.name, costUSD: $0.costUSD, totalTokens: $0.totalTokens)
                }
            }
            allCost += entry.costUSD
            allTokens += entry.totalTokens
            if calendar.isDate(normalizedDay, inSameDayAs: snapshot.updatedAt) {
                todayCost += entry.costUSD
                todayTokens += entry.totalTokens
            }
            if normalizedDay >= weekCutoff {
                weekCost += entry.costUSD
                weekTokens += entry.totalTokens
            }
            if normalizedDay >= monthCutoff {
                monthCost += entry.costUSD
                monthTokens += entry.totalTokens
            }
        }
        dailyPoints.sort { $0.date < $1.date }

        return CostSnapshot(
            tool: snapshot.tool,
            todayCostUSD: todayCost,
            last7DaysCostUSD: weekCost,
            last30DaysCostUSD: monthCost,
            allTimeCostUSD: allCost,
            todayTokens: todayTokens,
            last7DaysTokens: weekTokens,
            last30DaysTokens: monthTokens,
            allTimeTokens: allTokens,
            dailyHistory: dailyPoints,
            todayHourlyHistory: snapshot.todayHourlyHistory,
            yesterdayHourlyHistory: snapshot.yesterdayHourlyHistory,
            recentHourlyHistory: snapshot.recentHourlyHistory,
            hourlyCoverageStart: snapshot.hourlyCoverageStart,
            heatmap: snapshot.heatmap,
            modelBreakdowns: snapshot.modelBreakdowns,
            last7DaysModelBreakdowns: snapshot.last7DaysModelBreakdowns,
            // The live scan's per-day mix wins for the days it actually saw;
            // days whose source logs rotated away fall back to the top-8 mix
            // persisted alongside their totals.
            dailyModelBreakdown: persistedDayModels.merging(
                snapshot.dailyModelBreakdown,
                uniquingKeysWith: { _, live in live }
            ),
            hourlyModelBreakdown: snapshot.hourlyModelBreakdown,
            jsonlFilesFound: snapshot.jsonlFilesFound,
            updatedAt: snapshot.updatedAt
        )
    }

    struct SyncDay: Equatable, Sendable {
        let tool: ToolType
        let day: String
        let tokens: Int64
        let micros: Int64
    }

    func syncDays(before day: String) -> [SyncDay] {
        load().entries.compactMap { entry in
            guard entry.date < day, let tool = ToolType(rawValue: entry.tool), tool != .cursor,
                  let harness = Harness.defaultHarness(for: tool), harness != .grokBot, harness != .cursor,
                  let micros = Int64(exactly: (entry.costUSD * 1_000_000).rounded()),
                  (0...10_000_000_000_000).contains(micros), entry.totalTokens >= 0,
                  entry.totalTokens <= 10_000_000_000_000, entry.totalTokens > 0 || micros > 0 else { return nil }
            return SyncDay(tool: tool, day: entry.date, tokens: Int64(entry.totalTokens), micros: micros)
        }
    }

    public func history(
        for tool: ToolType,
        days dayCount: Int? = nil,
        now: Date = Date(),
        retentionDays: Int = CostDataSettings.defaultRetentionDays
    ) -> CostHistory {
        let storage = load()
        let toolKey = tool.rawValue
        let today = calendar.startOfDay(for: now)
        var byDate: [String: Entry] = [:]
        for entry in storage.entries where entry.tool == toolKey {
            byDate[entry.date] = entry
        }

        if dayCount == nil, CostDataSettings.isUnlimitedRetention(retentionDays) {
            let points = storage.entries
                .filter { $0.tool == toolKey }
                .compactMap { entry -> DailyCostPoint? in
                    guard let day = dateFormatter.date(from: entry.date) else { return nil }
                    return DailyCostPoint(
                        date: calendar.startOfDay(for: day),
                        costUSD: entry.costUSD,
                        totalTokens: entry.totalTokens
                    )
                }
                .sorted { $0.date < $1.date }
            return CostHistory(tool: tool, days: points, updatedAt: now)
        }

        let count = dayCount ?? CostDataSettings.normalizedRetentionDays(retentionDays)
        var points: [DailyCostPoint] = []
        for offset in stride(from: count - 1, through: 0, by: -1) {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let key = dateFormatter.string(from: day)
            if let entry = byDate[key] {
                points.append(DailyCostPoint(date: day, costUSD: entry.costUSD, totalTokens: entry.totalTokens))
            } else if dayCount != nil {
                points.append(DailyCostPoint(date: day, costUSD: 0, totalTokens: 0))
            }
        }
        return CostHistory(tool: tool, days: points, updatedAt: now)
    }

    /// Day keys (this store's `yyyy-MM-dd` format) for `tool` whose
    /// persisted entries carry totals but no model mix — days recorded
    /// before per-day models were persisted, or merged from a scan that had
    /// no per-model detail for them.
    public func daysMissingModels(tool: ToolType) -> [String] {
        let toolKey = tool.rawValue
        return load().entries
            .filter { $0.tool == toolKey && ($0.models?.isEmpty ?? true) }
            .map(\.date)
    }

    /// A backfill candidate must account for at least this share of the
    /// day's persisted tokens (or cost, for token-less days). The ledger can
    /// hold only part of a day — rows ingested before the source rotated, or
    /// dropped by a since-fixed bug — and presenting a partial mix as the
    /// whole day's breakdown would misstate it. An under-covered day stays
    /// unfilled, so it remains repairable by a later re-ingest.
    private static let backfillCoverageFraction = 0.9

    /// One-way backfill from request-level evidence (the usage ledger):
    /// fills only entries that have no model mix yet, never overwriting one
    /// a scan persisted, and only when the evidence covers the day — see
    /// `backfillCoverageFraction`. Day keys use this store's `yyyy-MM-dd`
    /// format.
    public func backfillDayModels(
        tool: ToolType,
        modelsByDay: [String: [CostSnapshot.ModelBreakdown]]
    ) {
        guard !modelsByDay.isEmpty else { return }
        var storage = load()
        let toolKey = tool.rawValue
        var changed = false
        for idx in storage.entries.indices {
            let entry = storage.entries[idx]
            guard entry.tool == toolKey,
                  entry.models?.isEmpty ?? true,
                  let candidate = modelsByDay[entry.date]
            else { continue }
            let coveredTokens = candidate.reduce(0) { $0 + $1.totalTokens }
            let coveredCost = candidate.reduce(0.0) { $0 + $1.costUSD }
            let covered: Bool
            if entry.totalTokens > 0 {
                covered = Double(coveredTokens)
                    >= Double(entry.totalTokens) * Self.backfillCoverageFraction
            } else if entry.costUSD > 0 {
                covered = coveredCost >= entry.costUSD * Self.backfillCoverageFraction
            } else {
                covered = true
            }
            guard covered, let fill = Self.persistedModels(from: candidate) else { continue }
            storage.entries[idx].models = fill
            changed = true
        }
        if changed { save(storage) }
    }

    /// Carry a ledger repricing into the stored daily totals.
    ///
    /// Max-merge means a re-scan at a lower price can never lower a day this
    /// store already holds — the price correction would reach the Workbench
    /// (which reads the repriced ledger) but not the cost cards. The ledger
    /// knows exactly how much each (tool, day, model) moved, so that delta is
    /// applied here: the day's total and the matching model's share shift by
    /// it, floored at zero. Days this store does not hold are left alone
    /// rather than invented from a delta. A day the ledger saw only part of
    /// can end up under its true value; the next scan's max-merge restores
    /// any day whose source logs are still on disk. Returns whether anything
    /// changed.
    @discardableResult
    public func applyPricingRevision(_ changes: [PricingRevisionCostChange]) -> Bool {
        guard !changes.isEmpty else { return false }
        var byDay: [String: [PricingRevisionCostChange]] = [:]
        for change in changes where change.deltaUSD.isFinite && change.grokDesktopDeltaUSD.isFinite
            && (change.deltaUSD != 0 || change.grokDesktopDeltaUSD != 0) {
            byDay["\(change.tool.rawValue)\u{0}\(change.day)", default: []].append(change)
        }
        guard !byDay.isEmpty else { return false }
        var storage = load()
        var changed = false
        for idx in storage.entries.indices {
            let entry = storage.entries[idx]
            guard let dayChanges = byDay["\(entry.tool)\u{0}\(entry.date)"] else { continue }
            let total = dayChanges.reduce(0.0) { $0 + $1.deltaUSD }
            // Move the reversible baseline with the total. A receipt not yet
            // merged into history will bring its full price on the next scan.
            let desktopDelta = dayChanges.reduce(0.0) { $0 + $1.grokDesktopDeltaUSD }
            if desktopDelta != 0 {
                let old = entry.grokDesktop
                let previous = old?.costUSD ?? 0
                let revised = old == nil ? 0 : max(0, previous + desktopDelta)
                let cli = max(0, entry.costUSD - previous + (total - desktopDelta))
                storage.entries[idx].costUSD = cli + revised
                if let old {
                    storage.entries[idx].grokDesktop = DailyCostPoint(
                        date: old.date, costUSD: revised, totalTokens: old.totalTokens
                    )
                }
            } else {
                storage.entries[idx].costUSD = max(0, entry.costUSD + total)
            }
            if var models = entry.models {
                for change in dayChanges {
                    guard let m = models.firstIndex(where: { $0.name == change.model }) else { continue }
                    let delta = change.deltaUSD - (entry.grokDesktop == nil ? change.grokDesktopDeltaUSD : 0)
                    models[m].costUSD = max(0, models[m].costUSD + delta)
                }
                storage.entries[idx].models = models.sorted { $0.costUSD > $1.costUSD }
            }
            changed = true
        }
        if changed { save(storage) }
        return changed
    }

    public func prune(retentionDays: Int) {
        var storage = load()
        prune(&storage, retentionDays: retentionDays)
        save(storage)
    }

    @discardableResult
    public func eraseAll() -> Bool {
        eraseContents()
    }

    func eraseAll(privacyOperation: GrokDesktopHook.PrivacyCleanup?) throws -> Bool {
        try GrokDesktopHook.withPrivacyCleanup(privacyOperation) { eraseContents() }
    }

    private func eraseContents() -> Bool {
        cachedStorage = Storage(entries: [])
        pendingStorage = nil
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        lastSavedAt = nil
        isFileUnreadable = false
        return stateFile.removeAll()
    }

    /// Block until any pending throttled writes have flushed. Useful from
    /// shutdown paths or tests.
    public func flushPendingWrites() async {
        if let storage = pendingStorage {
            persist(storage)
            pendingStorage = nil
            lastSavedAt = Date()
        }
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
    }

    private static let maxFileBytes = 16 * 1024 * 1024  // 16 MB safety cap; real file is < 200 KB

    private func load() -> Storage {
        if let cached = cachedStorage { return cached }
        // `maxFileBytes` is the defensive size check: an oversized file is
        // treated as corrupt rather than handed to the JSONDecoder. The
        // legitimate file is well under 1 MB even at 3-year retention.
        var storage: Storage
        switch stateFile.read({ try JSONDecoder().decode(Storage.self, from: $0) }) {
        case .missing:
            let empty = Storage(entries: [])
            cachedStorage = empty
            return empty
        case .unreadable:
            // Unknown, not empty: an empty start here would be saved over
            // every rotated-away day on the next flush.
            isFileUnreadable = true
            let empty = Storage(entries: [])
            cachedStorage = empty
            return empty
        case .loaded(let decoded), .recovered(let decoded):
            storage = decoded
        }
        if storage.schemaVersion >= Self.storageSchemaVersion,
           storage.calculationVersion != CostUsagePricing.calculationVersion {
            let empty = Storage(entries: [])
            persist(empty)
            cachedStorage = empty
            return empty
        }
        if migrateLegacyStorageIfNeeded(&storage) {
            persist(storage)
        }
        if applyHistoryCorrectionsIfNeeded(&storage) {
            persist(storage)
        }
        cachedStorage = storage
        return storage
    }

    /// Run any pending one-time history corrections. Unlike a
    /// `calculationVersion` bump (which wipes every tool's history so
    /// nothing recomputable from rotated-away logs survives), this targets
    /// only the specific bad data a correction addresses.
    private func applyHistoryCorrectionsIfNeeded(_ storage: inout Storage) -> Bool {
        let applied = storage.historyCorrectionVersion ?? 0
        guard applied < Self.currentHistoryCorrectionVersion else {
            return false
        }
        // v1 fixed cumulative-cache over-counting; v2 fixes pricing from
        // coarse routed model aliases. Both corrections need the same narrow
        // repair: drop only AntiGravity history, then let the corrected
        // `.db`/`.pb` scanner rebuild it. Other tools stay untouched. A file
        // that already took v2 must not lose its rebuilt AntiGravity days
        // again just because a later correction exists.
        if applied < 2 {
            let antigravityKey = ToolType.antigravity.rawValue
            storage.entries.removeAll { $0.tool == antigravityKey }
        }
        // v3: Codex days inflated by resumed-thread double counting. Nothing
        // is dropped — days whose rollouts are gone could never come back —
        // the next complete Codex scan replaces the recent days it covers.
        if applied < 3 {
            var pending = storage.pendingRecentDayReplacements ?? []
            if !pending.contains(ToolType.codex.rawValue) { pending.append(ToolType.codex.rawValue) }
            storage.pendingRecentDayReplacements = pending
        }
        // v4: Grok Build and Mistral Vibe rebuild their whole history from
        // their logs; AntiGravity its recent days. Nothing is dropped here.
        if applied < 4 {
            var full = storage.pendingFullHistoryReplacements ?? []
            for tool in [ToolType.grok, .mistralVibe] where !full.contains(tool.rawValue) {
                full.append(tool.rawValue)
            }
            storage.pendingFullHistoryReplacements = full
            // A file that took v1/v2 rebuilt AntiGravity from scratch already
            // under the old reader; only its recent days need the new one.
            var recent = storage.pendingRecentDayReplacements ?? []
            if !recent.contains(ToolType.antigravity.rawValue) {
                recent.append(ToolType.antigravity.rawValue)
            }
            storage.pendingRecentDayReplacements = recent
        }
        if applied < 6 {
            var pending = storage.pendingRecentDayReplacements ?? []
            for tool in [ToolType.codex, .grok] where !pending.contains(tool.rawValue) {
                pending.append(tool.rawValue)
            }
            storage.pendingRecentDayReplacements = pending
        }
        if applied < 5 {
            var recent = storage.pendingRecentDayReplacements ?? []
            for tool in [ToolType.codex, .claude, .antigravity, .gemini] where !recent.contains(tool.rawValue) {
                recent.append(tool.rawValue)
            }
            storage.pendingRecentDayReplacements = recent
        }
        if applied < 7 {
            var recent = storage.pendingRecentDayReplacements ?? []
            storage.pendingStepDateRepair = !recent.contains(ToolType.antigravity.rawValue)
            if storage.pendingStepDateRepair == true {
                recent.append(ToolType.antigravity.rawValue)
            }
            storage.pendingRecentDayReplacements = recent
        }
        // v8: Codex days holding a review twice, or at its parent's tier.
        if applied < 8 {
            var recent = storage.pendingRecentDayReplacements ?? []
            if !recent.contains(ToolType.codex.rawValue) { recent.append(ToolType.codex.rawValue) }
            storage.pendingRecentDayReplacements = recent
        }
        storage.historyCorrectionVersion = Self.currentHistoryCorrectionVersion
        return true
    }

    func pendingStepReceipts() -> [String: StepDateReceipt] {
        load().pendingStepMoves ?? [:]
    }

    /// A crash after ledger ingest must not erase the only remaining
    /// evidence of the original day. Preserve the debit while allowing
    /// a still-growing file to advance its contribution.
    func stageStepMoves(_ receipt: StepDateReceipt, source: String, returning: Bool) -> Bool {
        var storage = load()
        if returning, storage.pendingStepDateRepair == nil {
            let key = ToolType.antigravity.rawValue
            var recent = storage.pendingRecentDayReplacements ?? []
            storage.pendingStepDateRepair = !recent.contains(key)
            if !recent.contains(key) { recent.append(key) }
            storage.pendingRecentDayReplacements = recent
        }
        guard storage.pendingStepDateRepair != nil else { return true }
        let saved = storage.pendingStepMoves?[source]
        let moves = returning ? receipt : (saved?.advancing(with: receipt.observed) ?? receipt)
        guard moves != saved else { return true }
        if storage.pendingStepMoves == nil { storage.pendingStepMoves = [:] }
        storage.pendingStepMoves?[source] = moves
        guard persist(storage) else { return false }
        cachedStorage = storage
        pendingStorage = nil
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        lastSavedAt = Date()
        return true
    }

    private func save(_ storage: Storage, immediately: Bool = false) {
        cachedStorage = storage
        let now = Date()
        if !immediately, let last = lastSavedAt, now.timeIntervalSince(last) < Self.saveThrottleInterval {
            // Inside the throttle window: defer the write. The pending flush
            // task wakes after the remaining delay and persists the latest
            // value, coalescing any further writes that arrive in between.
            pendingStorage = storage
            scheduleFlush(after: Self.saveThrottleInterval - now.timeIntervalSince(last))
            return
        }
        persist(storage)
        pendingStorage = nil
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        lastSavedAt = now
    }

    @discardableResult
    private func persist(_ storage: Storage) -> Bool {
        guard !isFileUnreadable else { return false }
        guard let data = try? JSONEncoder().encode(storage) else { return false }
        do {
            try stateFile.write(data) { (try? JSONDecoder().decode(Storage.self, from: $0)) != nil }
            return true
        } catch {
            SafeLog.warn("Saving cost history failed: \(SafeLog.sanitize(error.localizedDescription))")
            return false
        }
    }

    private func scheduleFlush(after delay: TimeInterval) {
        if pendingFlushTask != nil { return }
        let nanoseconds = UInt64(max(0.05, delay) * 1_000_000_000)
        pendingFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            await self?.flushPendingWrites()
        }
    }

    private func prune(_ storage: inout Storage, retentionDays: Int) {
        guard let cutoffKey = retentionCutoffKey(retentionDays: retentionDays) else { return }
        storage.entries.removeAll { $0.date < cutoffKey }
    }

    private func retentionCutoffKey(now: Date = Date(), retentionDays: Int) -> String? {
        let normalized = CostDataSettings.normalizedRetentionDays(retentionDays)
        guard normalized > 0 else { return nil }
        let today = calendar.startOfDay(for: now)
        guard let cutoff = calendar.date(byAdding: .day, value: -(normalized - 1), to: today) else { return nil }
        let cutoffKey = dateFormatter.string(from: cutoff)
        return cutoffKey
    }

    private func migrateLegacyStorageIfNeeded(_ storage: inout Storage) -> Bool {
        guard storage.schemaVersion < Self.storageSchemaVersion else { return false }
        var byKey: [String: Entry] = [:]
        for entry in storage.entries {
            let migratedDate = legacyLocalStartOfDay(for: entry.date)
            let migratedKey = migratedDate.map { dateFormatter.string(from: $0) } ?? entry.date
            let compoundKey = "\(entry.tool)\u{0}\(migratedKey)"
            if var existing = byKey[compoundKey] {
                existing.costUSD = max(existing.costUSD, entry.costUSD)
                existing.totalTokens = max(existing.totalTokens, entry.totalTokens)
                byKey[compoundKey] = existing
            } else {
                byKey[compoundKey] = Entry(
                    tool: entry.tool,
                    date: migratedKey,
                    costUSD: entry.costUSD,
                    totalTokens: entry.totalTokens
                )
            }
        }
        storage.entries = Array(byKey.values)
        storage.schemaVersion = Self.storageSchemaVersion
        storage.calculationVersion = CostUsagePricing.calculationVersion
        return true
    }

    private func legacyLocalStartOfDay(for legacyKey: String) -> Date? {
        guard let legacyDate = legacyUTCDateFormatter.date(from: legacyKey) else { return nil }
        let base = calendar.startOfDay(for: legacyDate)
        for offset in -1...1 {
            guard let candidate = calendar.date(byAdding: .day, value: offset, to: base) else { continue }
            if legacyUTCDateFormatter.string(from: candidate) == legacyKey {
                return candidate
            }
        }
        return base
    }
}
