import Foundation

// MARK: - Sources

/// Where the dashboard's session list comes from: the kit's session index in
/// the app, a fixed list in tests.
public protocol UsageDashboardSessionSource: Sendable {
    /// Listed sessions (Auto Review children excluded) whose last activity
    /// is at or after `since`, most recent first.
    func sessions(activeSince since: Date) async -> [SessionSummary]
    /// Every listed session in the index; `0` means it has never been built.
    func totalSessionCount() async -> Int
}

/// Structure stats for the sessions the sidecar holds, and the budgeted
/// background parse that fills it.
public protocol UsageDashboardStructureSource: Sendable {
    /// Stats whose row matches the file's current fingerprint, by path.
    func freshStats(for summaries: [SessionSummary]) async -> [String: SessionStats]
    /// Parse what is missing, within the service's own budget. Returns how
    /// many files were parsed.
    func fill(_ summaries: [SessionSummary]) async -> Int
    /// Files above this are never parsed in the background.
    var maxFileBytes: Int64 { get }
}

/// The kit's session index, read through `SessionVisibleRows` so Auto
/// Reviews stay folded exactly as the Sessions page folds them.
public struct SessionIndexDashboardSource: UsageDashboardSessionSource {
    private let reader: SessionReviewIndex
    /// Upper bound on one read, so "All" on a Mac with a decade of rollouts
    /// cannot allocate an unbounded list.
    public var limit: Int

    public init(reader: SessionReviewIndex, limit: Int = 20_000) {
        self.reader = reader
        self.limit = limit
    }

    public func sessions(activeSince since: Date) async -> [SessionSummary] {
        var out: [SessionSummary] = []
        var offset = 0
        while out.count < limit {
            guard let page = try? await SessionVisibleRows.page(reader: reader, since: since, order: .recentFirst, offset: offset, limit: 500
            ) else { break }
            out.append(contentsOf: page.summaries)
            offset += page.summaries.count
            if page.summaries.isEmpty || offset >= page.totalCount { break }
        }
        return out
    }

    public func totalSessionCount() async -> Int {
        (try? await SessionVisibleRows.page(reader: reader, offset: 0, limit: 1))?.totalCount ?? 0
    }
}

/// `SessionStructureStore` for reads, `SessionStructureService` for fills.
public struct SessionStructureDashboardSource: UsageDashboardStructureSource {
    public let store: SessionStructureStore
    public let service: SessionStructureService

    public init(store: SessionStructureStore, service: SessionStructureService) {
        self.store = store
        self.service = service
    }

    /// The app's instance: both on the live sidecar, Codex state through
    /// `RealHomeDirectory`.
    public static func live() -> SessionStructureDashboardSource {
        let store = SessionStructureStore()
        return SessionStructureDashboardSource(
            store: store,
            service: SessionStructureService(
                store: store,
                codexState: CodexThreadStateReader(homeDirectory: RealHomeDirectory.path)
            )
        )
    }

    public var maxFileBytes: Int64 { service.configuration.batchMaxFileBytes }

    public func freshStats(for summaries: [SessionSummary]) async -> [String: SessionStats] {
        let eligible = summaries.filter { SessionStructureService.supports($0.provider) }
        guard !eligible.isEmpty else { return [:] }
        let rows = await store.statsRows(forPaths: eligible.map(\.sourcePath))
        var out: [String: SessionStats] = [:]
        for summary in eligible {
            guard let row = rows[summary.sourcePath],
                  let fingerprint = SessionFileFingerprint.of(path: summary.sourcePath),
                  row.fingerprint == fingerprint
            else { continue }
            out[summary.sourcePath] = row.stats
        }
        return out
    }

    public func fill(_ summaries: [SessionSummary]) async -> Int {
        await service.refresh(summaries: summaries).parsed
    }
}

// MARK: - Aggregator

