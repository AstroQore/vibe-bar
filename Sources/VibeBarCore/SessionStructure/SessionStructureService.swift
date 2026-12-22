import Foundation

/// Orchestrates structure parsing for the Workbench: sidecar first, parse on
/// a miss, keep the last few full structures in memory.
///
/// Every entry point is `async` on this actor and every parse runs in a
/// detached utility-priority task, so nothing here can block the main
/// thread; the actor stays responsive while a large file parses, and two
/// requests for the same file share one parse.
///
/// Size policy: a file up to `fullParseLimitBytes` (32 MiB) is parsed in
/// full detail on demand. A larger one is only ever parsed in outline detail
/// as a whole; its turns are materialized one byte window at a time
/// (`turn(at:for:)`), which reads that turn's lines and nothing else.
public actor SessionStructureService {
    public struct Configuration: Sendable, Hashable {
        public var fullParseLimitBytes: Int64
        /// Full structures kept in memory (LRU).
        public var cacheCapacity: Int
        /// `refresh` parses at most this many files per call…
        public var batchMaxFiles: Int
        /// …and stops once this many bytes have been parsed.
        public var batchByteBudget: Int64
        /// `refresh` skips files larger than this; they are parsed on demand.
        public var batchMaxFileBytes: Int64

        public init(
            fullParseLimitBytes: Int64 = 32 * 1024 * 1024,
            cacheCapacity: Int = 8,
            batchMaxFiles: Int = 48,
            batchByteBudget: Int64 = 192 * 1024 * 1024,
            batchMaxFileBytes: Int64 = 512 * 1024 * 1024
        ) {
            self.fullParseLimitBytes = fullParseLimitBytes
            self.cacheCapacity = cacheCapacity
            self.batchMaxFiles = batchMaxFiles
            self.batchByteBudget = batchByteBudget
            self.batchMaxFileBytes = batchMaxFileBytes
        }
    }

    public struct RefreshReport: Hashable, Sendable {
        public var parsed = 0
        public var upToDate = 0
        public var skippedLarge = 0
        public var deferred = 0
        public var missing = 0
        public var failed = 0
        public var unsupported = 0
        public var bytesParsed: Int64 = 0

        public init() {}
    }

    public let configuration: Configuration
    private let store: SessionStructureStore?
    private let codexState: CodexThreadStateReader?
    private var cache: [String: (fingerprint: SessionFileFingerprint, structure: SessionStructure)] = [:]
    private var recency: [String] = []
    private var inFlight: [String: Task<SessionStructure?, Never>] = [:]
    /// Background refolds of Claude main logs `outline` / `structure`
    /// answered from what was on hand (`scheduleClaudeRefoldIfNeeded`).
    private var scheduledRefolds: [String: Task<Void, Never>] = [:]

    public init(
        store: SessionStructureStore?,
        codexState: CodexThreadStateReader? = nil,
        configuration: Configuration = Configuration()
    ) {
        self.store = store
        self.codexState = codexState
        self.configuration = configuration
    }

    /// The app's instance: sidecar under `~/.vibebar`, Codex state database
    /// under `~/.codex`, both through `RealHomeDirectory`.
    public static func live(configuration: Configuration = Configuration()) -> SessionStructureService {
        SessionStructureService(
            store: SessionStructureStore(),
            codexState: CodexThreadStateReader(homeDirectory: RealHomeDirectory.path),
            configuration: configuration
        )
    }

    public static func supports(_ provider: SessionProvider) -> Bool {
        provider == .codex || provider == .claude
    }

    // MARK: - Reads

    /// Stats for one session — from the sidecar when its row is fresh.
    public func stats(for summary: SessionSummary) async -> SessionStats? {
        await outline(for: summary)?.stats
    }

    /// Outline-detail structure (turn boundaries, counts, usage, previews).
    public func outline(for summary: SessionSummary) async -> SessionStructure? {
        guard Self.supports(summary.provider),
              let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath)
        else { return nil }
        if let cached = cache[summary.sourcePath], cached.fingerprint == fingerprint {
            touch(summary.sourcePath)
            scheduleClaudeRefoldIfNeeded(summary, stats: cached.structure.stats, fingerprint: fingerprint)
            return cached.structure.outlineOnly
        }
        if let store, let record = await store.record(forPath: summary.sourcePath, fingerprint: fingerprint) {
            scheduleClaudeRefoldIfNeeded(summary, stats: record.stats, fingerprint: fingerprint)
            return record.structure
        }
        let detail: SessionStructure.Detail = fingerprint.size <= configuration.fullParseLimitBytes ? .full : .outline
        guard let parsed = await parse(summary, fingerprint: fingerprint, detail: detail) else { return nil }
        return parsed.detail == .full ? parsed.outlineOnly : parsed
    }

    /// The structure in the requested detail. The default, `.outline`, is
    /// answered from the sidecar whenever its row is fresh (stats + turn
    /// outline, no file read). `.full` parses — or reuses one of the last
    /// few full parses — and, for a file above the full-parse limit, returns
    /// the outline instead; ask for its turns one at a time with
    /// `turn(at:for:)`.
    public func structure(
        for summary: SessionSummary,
        detail: SessionStructure.Detail = .outline
    ) async -> SessionStructure? {
        guard detail == .full else { return await outline(for: summary) }
        guard Self.supports(summary.provider),
              let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath)
        else { return nil }
        if let cached = cache[summary.sourcePath], cached.fingerprint == fingerprint {
            touch(summary.sourcePath)
            scheduleClaudeRefoldIfNeeded(summary, stats: cached.structure.stats, fingerprint: fingerprint)
            return cached.structure
        }
        guard fingerprint.size <= configuration.fullParseLimitBytes else {
            return await outline(for: summary)
        }
        return await parse(summary, fingerprint: fingerprint, detail: .full)
    }

    // MARK: - Agent writes behind a fresh main log

    /// A Claude main log answered from the sidecar or memory — fresh by its
    /// own fingerprint — whose fold may be behind its agents: stopped at the
    /// byte budget, or (written within `ClaudeSubagentUsage.recentWindow`)
    /// agents that wrote since. The caller gets what is on hand right away,
    /// exactly as the list does (`listings(for:)`); the check — a folder
    /// listing — and any refold run in the background, so a detail view
    /// never waits on them. The refold lands in the sidecar row, and a full
    /// structure kept in memory takes the new stats (the fold changes the
    /// stats, never the main log's turns), so the next read has the newer
    /// totals. One pending check per path.
    private func scheduleClaudeRefoldIfNeeded(
        _ summary: SessionSummary, stats: SessionStats, fingerprint: SessionFileFingerprint
    ) {
        let path = summary.sourcePath
        guard summary.provider == .claude, scheduledRefolds[path] == nil,
              ClaudeSubagentFiles.directory(forParentLog: path) != nil,
              stats.isIncompleteSubagentFold || ClaudeSubagentUsage.isRecent(fingerprint, now: Date())
        else { return }
        scheduledRefolds[path] = Task { [weak self] in
            await self?.refoldIfNeeded(summary, stats: stats, fingerprint: fingerprint)
        }
    }

    private func refoldIfNeeded(_ summary: SessionSummary, stats: SessionStats, fingerprint: SessionFileFingerprint) async {
        let path = summary.sourcePath
        defer { scheduledRefolds[path] = nil }
        guard await !Self.claudeRowsNeedingRefold([(path, stats, fingerprint)]).isEmpty,
              fingerprint.size <= configuration.batchMaxFileBytes,
              await parse(summary, fingerprint: fingerprint, detail: .outline) != nil
        else { return }
    }

    /// Waits for every background refold `outline` / `structure` started.
    func waitForScheduledRefolds() async {
        while let task = scheduledRefolds.values.first {
            await task.value
        }
    }

    /// One turn in full detail. Small files answer from the full structure;
    /// large ones re-read only that turn's byte window.
    public func turn(at index: Int, for summary: SessionSummary) async -> SessionStructure.Turn? {
        guard let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath) else { return nil }
        if fingerprint.size <= configuration.fullParseLimitBytes {
            guard let structure = await structure(for: summary, detail: .full),
                  structure.turns.indices.contains(index)
            else { return nil }
            return structure.turns[index]
        }
        guard let outline = await outline(for: summary),
              outline.turns.indices.contains(index)
        else { return nil }
        let entry = outline.turns[index]
        let url = URL(fileURLWithPath: summary.sourcePath)
        let provider = summary.provider
        let window = SessionStructure.ByteRange(entry.byteOffset, max(entry.byteEnd, entry.byteOffset + 1))
        let parsed = await Task.detached(priority: .userInitiated) {
            Self.runParser(provider: provider, url: url, options: SessionStructureParseOptions(detail: .full, byteRange: window))
        }.value
        guard let parsed,
              var turn = parsed.turns.first(where: { $0.byteOffset == entry.byteOffset }) ?? parsed.turns.first
        else { return nil }
        // The window has no history before it; the outline's whole-file
        // reading of usage, model and status is the one to keep.
        turn.index = entry.index
        turn.usage = entry.usage
        turn.model = entry.model ?? turn.model
        turn.status = entry.status
        if turn.startedAt == nil { turn.startedAt = entry.startedAt }
        if turn.durationMs == nil { turn.durationMs = entry.durationMs }
        return turn
    }

    // MARK: - Background fill

    /// Bring sidecar rows up to date for `summaries`, most recently active
    /// first, within the configured file-count and byte budgets. Outline
    /// detail only — enough for every stat and the outline.
    public func refresh(summaries: [SessionSummary]) async -> RefreshReport {
        var report = RefreshReport()
        let ordered = summaries.sorted {
            ($0.lastActiveAt ?? .distantPast) > ($1.lastActiveAt ?? .distantPast)
        }
        for summary in ordered {
            if Task.isCancelled { break }
            guard Self.supports(summary.provider) else {
                report.unsupported += 1
                continue
            }
            guard let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath) else {
                report.missing += 1
                continue
            }
            if let store, let record = await store.record(forPath: summary.sourcePath, fingerprint: fingerprint) {
                let refold = summary.provider == .claude
                    ? await Self.claudeRowsNeedingRefold([(summary.sourcePath, record.stats, fingerprint)]).isEmpty == false
                    : false
                if !refold {
                    report.upToDate += 1
                    continue
                }
            }
            if fingerprint.size > configuration.batchMaxFileBytes {
                report.skippedLarge += 1
                continue
            }
            if report.parsed >= configuration.batchMaxFiles || report.bytesParsed >= configuration.batchByteBudget {
                report.deferred += 1
                continue
            }
            if await parse(summary, fingerprint: fingerprint, detail: .outline) != nil {
                report.parsed += 1
                report.bytesParsed += fingerprint.size
            } else {
                report.failed += 1
            }
        }
        return report
    }

    // MARK: - Workbench listing

    /// Stats and first prompt preview for each summary whose parse is on
    /// hand — a full structure in memory or a fresh sidecar row — keyed by
    /// source path. Never parses: a summary with nothing cached is simply
    /// absent, and `refresh(summaries:)` is how it gets something.
    public func listings(for summaries: [SessionSummary]) async -> [String: SessionStructureListing] {
        var out: [String: SessionStructureListing] = [:]
        var pending: [(path: String, fingerprint: SessionFileFingerprint)] = []
        for summary in summaries where Self.supports(summary.provider) {
            guard let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath) else { continue }
            // A full parse kept in memory is not refolded by `refresh`
            // (which writes the sidecar row), so an incomplete one defers
            // to that row.
            if let cached = cache[summary.sourcePath], cached.fingerprint == fingerprint,
               !cached.structure.stats.isIncompleteSubagentFold {
                out[summary.sourcePath] = SessionStructureListing(structure: cached.structure)
                continue
            }
            pending.append((summary.sourcePath, fingerprint))
        }
        if let store, !pending.isEmpty {
            out.merge(await store.listings(for: pending)) { current, _ in current }
        }
        // A Claude row whose agents moved on since its fold still answers
        // with the totals last folded — the page shows them and then the
        // newer ones — marked `needsRefresh`, so the list asks `refresh` for
        // it, which folds it again. Dropping it instead would throw away a
        // fresh total whenever one agent wrote between the fold's snapshot
        // and this check, which in an active session is every time. A fold
        // that stopped at its budget is kept the same way (a lower bound,
        // `SessionStructureListing.isIncomplete`).
        let claude = summaries.compactMap { summary -> (String, SessionStats, SessionFileFingerprint)? in
            guard summary.provider == .claude, let listing = out[summary.sourcePath],
                  !listing.stats.isIncompleteSubagentFold,
                  let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath)
            else { return nil }
            return (summary.sourcePath, listing.stats, fingerprint)
        }
        for path in await Self.claudeRowsNeedingRefold(claude) {
            // A full structure kept in memory stays: the refold that
            // `refresh` runs hands it the new stats (`parse`), so the open
            // conversation is not parsed again for it.
            out[path]?.needsRefresh = true
        }
        return out
    }

    /// The paths among `rows` (Claude main logs, each with the stats of a row
    /// fresh by its own fingerprint) whose agent files have to be folded
    /// again (`ClaudeSubagentUsage.needsRefold`). Only a row written within
    /// `ClaudeSubagentUsage.recentWindow` costs a look at its folder, and
    /// that runs off this actor.
    nonisolated static func claudeRowsNeedingRefold(
        _ rows: [(path: String, stats: SessionStats, fingerprint: SessionFileFingerprint)],
        now: Date = Date()
    ) async -> Set<String> {
        var out = Set(rows.filter { $0.stats.isIncompleteSubagentFold }.map(\.path))
        let recent = rows.filter {
            !$0.stats.isIncompleteSubagentFold && ClaudeSubagentUsage.isRecent($0.fingerprint, now: now)
        }
        guard !recent.isEmpty else { return out }
        let stale = await Task.detached(priority: .utility) { () -> [String] in
            recent.filter {
                ClaudeSubagentUsage.needsRefold(stats: $0.stats, parentLog: $0.path, fingerprint: $0.fingerprint, now: now)
            }.map(\.path)
        }.value
        out.formUnion(stale)
        return out
    }

    /// Threads that are not a conversation of their own, per harness, from
    /// what the sidecar has parsed so far — a floor, not a census.
    public func threadKindCounts() async -> [Harness: [SessionStructureKind: Int]] {
        guard let store else { return [:] }
        var out: [Harness: [SessionStructureKind: Int]] = [:]
        for row in await store.threadKindCounts() {
            let harness = row.provider == .codex
                ? CodexOriginator.harness(originator: row.originator)
                : row.provider.defaultHarness
            out[harness, default: [:]][row.kind, default: 0] += row.count
        }
        return out
    }

    /// How many of each harness's listed sessions are threads of another
    /// one, counting only rows the session index lists (`visiblePaths`, by
    /// harness): a sidecar row for a log that is gone, or that the list
    /// hides, is not part of any count the page shows. Sessions not parsed
    /// yet are not known to be threads, so this is exact for what has been
    /// read and grows as the list's stats fill in.
    ///
    /// `kitThreadPaths` are rows the session kit marks as children
    /// (`parentSessionID`: DeepSeek Harness, OpenCode, Mistral Vibe). The
    /// structure sidecar never parses those, but the list nests them all the
    /// same, so they are threads here too — otherwise the column's total
    /// would not match the roots the list shows.
    public func threadCounts(
        visiblePaths: [Harness: Set<String>],
        kitThreadPaths: [Harness: Set<String>] = [:]
    ) async -> [Harness: Int] {
        let threads = await store?.threadPaths() ?? [:]
        guard !threads.isEmpty || kitThreadPaths.values.contains(where: { !$0.isEmpty }) else { return [:] }
        var out: [Harness: Int] = [:]
        for (harness, paths) in visiblePaths {
            var count = threads.isEmpty ? 0 : paths.count < threads.count
                ? paths.count(where: { threads[$0] != nil })
                : threads.keys.count(where: { paths.contains($0) })
            if let kit = kitThreadPaths[harness] {
                count += kit.count(where: { paths.contains($0) && threads[$0] == nil })
            }
            if count > 0 { out[harness] = count }
        }
        return out
    }

    /// Guardian verdicts from a session's Auto Review rollouts, keyed by the
    /// parent turn id each review names (`Turn.reviewedTurnID`).
    ///
    /// Each review is parsed in full detail — the verdict lives in a step —
    /// but neither cached nor stored: they are small, they are many, and
    /// keeping them would push the conversation being read out of the
    /// in-memory cache. Files over `maxFileBytes` are skipped.
    public func reviewVerdicts(
        for reviews: [SessionSummary],
        maxFileBytes: Int64 = 16 * 1024 * 1024
    ) async -> [String: [SessionStructure.GuardianVerdict]] {
        let files = reviews.filter { $0.provider == .codex }.map(\.sourcePath)
        guard !files.isEmpty else { return [:] }
        let handle = Task.detached(priority: .utility) { () -> [String: [SessionStructure.GuardianVerdict]] in
            var out: [String: [SessionStructure.GuardianVerdict]] = [:]
            for path in files {
                if Task.isCancelled { break }
                guard let fingerprint = SessionFileFingerprint.of(path: path),
                      fingerprint.size <= maxFileBytes,
                      let parsed = Self.runParser(
                          provider: .codex,
                          url: URL(fileURLWithPath: path),
                          options: SessionStructureParseOptions(detail: .full)
                      )
                else { continue }
                for turn in parsed.turns {
                    guard let target = turn.reviewedTurnID else { continue }
                    for step in turn.steps where step.kind == .guardianVerdict {
                        if let verdict = step.verdict { out[target, default: []].append(verdict) }
                    }
                }
            }
            return out
        }
        return await withTaskCancellationHandler {
            await handle.value
        } onCancel: {
            handle.cancel()
        }
    }

    // MARK: - Parsing

    private func parse(
        _ summary: SessionSummary,
        fingerprint: SessionFileFingerprint,
        detail: SessionStructure.Detail
    ) async -> SessionStructure? {
        let key = "\(detail.rawValue)|\(summary.sourcePath)"
        if let running = inFlight[key] { return await running.value }
        let url = URL(fileURLWithPath: summary.sourcePath)
        let provider = summary.provider
        let codexState = self.codexState
        let store = self.store
        let task = Task.detached(priority: .utility) { () -> SessionStructure? in
            let options = SessionStructureParseOptions(detail: detail)
            if provider == .claude {
                guard var parsed = ClaudeSessionStructureParser.parseWithFoldExclusions(
                    fileURL: url, options: options, isCancelled: { Task.isCancelled }
                ) else { return nil }
                await Self.foldClaudeSubagentUsage(
                    into: &parsed.structure, parentLog: url.path, store: store,
                    excludingUsageKeys: parsed.foldExclusions
                )
                return parsed.structure
            }
            guard var structure = Self.runParser(provider: provider, url: url, options: options) else { return nil }
            if provider == .codex, let codexState {
                Self.applyCodexState(codexState, to: &structure, sessionID: structure.sessionID ?? summary.sessionID)
            }
            return structure
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        guard let result else { return nil }
        // The file may have moved on while it was read; key the cache by
        // what was current when the read began, so a newer write is a miss.
        if let store, !result.diagnostics.incomplete {
            await store.upsert(SessionStructureRecord(structure: result, fingerprint: fingerprint))
        }
        if result.detail == .full {
            remember(summary.sourcePath, fingerprint: fingerprint, structure: result)
        } else if provider == .claude, let cached = cache[summary.sourcePath], cached.fingerprint == fingerprint {
            // An outline refold of a main log whose full structure is kept
            // in memory: the fold moves the stats only (agent usage), never
            // the main log's turns, so the kept structure takes them.
            var structure = cached.structure
            structure.stats = result.stats
            cache[summary.sourcePath] = (fingerprint, structure)
        }
        return result
    }

    /// Fold a Claude main log's agent transcripts and model calls into its
    /// stats (`ClaudeSubagentUsage`). Each transcript's own sidecar row is
    /// used when fresh — looked up for all of them in one batch query that
    /// reads stats only — and written when it was parsed here, so the rows
    /// the list shows for those agents share the work.
    ///
    /// At most `parseByteBudget` bytes — transcripts without a fresh row,
    /// then the model-calls record — are parsed; past it the rest wait for
    /// a later refresh and the stats are marked a lower bound (`hasUnpricedUsage`, and
    /// `subagentFoldSignature` set to `incompleteSignature`, which keeps the
    /// parent row stale). Otherwise the stats record the agent files'
    /// signature, which `ClaudeSubagentUsage.needsRefold` compares against
    /// while the session is recent, so agents that keep writing while the
    /// main log is idle are folded in without waiting for its next write.
    ///
    /// A transcript that cannot be read — it has a fingerprint but the
    /// parser returns nothing, or it stops short — leaves the fold a lower
    /// bound with `incompleteSignature`, so a later check reads it again
    /// once it can (restoring access moves neither its size nor its mtime).
    /// So does an agent folder that exists but cannot be listed.
    ///
    /// `excludingUsageKeys` are responses the main log counted already
    /// (`ClaudeSessionStructureParser.parseWithFoldExclusions`): non-empty
    /// only for a log that carries inline sidechains, which older Claude
    /// Code also wrote to agent files. Each transcript is then parsed
    /// without those responses, so the total keeps one copy as the cost
    /// scanner does: its own row (which counts them) is neither used nor
    /// written, and the byte budget does not apply — a pass that stopped at
    /// it would start over on the next, never converging. Such logs are no
    /// longer written, so this whole read happens once per main-log write.
    nonisolated static func foldClaudeSubagentUsage(
        into structure: inout SessionStructure,
        parentLog path: String,
        store: SessionStructureStore?,
        parseByteBudget: Int64 = ClaudeSubagentUsage.foldParseByteBudget,
        excludingUsageKeys exclusions: Set<String> = []
    ) async {
        // Fingerprints first: a file that grows while it is read is newer
        // than the signature recorded, so the next check folds it again.
        guard let files = ClaudeSubagentUsage.snapshot(parentLog: path) else { return }
        // Cut short (cancelled), the row must not read as complete.
        structure.stats.subagentFoldSignature = ClaudeSubagentUsage.incompleteSignature
        structure.stats.subagentFoldTruncated = files.truncated ? true : nil
        guard !files.transcripts.isEmpty || files.modelCalls != nil else {
            if files.complete {
                structure.stats.subagentFoldSignature = files.signature
            } else {
                // A folder that is there but cannot be listed is not an
                // empty one: a lower bound, retried until it can be read.
                structure.stats.hasUnpricedUsage = true
            }
            return
        }
        let excluding = !exclusions.isEmpty
        let fresh = excluding
            ? [:]
            : await store?.listings(for: files.transcripts.map { ($0.url.path, $0.fingerprint) }) ?? [:]
        var childOptions = SessionStructureParseOptions(detail: .outline)
        childOptions.excludedUsageKeys = exclusions
        var parts: [ClaudeSubagentUsage.Part] = []
        var parsedBytes: Int64 = 0
        var stoppedAtBudget = false
        // A folder that could not be listed hides files: retried, as an
        // unreadable transcript is.
        var unreadable = !files.complete
        for (url, fingerprint) in files.transcripts {
            if Task.isCancelled { return }
            if let listing = fresh[url.path] {
                parts.append(ClaudeSubagentUsage.part(listing.stats))
                continue
            }
            if !excluding, parsedBytes >= parseByteBudget {
                stoppedAtBudget = true
                continue
            }
            parsedBytes += fingerprint.size
            guard let child = runParser(provider: .claude, url: url, options: childOptions) else {
                unreadable = true
                continue
            }
            if child.diagnostics.incomplete {
                unreadable = true
            } else if let store, !excluding {
                await store.upsert(SessionStructureRecord(structure: child, fingerprint: fingerprint))
            }
            parts.append(ClaudeSubagentUsage.part(child.stats))
        }
        // The model-calls record has no row of its own and is read whole on
        // every fold, so it spends the same budget: when it would take this
        // fold past it, it waits for the next one (which, with every
        // transcript then on a row, reads it first and so always gets to).
        if let calls = files.modelCalls {
            if !excluding, parsedBytes > 0, parsedBytes + calls.fingerprint.size > parseByteBudget {
                stoppedAtBudget = true
            } else {
                parsedBytes += calls.fingerprint.size
                let read = ClaudeSubagentUsage.modelCallsPart(calls.url)
                if let part = read.part { parts.append(part) }
                if !read.didRead { unreadable = true }
            }
        }
        if Task.isCancelled { return }
        ClaudeSubagentUsage.fold(parts, into: &structure.stats)
        if stoppedAtBudget || unreadable {
            structure.stats.hasUnpricedUsage = true
        } else {
            structure.stats.subagentFoldSignature = files.signature
            // More transcripts than the fold reads: a lower bound that no
            // later pass completes, so it is marked (`subagentFoldTruncated`,
            // set above) but not retried. The signature counts every
            // transcript, so one added past the cut is noticed.
            if files.truncated { structure.stats.hasUnpricedUsage = true }
        }
    }

    nonisolated static func runParser(
        provider: SessionProvider,
        url: URL,
        options: SessionStructureParseOptions
    ) -> SessionStructure? {
        switch provider {
        case .codex:
            return CodexSessionStructureParser.parse(fileURL: url, options: options, isCancelled: { Task.isCancelled })
        case .claude:
            return ClaudeSessionStructureParser.parse(fileURL: url, options: options, isCancelled: { Task.isCancelled })
        default:
            return nil
        }
    }

    /// Fill what a rollout could not say from Codex's thread table: the
    /// token total when no counter was written, and branch / model when the
    /// rollout predates those fields.
    nonisolated static func applyCodexState(
        _ reader: CodexThreadStateReader,
        to structure: inout SessionStructure,
        sessionID: String?
    ) {
        let needsTokens = structure.stats.usageSource == .none
        let needsBranch = structure.stats.gitBranch == nil
        let needsModel = structure.stats.models.isEmpty
        guard needsTokens || needsBranch || needsModel, let sessionID,
              let state = reader.thread(id: sessionID)
        else { return }
        if needsTokens, state.tokensUsed > 0 {
            if structure.stats.forkStartOrdinal != nil {
                // `tokens_used` has the rollout counter's basis, which for a
                // session cut at its inherited-history ordinal includes the
                // copied parent history. Keep it as that, not as the total.
                structure.stats.cumulativeTokensIncludingInherited = state.tokensUsed
                structure.stats.totalTokens = 0
                structure.stats.usageSource = .unavailable
            } else {
                structure.stats.totalTokens = state.tokensUsed
                structure.stats.usageSource = .codexStateDatabase
            }
        }
        if needsBranch { structure.stats.gitBranch = state.gitBranch }
        if needsModel, let model = state.model { structure.stats.models = [model] }
    }

    // MARK: - LRU

    private func remember(_ path: String, fingerprint: SessionFileFingerprint, structure: SessionStructure) {
        cache[path] = (fingerprint, structure)
        touch(path)
        while recency.count > max(0, configuration.cacheCapacity), let evicted = recency.first {
            recency.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private func touch(_ path: String) {
        if let index = recency.firstIndex(of: path) { recency.remove(at: index) }
        recency.append(path)
    }

    /// Paths currently held in full detail, least recent first (tests).
    public var cachedPaths: [String] { recency }
}