/// Builds `UsageDashboardSnapshot`s for the Workbench Usage page and keeps
/// the session-level caches behind them filling in the background.
///
/// An actor: every query, file stat and merge runs on its executor, and the
/// page receives one finished value per query. Ledger reads are memoized on
/// the ledger's `contentRevision()`, so switching back to a range already
/// seen costs a dictionary lookup plus the session merge.
public actor UsageDashboardAggregator {
    public struct Configuration: Sendable, Hashable {
        /// The most recent sessions in a range the background fill will
        /// parse and scan; older ones show index metadata only.
        public var enrichmentSessionLimit: Int
        public var activityBudget: SessionActivityStore.FillBudget
        /// How long a session list read from the index is reused.
        public var sessionListLifetime: TimeInterval

        public init(
            enrichmentSessionLimit: Int = 400,
            activityBudget: SessionActivityStore.FillBudget = SessionActivityStore.FillBudget(),
            sessionListLifetime: TimeInterval = 60
        ) {
            self.enrichmentSessionLimit = enrichmentSessionLimit
            self.activityBudget = activityBudget
            self.sessionListLifetime = sessionListLifetime
        }
    }

    public struct EnrichmentReport: Sendable, Hashable {
        /// Something new landed in a cache; a fresh snapshot will differ.
        public var changed: Bool
        /// Work left for another pass.
        public var hasMore: Bool
    }

    public let configuration: Configuration
    private let ledger: UsageEventLedger?
    private let sessionSource: UsageDashboardSessionSource?
    private let structures: UsageDashboardStructureSource?
    private let activity: SessionActivityStore?
    private let calendar: Calendar

    #if DEBUG
    var cachedReadCounts: [Int] { [factsCache.count, yearCache.count] }
    #endif
    private var factsCache: [FactsKey: UsageLedgerDashboardFacts] = [:]
    private var factsOrder: [FactsKey] = []
    private var sessionTotals: (revision: UInt64, rows: [UsageLedgerDashboardFacts.SessionRow])?
    private var sessionIDCache: [FactsKey: Set<String>] = [:]
    /// Raw ledger project values by folded project, per unfiltered range.
    private var projectVariantCache: [FactsKey: [String: [String: Int64]]] = [:]
    private var cacheRevision: UInt64?
    private var sessionList: (since: Date, readAt: Date, rows: [SessionSummary])?
    private var breakdownCache: [BreakdownKey: UsageTrendBreakdown] = [:]
    private var yearCache: [FactsKey: UsageYearHeatmap] = [:]

    fileprivate struct BreakdownKey: Hashable {
        var facts: FactsKey
        var dimension: UsageTrendDimension
        var metric: UsageMetric
        var bucket: UsageDashboardSnapshot.Trend.Bucket
    }

    fileprivate struct FactsKey: Hashable {
        var start: Date
        var end: Date
        var harnesses: [Harness]?
        var model: String?
        var project: String?
        var devices: UsageDeviceSelection
    }

    public init(
        ledger: UsageEventLedger?,
        sessions: UsageDashboardSessionSource?,
        structures: UsageDashboardStructureSource?,
        activity: SessionActivityStore?,
        calendar: Calendar = UsageDashboardCalendar.local,
        configuration: Configuration = Configuration()
    ) {
        self.ledger = ledger
        self.sessionSource = sessions
        self.structures = structures
        self.activity = activity
        self.calendar = calendar
        self.configuration = configuration
    }

    // MARK: Range

    /// The interval a preset covers now; `all` starts at the ledger's first
    /// retained fact.
    public func interval(
        for range: UsageDashboardRange,
        harnesses: [Harness]?,
        custom: UsageCustomRange? = nil,
        devices: UsageDeviceSelection = .all,
        now: Date = Date()
    ) async -> DateInterval {
        var earliest: Date?
        if range == .all, let ledger {
            earliest = try? await ledger.earliestUsageDate(harnesses: harnesses, devices: devices)
        }
        return range.interval(now: now, earliest: earliest, custom: custom, calendar: calendar)
    }

    // MARK: Snapshot

    public func snapshot(_ query: UsageDashboardQuery, now: Date = Date()) async -> UsageDashboardSnapshot {
        if let harnesses = query.harnesses, harnesses.isEmpty {
            return .empty(query: query, now: now)
        }
        var inputs = UsageDashboardInputs(query: query, now: now, calendar: calendar)
        var selectionUpdating = false
        var ledgerRevision: UInt64?
        if let ledger {
            let revision = await ledger.contentRevision()
            ledgerRevision = revision
            if cacheRevision != revision {
                cacheRevision = revision
                factsCache.removeAll()
                factsOrder.removeAll()
                sessionIDCache.removeAll()
                projectVariantCache.removeAll()
                breakdownCache.removeAll()
                yearCache.removeAll()
            }
            let key = FactsKey(query)
            selectionUpdating = await ledger.selectionUpdating(query.devices)
            do {
                inputs.ledger = try await facts(for: query, ledger: ledger)
            } catch {
                // When this Mac's own ledger fails, the cards read from the
                // session index still stand.
                if let failure = error as? UsageEventLedger.AdoptedReadFailure {
                    var unavailable = UsageDashboardSnapshot.empty(query: query, now: now)
                    switch (failure.cause as? SyncProtocolError)?.code {
                    case "usage_waiting_for_republication": unavailable.readIssue = .waitingForRepublication
                    case "usage_custom_history_expired": unavailable.readIssue = .expired
                    case "usage_history_unrecoverable": unavailable.readIssue = .unrecoverable
                    default: unavailable.readIssue = .unavailable
                    }
                    return unavailable
                }
            }
            inputs.ledgerSessions = await sessionTotals(ledger: ledger, revision: revision)
            if query.model != nil {
                inputs.ledgerSessionIDsInQuery = await sessionIDs(for: query, key: key, ledger: ledger)
            }
            inputs.availableModels = (try? await ledger.availableModels(harnesses: query.harnesses, devices: query.devices)) ?? []
            inputs.projectOptions = await projectVariants(for: query, ledger: ledger)
                .mapValues { $0.values.reduce(0, +) }
        }
        let sessions = await sessionsInRange(query.interval, now: now)
        inputs.sessions = sessions
        let inQuery = sessions.filter { query.includes($0.effectiveHarness) }
        if let structures {
            inputs.structures = await structures.freshStats(for: inQuery)
        }
        if let activity {
            inputs.activity = await activity.tallies(for: inQuery)
        }
        inputs.unreachablePaths = unreachable(
            inQuery, query: query, structureStats: inputs.structures, tallies: inputs.activity
        )
        var snapshot = UsageDashboardBuilder.build(inputs)
        snapshot.selectionUpdating = selectionUpdating
        snapshot.ledgerRevision = ledgerRevision
        return snapshot
    }

    /// Read the ledger facts for `queries` ahead of time, so switching to one
    /// of them later is a cache hit. Cheap to call again: a cached key is
    /// skipped.
    public func warm(_ queries: [UsageDashboardQuery]) async {
        guard let ledger else { return }
        let revision = await ledger.contentRevision()
        guard revision == cacheRevision else { return }
        for query in queries {
            if Task.isCancelled { return }
            _ = try? await facts(for: query, ledger: ledger)
        }
    }

    /// Drop the cached session list so the next snapshot re-reads the index.
    public func invalidateSessions() {
        sessionList = nil
    }

    // MARK: Background fill

    /// One budgeted pass over the sessions the query shows: structure rows
    /// first (they carry the session's tokens and cost), then activity scans.
    public func enrich(_ query: UsageDashboardQuery, now: Date = Date()) async -> EnrichmentReport {
        if let harnesses = query.harnesses, harnesses.isEmpty {
            return EnrichmentReport(changed: false, hasMore: false)
        }
        let candidates = enrichmentCandidates(await sessionsInRange(query.interval, now: now), query: query)
        guard !candidates.isEmpty else { return EnrichmentReport(changed: false, hasMore: false) }
        var changed = false
        var hasMore = false
        if let structures {
            let reachable = candidates.filter {
                SessionStructureService.supports($0.provider) && $0.sizeBytes <= structures.maxFileBytes
            }
            let fresh = await structures.freshStats(for: reachable)
            let missing = reachable.filter { fresh[$0.sourcePath] == nil }
            if !missing.isEmpty {
                let parsed = await structures.fill(missing)
                changed = changed || parsed > 0
                hasMore = hasMore || (parsed > 0 && parsed < missing.count)
            }
        }
        if Task.isCancelled { return EnrichmentReport(changed: changed, hasMore: false) }
        if let activity {
            let report = await activity.fill(candidates, budget: configuration.activityBudget)
            changed = changed || report.scanned > 0
            hasMore = hasMore || report.deferred > 0
        }
        return EnrichmentReport(changed: changed, hasMore: hasMore)
    }

    // MARK: Pieces

    /// The query's sessions the background fill can work on, most recently
    /// active first — the order both the fill and `unreachable` rank by.
    private func enrichmentOrder(_ sessions: [SessionSummary], query: UsageDashboardQuery) -> [SessionSummary] {
        sessions
            .filter { summary in
                query.includes(summary.effectiveHarness)
                    && (SessionStructureService.supports(summary.provider) || SessionActivityScanner.supports(summary.provider))
                    && (query.project.map { UsageProjectIdentity.normalizedPath(summary.projectDir) == Self.projectKey($0) } ?? true)
            }
            .sorted { ($0.lastActiveAt ?? .distantPast) > ($1.lastActiveAt ?? .distantPast) }
    }

    private func enrichmentCandidates(_ sessions: [SessionSummary], query: UsageDashboardQuery) -> [SessionSummary] {
        Array(enrichmentOrder(sessions, query: query).prefix(configuration.enrichmentSessionLimit))
    }

    /// Sessions still missing a reading the fill will never produce: past
    /// the count cap, or larger than the cap of the source that is missing —
    /// the structure parse stops at `structures.maxFileBytes` (512 MiB), the
    /// activity scan at `activityBudget.maxFileBytes` (1 GiB). The size is
    /// the file's own when it can be read, so an index row written before
    /// the file grew does not hide it.
    private func unreachable(
        _ sessions: [SessionSummary],
        query: UsageDashboardQuery,
        structureStats: [String: SessionStats],
        tallies: [String: SessionActivityTally]
    ) -> Set<String> {
        var out: Set<String> = []
        for (index, summary) in enrichmentOrder(sessions, query: query).enumerated() {
            let path = summary.sourcePath
            let needsStructure = structures != nil
                && SessionStructureService.supports(summary.provider) && structureStats[path] == nil
            let needsActivity = activity != nil
                && SessionActivityScanner.supports(summary.provider) && tallies[path] == nil
            guard needsStructure || needsActivity else { continue }
            if index >= configuration.enrichmentSessionLimit {
                out.insert(path)
                continue
            }
            let size = max(summary.sizeBytes, SessionFileFingerprint.of(path: path)?.size ?? 0)
            if needsStructure, let structures, size > structures.maxFileBytes { out.insert(path) }
            if needsActivity, size > configuration.activityBudget.maxFileBytes { out.insert(path) }
        }
        return out
    }

    private func sessionsInRange(_ interval: DateInterval, now: Date) async -> [SessionSummary] {
        guard let sessionSource else { return [] }
        if let cached = sessionList,
           cached.since <= interval.start,
           now.timeIntervalSince(cached.readAt) < configuration.sessionListLifetime {
            return cached.rows.filter { ($0.lastActiveAt ?? $0.createdAt ?? .distantFuture) >= interval.start }
        }
        let rows = await sessionSource.sessions(activeSince: interval.start)
        sessionList = (interval.start, now, rows)
        return rows
    }

    /// Facts for the query's range, model and project, every harness in —
    /// the builder applies the chips — so a chip toggle is a cache hit.
    private func facts(for query: UsageDashboardQuery, ledger: UsageEventLedger) async throws -> UsageLedgerDashboardFacts {
        var allHarnesses = query
        allHarnesses.harnesses = nil
        let key = FactsKey(allHarnesses)
        if let cached = factsCache[key] { return cached }
        let revision = cacheRevision
        let projects = await rawProjects(for: query, ledger: ledger)
        let updating = await ledger.selectionUpdating(query.devices)
        let facts = try await ledger.dashboardRead(query.ledgerFilterAllHarnesses, projects: projects)
        // The ledger moved on while this was read: good for this answer, stale
        // for the next.
        guard !updating, revision == cacheRevision else { return facts }
        factsCache[key] = facts
        factsOrder.append(key)
        // Room for the visible range, the warmed presets, a trend split's
        // per-key reads and the year view.
        while factsOrder.count > 24 {
            factsCache.removeValue(forKey: factsOrder.removeFirst())
        }
        return facts
    }

    private func sessionTotals(ledger: UsageEventLedger, revision: UInt64) async -> [UsageLedgerDashboardFacts.SessionRow] {
        if let sessionTotals, sessionTotals.revision == revision { return sessionTotals.rows }
        let rows = (try? await ledger.dashboardSessionTotals()) ?? []
        sessionTotals = (revision, rows)
        return rows
    }

    private func sessionIDs(for query: UsageDashboardQuery, key: FactsKey, ledger: UsageEventLedger) async -> Set<String> {
        if let cached = sessionIDCache[key] { return cached }
        let revision = cacheRevision
        let projects = await rawProjects(for: query, ledger: ledger)
        let ids = (try? await ledger.dashboardSessionIDs(query.ledgerFilter, projects: projects)) ?? []
        if revision == cacheRevision { sessionIDCache[key] = ids }
        return ids
    }

    /// The one spelling a project is filtered and ranked by: the ledger's
    /// raw value folded through `UsageProjectIdentity.normalizedPath`, the
    /// same function a session's directory goes through. Codex and Claude
    /// rows arrive folded already; Devin's and Mistral Vibe's do not, so a
    /// trailing slash, a `..` or an agent worktree would otherwise be a
    /// project of its own that no session row could match.
    public static func projectKey(_ raw: String) -> String {
        UsageProjectIdentity.normalizedPath(raw) ?? raw
    }

    /// Every raw ledger value the query's project folds from, for the SQL
    /// `IN`, or `nil` without a project filter.
    public func ledgerProjects(for query: UsageDashboardQuery) async -> [String]? {
        guard let ledger else { return query.project.map { [$0] } }
        return await rawProjects(for: query, ledger: ledger)
    }

    private func rawProjects(for query: UsageDashboardQuery, ledger: UsageEventLedger) async -> [String]? {
        guard let project = query.project else { return nil }
        let key = Self.projectKey(project)
        var raws = Set(await projectVariants(for: query, ledger: ledger)[key]?.keys.map { $0 } ?? [])
        raws.insert(project)
        raws.insert(key)
        return raws.sorted()
    }

    /// Raw project values with their tokens, grouped by folded project, for
    /// the range with no project and no harness filter.
    private func projectVariants(for query: UsageDashboardQuery, ledger: UsageEventLedger) async -> [String: [String: Int64]] {
        var unfiltered = query
        unfiltered.project = nil
        unfiltered.harnesses = nil
        let key = FactsKey(unfiltered)
        if let cached = projectVariantCache[key] { return cached }
        let revision = cacheRevision
        let rows: [(String, Int64)]
        if let facts = factsCache[key] {
            rows = facts.projects.map { ($0.key, $0.tokens) }
        } else {
            rows = ((try? await ledger.projectStats(unfiltered.ledgerFilterAllHarnesses)) ?? []).map { ($0.path, $0.totalTokens) }
        }
        var variants: [String: [String: Int64]] = [:]
        for (raw, tokens) in rows {
            variants[Self.projectKey(raw), default: [:]][raw, default: 0] += tokens
        }
        if revision == cacheRevision { projectVariantCache[key] = variants }
        return variants
    }
}

private extension UsageDashboardAggregator.FactsKey {
    init(_ query: UsageDashboardQuery) {
        self.init(
            start: query.interval.start,
            // A preset that follows now moves its end every second; key the
            // cache to the minute so a re-render reuses the read.
            end: Date(timeIntervalSince1970: (query.interval.end.timeIntervalSince1970 / 60).rounded(.down) * 60),
            harnesses: query.harnesses,
            model: query.model,
            project: query.project,
            devices: query.devices
        )
    }
}

// MARK: - On-demand reads

extension UsageDashboardAggregator {
    /// Drop every memo when the ledger moved since the last read.
    private func syncRevision(_ ledger: UsageEventLedger) async {
        let revision = await ledger.contentRevision()
        guard cacheRevision != revision else { return }
        cacheRevision = revision
        factsCache.removeAll()
        factsOrder.removeAll()
        sessionIDCache.removeAll()
        projectVariantCache.removeAll()
        breakdownCache.removeAll()
        yearCache.removeAll()
    }

    /// The trend's bars split by model or project: the heaviest keys by
    /// `metric` each read as their own filtered facts, the rest one
    /// remainder. A harness split needs no read and returns `nil`, as does a
    /// page without a ledger.
    public func trendBreakdown(
        _ query: UsageDashboardQuery,
        trend: UsageDashboardSnapshot.Trend,
        dimension: UsageTrendDimension,
        metric: UsageMetric
    ) async -> UsageTrendBreakdown? {
        guard dimension != .harness, let ledger else { return nil }
        if let harnesses = query.harnesses, harnesses.isEmpty { return nil }
        await syncRevision(ledger)
        let revision = cacheRevision
        let cacheKey = BreakdownKey(facts: FactsKey(query), dimension: dimension, metric: metric, bucket: trend.bucket)
        if let cached = breakdownCache[cacheKey], cached.starts == trend.points.map(\.start) { return cached }
        guard let base = try? await facts(for: query, ledger: ledger) else { return nil }
        var totals: [String: Double] = [:]
        switch dimension {
        case .model:
            for row in base.models where query.includes(row.harness) {
                totals[row.key, default: 0] += Self.amount(tokens: row.tokens, cost: row.costMicros, requests: row.requests, metric)
            }
        case .project:
            for row in base.projects where query.includes(row.harness) {
                totals[Self.projectKey(row.key), default: 0] += Self.amount(tokens: row.tokens, cost: row.costMicros, requests: row.requests, metric)
            }
        case .harness:
            return nil
        }
        let keys = totals.filter { $0.value > 0 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(UsageTrendBreakdownBuilder.seriesLimit)
            .map(\.key)
        var keyed: [(key: String, title: String, values: [UsageTrendBreakdown.Value])] = []
        for key in keys {
            if Task.isCancelled { return nil }
            var narrowed = query
            switch dimension {
            case .model: narrowed.model = key
            case .project: narrowed.project = key
            case .harness: break
            }
            guard let facts = try? await facts(for: narrowed, ledger: ledger) else { return nil }
            keyed.append((
                key,
                dimension == .model ? UsageModelNaming.canonicalDisplayName(key) : UsageProjectIdentity.displayName(for: key),
                UsageTrendBreakdownBuilder.values(facts: facts, query: query, trend: trend, calendar: calendar)
            ))
        }
        let breakdown = UsageTrendBreakdownBuilder.build(trend: trend, dimension: dimension, metric: metric, keyed: keyed)
        if await !ledger.selectionUpdating(query.devices), revision == cacheRevision { breakdownCache[cacheKey] = breakdown }
        return breakdown
    }

    private static func amount(tokens: Int64, cost: Int64, requests: Int, _ metric: UsageMetric) -> Double {
        switch metric {
        case .tokens: Double(tokens)
        case .cost: Double(cost)
        case .requests: Double(requests)
        }
    }

    /// The year view for the query's harnesses, model and project, whatever
    /// range the page shows. Days before the first retained usage — and,
    /// under a project filter, before the request-level floor — stay empty.
    public func yearHeatmap(_ query: UsageDashboardQuery, now: Date = Date()) async -> UsageYearHeatmap {
        guard let ledger else { return UsageYearHeatmap() }
        if let harnesses = query.harnesses, harnesses.isEmpty { return UsageYearHeatmap() }
        await syncRevision(ledger)
        let revision = cacheRevision
        let interval = UsageYearHeatmapBuilder.interval(now: now, calendar: calendar)
        // Keyed by day, not minute: the cells are whole days.
        let year = UsageDashboardQuery(
            range: .custom,
            interval: DateInterval(start: interval.start, end: calendar.startOfDay(for: now).addingTimeInterval(86_400)),
            model: query.model,
            project: query.project,
            devices: query.devices
        )
        var cacheKey = FactsKey(year)
        cacheKey.harnesses = query.harnesses
        if let cached = yearCache[cacheKey] { return cached }
        var readQuery = year
        readQuery.interval = interval
        guard let facts = try? await facts(for: readQuery, ledger: ledger) else { return UsageYearHeatmap() }
        var coverage: Date?
        var isCoverageRead = true
        do {
            coverage = try await ledger.earliestUsageDate(harnesses: query.harnesses, devices: query.devices)
        } catch {
            isCoverageRead = false
        }
        if query.project != nil, let floor = facts.detailFloorDay {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            if let day = formatter.date(from: floor),
               let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day)) {
                coverage = coverage.map { max($0, next) } ?? next
            }
        }
        let heatmap = UsageYearHeatmapBuilder.build(
            days: facts.days,
            includes: { query.includes($0) },
            now: now,
            coverageStart: coverage,
            calendar: calendar
        )
        if isCoverageRead, await !ledger.selectionUpdating(query.devices), revision == cacheRevision { yearCache[cacheKey] = heatmap }
        return heatmap
    }

    /// Title and folder by session id for the sessions active in the query's
    /// range — what the request log searches and exports alongside a row.
    public func requestSessionInfo(_ query: UsageDashboardQuery, now: Date = Date()) async -> [String: UsageRequestSessionInfo] {
        var out: [String: UsageRequestSessionInfo] = [:]
        for summary in await sessionsInRange(query.interval, now: now) where query.includes(summary.effectiveHarness) {
            let title = summary.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            out[summary.sessionID] = UsageRequestSessionInfo(
                title: (title?.isEmpty ?? true) ? nil : title,
                projectPath: UsageProjectIdentity.normalizedPath(summary.projectDir)
            )
        }
        return out
    }

    /// Every raw ledger spelling of the given folded projects, for a request
    /// page's project `IN`.
    public func ledgerProjects(forKeys keys: [String], query: UsageDashboardQuery) async -> [String] {
        guard !keys.isEmpty else { return [] }
        guard let ledger else { return keys }
        let variants = await projectVariants(for: query, ledger: ledger)
        var raws = Set(keys)
        for key in keys {
            raws.formUnion(variants[key]?.keys.map { $0 } ?? [])
        }
        return raws.sorted()
    }
}
