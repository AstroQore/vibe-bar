import Combine
import Foundation
import VibeBarCore

/// Owns the local MCP server and answers its tools from `AppEnvironment`.
///
/// Two jobs, kept in one place on purpose. The lifecycle half starts and stops
/// the Unix-socket listener as the setting changes, so the socket exists
/// exactly while the app is running with MCP enabled. The data half is the
/// `MCPDataSource` implementation: every method hops to the main actor, reads
/// already-cached state, and hands Core a value to project — no method here
/// starts a network fetch except explicit quota refresh and the optional
/// Cursor account-events diagnostic or history import.
@MainActor
final class MCPController: ObservableObject, MCPDataSource {
    /// Live listener state, for the Settings pane.
    @Published private(set) var isRunning = false
    @Published private(set) var connectionCount = 0
    @Published private(set) var lastClientActivityAt: Date?
    /// Why the listener is not up, when it should be. Shown in Settings rather
    /// than only logged: a failed bind is the difference between "agents can
    /// read my usage" and silence.
    @Published private(set) var startupError: String?

    let socketPath: String

    /// `~/.vibebar/mcp.sock` rather than the user's absolute home — the
    /// Settings pane is the one place the path is shown, and it is the form
    /// people recognise (and the one that can appear in a screenshot).
    var displaySocketPath: String {
        let home = RealHomeDirectory.path
        guard socketPath.hasPrefix(home + "/") else { return socketPath }
        return "~" + socketPath.dropFirst(home.count)
    }

    private(set) weak var environment: AppEnvironment?
    private var server: MCPServer?
    private var socketServer: MCPSocketServer?
    private var cancellables: Set<AnyCancellable> = []

    /// Built on the first `sessions.transcript` call. See `transcriptRegistry`.
    private var registryStorage: SessionProviderRegistry?
    /// Latched once the index is known to hold rows, so `readingSessions`
    /// stops asking. See `isSessionIndexUnbuilt`.
    private var didObservePopulatedIndex = false

    /// How long a connected client may say nothing before its socket is
    /// closed.
    ///
    /// The package leaves this off, because a library cannot know whether its
    /// host's clients connect again after an intentional EOF. Vibe Bar's do:
    /// every client is a `--mcp-stdio` bridge, which stays alive without a
    /// connection and reconnects on the agent's next call (agent-session-kit
    /// 0.15.0). Before that the bridge exited here, and since agents do not
    /// respawn a stdio server mid-session, a session that paused longer than
    /// this lost every later memory call — do not pair this timeout with a
    /// bridge that exits. Without a timeout the bridges accumulate — 21 were
    /// alive on one machine — each holding one of the 64 connection slots for
    /// the rest of the app's life.
    static let clientIdleTimeout: TimeInterval = 45 * 60

    init(environment: AppEnvironment, socketPath: String = MCPSocketServer.configuredSocketPath) {
        self.environment = environment
        self.socketPath = socketPath
    }

    // MARK: - Lifecycle

    /// Start listening if the setting says so, and keep following that setting.
    func start(settingsStore: SettingsStore) {
        applyEnabled(settingsStore.settings.mcpServer.enabled)
        settingsStore.$settings
            .map(\.mcpServer.enabled)
            .removeDuplicates()
            .sink { [weak self] enabled in
                Task { @MainActor in self?.applyEnabled(enabled) }
            }
            .store(in: &cancellables)

        // The body-indexing switch is followed by `SharedSessionIndex`, which
        // owns the flag the index actor reads — one subscription for both the
        // Workbench's Sessions page and this surface.
    }

    func stop() {
        socketServer?.stop()
        socketServer = nil
        server = nil
        isRunning = false
        connectionCount = 0
    }

    private func applyEnabled(_ enabled: Bool) {
        guard enabled else {
            stop()
            startupError = nil
            return
        }
        guard socketServer == nil else { return }
        let server = MCPServer(dataSource: self)
        if let memory = environment?.memory {
            server.memory = MemoryMCPSurface { await memory.mcpAvailability() }
        }
        let socket = MCPSocketServer(
            server: server,
            socketPath: socketPath,
            idleTimeout: Self.clientIdleTimeout
        )
        socket.onConnectionChange = { [weak self] count, at in
            Task { @MainActor in
                self?.connectionCount = count
                self?.lastClientActivityAt = at
            }
        }
        do {
            try socket.start()
            self.server = server
            self.socketServer = socket
            self.isRunning = true
            self.startupError = nil
        } catch let error as MCPSocketError {
            self.startupError = error.message
            self.isRunning = false
            SafeLog.warn("MCP server did not start: \(SafeLog.sanitize(error.message))")
        } catch {
            self.startupError = error.localizedDescription
            self.isRunning = false
            SafeLog.warn("MCP server did not start: \(SafeLog.sanitize(error.localizedDescription))")
        }
    }

    // MARK: - MCPDataSource: identity

    func serverInfo() async -> MCPServerInfo {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        let version: String
        switch (short, build) {
        case let (.some(short), .some(build)): version = "\(short) (\(build))"
        case let (.some(short), .none):        version = short
        // `swift run` has no Info.plist at all; saying so beats reporting a
        // version number that is not in any release.
        default:                               version = "source build"
        }
        return MCPServerInfo(name: "vibebar", version: version)
    }

    // MARK: - MCPDataSource: quota

    func quotaAccounts(tools: [ToolType]?, includeForecast: Bool) async throws -> [MCPQuotaAccountDTO] {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        let quotaService = environment.quotaService
        // On The X Subscription Cursor's account duplicates Grok's pool and
        // is no longer polled: left out unless `tools` names `cursor`.
        let identities = XSubscriptionPolicy.mcpQuotaAccounts(
            environment.accountStore.accounts,
            requestedTools: tools,
            grok: environment.grokQuotaForXSubscription
        )

        let selection = environment.deviceSync.presentation.quota
        let accounts = identities.map { identity in
            let quota = quotaService.cachedQuota(for: identity.id)
                ?? AccountQuota(
                    accountId: identity.id,
                    tool: identity.tool,
                    buckets: [],
                    plan: identity.plan,
                    email: identity.email,
                    queriedAt: Date(timeIntervalSince1970: 0)
                )
            let selected = quotaService.selectedSyncSnapshot(for: identity.id)
            var forecasts: [String: QuotaPaceForecast] = [:]
            var capacity: [String: QuotaCapacityEstimate] = [:]
            if includeForecast {
                // Read from the environment's cache, computed after the last
                // refresh; never a ledger query on the request path.
                for bucket in quota.buckets {
                    let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
                    if let estimate = environment.currentCapacityEstimate(for: key, bucket: bucket, readingAt: quota.queriedAt) {
                        capacity[bucket.id] = estimate
                    }
                }
                let snapshot = environment.costService.quotaActivitySnapshot(for: quota.tool)
                for bucket in quota.buckets {
                    forecasts[bucket.id] = quotaService.paceForecast(
                        accountId: quota.accountId,
                        bucket: bucket,
                        activityHeatmap: snapshot?.heatmap,
                        dailyActivity: snapshot?.dailyHistory ?? []
                    )
                }
            }
            return MCPQuotaAccountDTO(
                quota: quota,
                // A never-refreshed account has no timestamps at all; the
                // sentinel `queriedAt` above would otherwise read as 1970.
                lastUpdated: selected?.fetchedAt ?? quotaService.lastUpdatedByAccount[identity.id],
                lastAttempted: quotaService.lastAttemptedByAccount[identity.id],
                inFlight: quotaService.inFlightAccountIds.contains(identity.id),
                error: quotaService.lastErrorByAccount[identity.id],
                forecastsByBucketID: forecasts,
                capacityByBucketID: capacity,
                boundaries: selected == nil ? quota.buckets.reduce(into: [:]) { result, bucket in
                    let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
                    result[bucket.id] = quotaService.historyByAccountBucket[key]?.first(where: \.isCompleted)
                } : [:],
                includeCreditAmounts: !environment.costService.isCostCollectionPaused,
                capacityPrivacyMode: includeForecast && environment.costService.isCostCollectionPaused,
                source: selected.map { .init(device: $0.source, fetchedAt: $0.fetchedAt) }
                    ?? selection.localDevice.flatMap { quota.queriedAt.timeIntervalSince1970 > 0
                        ? .init(device: $0, fetchedAt: quota.queriedAt) : nil }
            )
        }
        return accounts + selection.remoteOnly.compactMap { remote in
            guard !RetiredQuotaProviders.contains(remote.tool), tools?.contains(remote.tool) ?? true else { return nil }
            return MCPQuotaAccountDTO(synced: remote)
        }
    }

    func refreshQuota(tools: [ToolType]?, force: Bool) async throws -> MCPRefreshResultDTO {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        guard environment.settingsStore.settings.mcpServer.allowRefreshTools else {
            return MCPRefreshResultDTO(
                triggered: false,
                mode: force ? "forced" : "stale-only",
                message: "Refreshing from agents is switched off in Vibe Bar → Settings → MCP Server. "
                    + "quota.get still reports the cached numbers and when they were fetched."
            )
        }

        if force {
            if let tools, !tools.isEmpty {
                for tool in tools { environment.refresh(tool) }
                return MCPRefreshResultDTO(
                    triggered: true,
                    mode: "forced",
                    message: "Refreshing \(tools.map(\.rawValue).joined(separator: ", ")). "
                        + "Call quota.get in a few seconds for the new numbers."
                )
            }
            environment.scheduler.triggerRefresh()
            return MCPRefreshResultDTO(
                triggered: true,
                mode: "forced",
                message: "Refreshing every visible account. Call quota.get in a few seconds for the new numbers."
            )
        }

        // The same `tools` filter the forced path honours. Without it a
        // narrowly-scoped call would quietly refresh every provider — and an
        // explicitly empty list, which the argument parser preserves on
        // purpose, would widen to "everything" instead of matching nothing.
        let triggered = environment.scheduler.triggerRefreshForStaleCacheIfNeeded(tools: tools)
        let scope = tools.map { $0.map(\.rawValue).joined(separator: ", ") }
        return MCPRefreshResultDTO(
            triggered: triggered,
            mode: "stale-only",
            message: triggered
                ? "Refreshing the accounts whose cache was stale. Call quota.get in a few seconds."
                : scope.map {
                    $0.isEmpty
                        ? "'tools' was empty, so nothing was selected to refresh."
                        : "Nothing was stale for \($0) — it is inside its refresh interval. "
                            + "quota.get already has current numbers."
                } ?? "Nothing was stale — every account is inside its refresh interval. "
                    + "quota.get already has current numbers."
        )
    }

    // MARK: - MCPDataSource: usage ledger

    private func ledger(for selection: UsageDeviceSelection) throws -> UsageEventLedger {
        if !selection.usesLocalLedger, let environment, !environment.costService.isCostCollectionPaused {
            environment.deviceSync.demandUsage()
        }
        return try ledger()
    }

    private func ledger() throws -> UsageEventLedger {
        guard let ledger = environment?.usageLedger else {
            throw MCPToolFailure(
                "The usage ledger is unavailable, so per-request history cannot be queried. "
                    + "cost.snapshot still reports per-provider totals."
            )
        }
        return ledger
    }

    func usageSummary(_ filter: UsageQueryFilter) async throws -> UsageSummaryMetrics {
        try await ledger(for: filter.devices).summary(filter)
    }

    func usageGroupRows(
        _ filter: UsageQueryFilter,
        groupBy: MCPUsageGrouping
    ) async throws -> [MCPUsageGroupRowDTO] {
        let ledger = try ledger(for: filter.devices)
        switch groupBy {
        case .harness:
            // Fold the ledger's raw (tool, harness) groups first: a migrated
            // ledger can hold both a backfilled and a freshly stamped group
            // for one harness, and reporting them as two rows would invent a
            // harness split that does not exist.
            return UsageHarnessStat.mergedByHarness(try await ledger.harnessStats(filter)).map { stat in
                MCPUsageGroupRowDTO(
                    key: stat.harness.rawValue,
                    label: stat.harness.displayName,
                    company: stat.harness.companyName,
                    requests: stat.requests,
                    totalTokens: stat.totalTokens,
                    costMicros: stat.costMicros
                )
            }
        case .provider:
            return UsageProviderStat.mergedByCompany(try await ledger.providerStats(filter)).map { stat in
                MCPUsageGroupRowDTO(
                    key: stat.tool.rawValue,
                    label: stat.tool.vendorName,
                    company: stat.tool.vendorName,
                    requests: stat.requests,
                    totalTokens: stat.totalTokens,
                    costMicros: stat.costMicros
                )
            }
        case .model:
            return try await ledger.modelStats(filter).map { stat in
                MCPUsageGroupRowDTO(
                    key: stat.model,
                    label: UsageModelNaming.canonicalDisplayName(stat.model),
                    company: nil,
                    requests: stat.requests,
                    totalTokens: stat.totalTokens,
                    costMicros: stat.costMicros
                )
            }
        }
    }

    func usageTrend(_ filter: UsageQueryFilter, bucket: UsageTrendBucket?) async throws -> UsageTrendSeries {
        try await ledger(for: filter.devices).trend(filter, bucket: bucket)
    }

    func usageRequests(
        _ filter: UsageQueryFilter,
        after cursor: UsageRequestCursor?,
        pageSize: Int
    ) async throws -> UsageRequestPage {
        try await ledger().requestPage(filter, after: cursor, pageSize: pageSize)
    }

    // MARK: - MCPDataSource: cost

    func labelsUsageDetails() async -> Bool {
        environment?.deviceSync.usageSummary != nil && environment?.costService.isCostCollectionPaused == false
    }

    func usageBasis(_ selection: UsageDeviceSelection) async throws -> String? {
        guard let environment, environment.deviceSync.usageSummary != nil,
              !environment.costService.isCostCollectionPaused else { return nil }
        if selection.usesLocalLedger { return "local" }
        guard !environment.costService.isReadingGroupTotals else { throw UsageAuthoritySnapshotError.changing }
        let ledgerBasis = await environment.usageLedger?.appliedUsageBasis() ?? .local
        let basis = environment.deviceSync.presentation.sharedUsage.basis
        guard ledgerBasis == environment.costService.appliedUsageBasis, ledgerBasis == basis else {
            throw UsageAuthoritySnapshotError.changing
        }
        return basis.rawValue
    }

    func usageDeviceIDs(_ selection: UsageDeviceSelection) async -> [String]? {
        guard let environment, !environment.costService.isCostCollectionPaused else { return nil }
        let members = environment.deviceSync.presentation.status.details
        guard !members.isEmpty || selection != .all else { return nil }
        return await environment.usageLedger?.usageDeviceIDs(selection)
    }

    func costSnapshots(tools: [ToolType]?, devices: UsageDeviceSelection) async throws -> MCPCostSnapshotsDTO {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        let members = environment.deviceSync.presentation.status.details
        if devices == .all, members.isEmpty, !environment.costService.hasPublishedDeviceUsage { return try await costSnapshots(tools: tools) }
        let wanted = tools.map(Set.init)
        let local = members.first(where: \.isLocal)?.id
        let now = Date()
        let service = environment.costService
        if service.groupUpdatePending { environment.deviceSync.demandUsage() }
        let providers = ToolType.costAwareProviders.filter { wanted?.contains($0) ?? true }
        return try await service.mcpSnapshots(providers, devices: devices, local: local, now: now) {
            await self.usageDeviceIDs(devices)
        }
    }

    func costHistory(tool: ToolType, timeframe: MCPCostHistoryTimeframe, devices: UsageDeviceSelection) async throws -> CostHistory {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        let local = environment.deviceSync.presentation.status.details.first(where: \.isLocal)?.id
        if environment.costService.groupUpdatePending { environment.deviceSync.demandUsage() }
        let history = await environment.costService.deviceScopedHistory(for: tool, timeframe: timeframe.timeframe,
                                                                      devices: devices, localID: local)
        try Task.checkCancellation()
        return history
    }

    func costSnapshots(tools: [ToolType]?) async throws -> MCPCostSnapshotsDTO {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        let wanted = tools.map(Set.init)
        let snapshots = ToolType.costAwareProviders
            .filter { wanted?.contains($0) ?? true }
            .compactMap { environment.costService.snapshot(for: $0) }
        return MCPCostSnapshotsDTO(
            generatedAt: Date(),
            privacyModeEnabled: environment.costService.isCostCollectionPaused,
            tools: snapshots.map(MCPCostToolSnapshotDTO.init(snapshot:))
        )
    }

    func costHistory(tool: ToolType, timeframe: MCPCostHistoryTimeframe) async throws -> CostHistory {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        return await environment.costService.costHistory(for: tool, timeframe: timeframe.timeframe)
    }

    // MARK: - MCPDataSource: sessions

    /// The one door every session read goes through.
    ///
    /// `read` runs, and if the index has *never been built* the one-per-process
    /// backfill runs and `read` is retried. It is a single entry point on
    /// purpose: the backfill used to be remembered at each call site, and the
    /// host-side `sessions.list` path was added without it — so a fresh
    /// install with a `to` or `models` filter returned zero and never scanned.
    ///
    /// "Never been built" is asked of the store, not inferred from a zero-row
    /// result. Inferring it made the door far too eager: an offset past the
    /// last row, a filter that legitimately matches nothing, an unknown
    /// transcript id — each of those is an ordinary empty answer, and each
    /// used to kick off a filesystem-wide sweep of every provider's logs.
    /// `isEmpty` survives only as a cheap gate on *asking*: rows in hand
    /// already prove the index is populated, so the count query never runs on
    /// the common path.
    private func readingSessions<T>(
        isEmpty: (T) -> Bool,
        _ read: (SessionIndexService) async throws -> T
    ) async throws -> T {
        let index = try sessionIndexService()
        let first = try await read(index)
        guard isEmpty(first) else {
            didObservePopulatedIndex = true
            return first
        }
        guard await isSessionIndexUnbuilt(), await backfillSessionIndexIfNeeded(), !Task.isCancelled else {
            return first
        }
        return try await read(index)
    }

    /// Has the session index never held a row?
    ///
    /// One `SELECT COUNT(*)` per process at most: a populated index latches
    /// the flag and is never asked again, and an unpopulated one is answered
    /// by the backfill's own one-shot guard.
    private func isSessionIndexUnbuilt() async -> Bool {
        if didObservePopulatedIndex { return false }
        guard let store = environment?.sessionIndex.store else { return false }
        let count = (try? await store.sessionCount()) ?? 0
        if count > 0 {
            didObservePopulatedIndex = true
            return false
        }
        return true
    }

    func searchLocalSessions(
        query: String,
        filter: SessionQueryFilter,
        limit: Int
    ) async throws -> MCPSessionSearchOutcome {
        // An explicitly empty list means "nothing" (see
        // `SessionQueryFilter.matchesNothing`), and nothing is answerable
        // without touching the index at all.
        guard !filter.matchesNothing else { return MCPSessionSearchOutcome(hits: []) }
        // The store ranks and caps, and `to`, `from` and `models` are ours to
        // apply afterwards (it has no upper time bound and no model column
        // filter). So the host-side filter runs *after* the ranking cut, and
        // a query whose top hits are all excluded — searching with an old
        // `to` bound against a term that matches mostly recent sessions — can
        // starve a page of matches that exist further down.
        //
        // Escalate rather than accept that: ask for more ranked hits until
        // the page is filled or the store's own ceiling is reached. At most
        // two passes, and FTS ranking is the fast part of this query.
        //
        // Hits inside a Codex Auto Review are folded into the session they
        // reviewed, by the same Core rule the Sessions page uses
        // (`SessionVisibleRows`), so an agent never gets a review as a row.
        // Folding merges hits, which is one more reason the filled-page check
        // below compares against the ranked count, not the folded one.
        let needsHostFilter = !(filter.isAnsweredEntirelyByTheIndex && filter.from == nil)
        // Read once, for explaining an empty answer: with body indexing off
        // only titles and project paths were searchable.
        let bodyIndexed = environment?.settingsStore.settings.sessionBodyIndexingEnabled
        var outcome = try await readingSessions(isEmpty: \.hits.isEmpty) { index in
            var wanted = needsHostFilter
                ? min(limit * Self.searchOverFetchFactor, Self.searchOverFetchCap)
                : limit
            var matched: [SessionVisibleRows.FoldedHit] = []
            var sawEverything = false
            while true {
                let result = try await SessionVisibleRows.search(
                    index,
                    query: query,
                    providers: filter.providers,
                    harnesses: filter.harnesses,
                    projectIncludes: filter.projectIncludes,
                    limit: wanted
                )
                matched = result.hits.filter { filter.matches($0.hit.summary) }
                // Fewer hits than asked for means the store had no more to
                // rank, so nothing is hiding below the cut.
                sawEverything = result.rankedCount < wanted
                if matched.count >= limit || sawEverything || wanted >= Self.searchRankingCeiling {
                    break
                }
                wanted = Self.searchRankingCeiling
            }
            // Silence is the one wrong answer here: an agent cannot tell
            // "nothing matches" from "the ranking cut ate the matches".
            let incomplete = matched.count < limit && !sawEverything
            let page = Array(matched.prefix(limit))
            var matchedReviews: [String: SessionSummary] = [:]
            for entry in page {
                if let review = entry.matchedReview { matchedReviews[entry.hit.summary.id] = review }
            }
            return MCPSessionSearchOutcome(
                hits: page.map(\.hit),
                notice: incomplete
                    ? "Filters ran after the ranking cut: the top \(wanted) hits for this query "
                        + "yielded \(matched.count) match(es), and more may exist below the cut. "
                        + "Narrow 'query', or widen 'from' / 'to' / 'models' / 'projectDir'."
                    : nil,
                matchedReviews: matchedReviews
            )
        }
        outcome.bodyIndexed = bodyIndexed
        return outcome
    }

    /// Over-fetch multiplier and the ceiling on one ranked pass.
    private static let searchOverFetchFactor = 4
    private static let searchOverFetchCap = 200
    /// `SessionIndexStore.search` clamps its own limit here, so asking for
    /// more than this returns the same rows.
    private static let searchRankingCeiling = 500
    /// How many index rows a host-side-filtered `sessions.list` will walk
    /// before it stops and says so. Eight store pages at 11 000 indexed
    /// sessions — enough to page deep into a filtered view, bounded enough
    /// that a pathological filter cannot turn one tool call into a full scan.
    private static let listScanCap = 4_000
    private static let listStorePageSize = 500

    func listLocalSessions(
        filter: SessionQueryFilter,
        offset: Int,
        limit: Int
    ) async throws -> MCPSessionListing {
        guard !filter.matchesNothing else {
            return MCPSessionListing(
                summaries: [], totalCount: 0, offset: offset, limit: limit, hasMore: false
            )
        }
        // Both paths go through `readingSessions`, so a fresh install
        // backfills and retries whichever one the filter selected.
        return try await readingSessions(isEmpty: \.summaries.isEmpty) { index in
            // Fast path: the index can answer all of it, so its own count and
            // offset describe exactly the rows returned.
            if filter.isAnsweredEntirelyByTheIndex {
                let page = try await Self.storePage(
                    index, filter: filter, offset: offset, limit: limit
                )
                return MCPSessionListing(
                    summaries: page.summaries,
                    totalCount: page.totalCount,
                    offset: page.offset,
                    limit: page.limit,
                    hasMore: page.offset + page.summaries.count < page.totalCount
                )
            }

            // Host-side path: walk the index in store pages and filter as we
            // go. `totalCount` is withheld rather than reported — the store's
            // count describes the rows before `to` / `models` ran.
            var kept: [SessionSummary] = []
            var scanned = 0
            var storeOffset = 0
            var exhausted = false
            // One past the last row this page needs, so the loop knows when to
            // stop instead of draining the index.
            let needed = offset + limit + 1
            while kept.count < needed, scanned < Self.listScanCap {
                let page = try await Self.storePage(
                    index, filter: filter, offset: storeOffset, limit: Self.listStorePageSize
                )
                guard !page.summaries.isEmpty else { exhausted = true; break }
                scanned += page.summaries.count
                storeOffset += page.summaries.count
                kept.append(contentsOf: page.summaries.filter(filter.matches))
                if storeOffset >= page.totalCount { exhausted = true; break }
            }
            let window = Array(kept.dropFirst(offset).prefix(limit))
            let hasMore = kept.count > offset + window.count || !exhausted
            return MCPSessionListing(
                summaries: window,
                totalCount: exhausted && scanned < Self.listScanCap ? kept.count : nil,
                offset: offset,
                limit: limit,
                hasMore: hasMore,
                notice: scanned >= Self.listScanCap
                    ? "Stopped after examining \(scanned) indexed sessions; 'to' and 'models' are "
                        + "applied after the index query. Narrow 'from', 'projectDir' or 'harnesses' "
                        + "to see further back."
                    : nil
            )
        }
    }

    private nonisolated static func storePage(
        _ index: SessionIndexService,
        filter: SessionQueryFilter,
        offset: Int,
        limit: Int
    ) async throws -> SessionSummaryPage {
        // The Sessions page's own list read: Auto Review rows are excluded in
        // SQL, so `totalCount` and paging describe listed sessions only.
        try await SessionVisibleRows.page(providers: filter.providers,
            harnesses: filter.harnesses,
            since: filter.from,
            projectIncludes: filter.projectIncludes,
            order: .recentFirst,
            offset: offset,
            limit: limit
        )
    }

    // MARK: - MCPDataSource: transcripts

    /// The raw registry, built once. The *bounded* one lives on
    /// `SharedSessionIndex` and belongs to the indexer; a transcript read
    /// wants whole messages, bounded by bytes rather than by excerpt policy.
    private var transcriptRegistry: SessionProviderRegistry {
        if let registryStorage { return registryStorage }
        let registry = SessionProviderRegistry.standard(homeDirectory: RealHomeDirectory.path)
        registryStorage = registry
        return registry
    }

    func sessionTranscript(
        locator: SessionLocator,
        window: TranscriptWindowRequest
    ) async throws -> SessionTranscriptResult {
        let localID = environment?.deviceSync.presentation.status.details.first(where: \.isLocal)?.id
        if let device = locator.remoteDeviceID(localID: localID) {
            let result = await environment?.deviceSync.remoteTranscript(sessionID: locator.sessionID, device: device,
                provider: locator.provider, waitUpTo: .seconds(20)) ?? .unavailable
            return SessionTranscriptResult(remote: result, locator: locator, request: window)
        }
        let found = try await readingSessions(isEmpty: { $0 == nil }) { index in
            try await index.summary(provider: locator.provider, sessionID: locator.sessionID)
        }
        guard let summary = found else {
            throw MCPToolFailure(
                "No indexed \(locator.provider.displayName) session with id '\(locator.sessionID)'. "
                    + "The index is as fresh as Vibe Bar's last sweep, so a session created moments "
                    + "ago may not be in it yet. Use sessions.search or sessions.list to get an id."
            )
        }
        guard let adapter = transcriptRegistry.adapter(for: summary.provider) else {
            throw MCPToolFailure("No reader is registered for \(summary.provider.displayName).")
        }
        let scratch = VibeBarLocalStore.sessionIndexScratchDirectoryURL(
            homeDirectory: RealHomeDirectory.path
        )
        // Off the main actor, and off the index actor: the read is the
        // expensive part and neither of those may wait on it.
        let read = try await Self.readWindow(
            adapter: adapter,
            url: URL(fileURLWithPath: summary.sourcePath),
            request: window,
            scratchDirectory: scratch
        )
        let reviews = await Self.autoReviews(of: summary, in: environment?.sessionIndex.reviews)
        return SessionTranscriptResult(
            summary: summary,
            window: read,
            autoReviews: reviews.list,
            autoReviewCount: reviews.count
        )
    }

    /// The Auto Reviews the Sessions page merges into this transcript, named
    /// rather than merged: each stays its own log for `sessions.transcript`,
    /// so a `seq` or `nextFrom` always means one file. Best effort — a review
    /// index that cannot answer leaves the transcript itself untouched.
    private nonisolated static func autoReviews(
        of summary: SessionSummary,
        in reviewIndex: SessionReviewIndex?
    ) async -> (list: [SessionSummary], count: Int) {
        // The one counting rule the Sessions page's rows and masthead use
        // too (`SessionReviewIndex.reviewSet`), so the three cannot disagree.
        guard let reviewIndex else { return ([], 0) }
        let set = await reviewIndex.reviewSet(for: summary, limit: SessionTranscriptResult.autoReviewListLimit)
        return (set.reviews, set.count)
    }

    /// Same shape as the Workbench's transcript parse: a held detached task
    /// with its cancellation forwarded, so a client that disconnects mid-read
    /// actually stops the parse instead of only stopping the wait.
    private nonisolated static func readWindow(
        adapter: any SessionProviderAdapter,
        url: URL,
        request: TranscriptWindowRequest,
        scratchDirectory: URL
    ) async throws -> TranscriptWindow {
        let handle = Task.detached(priority: .userInitiated) {
            try SessionIndexingBounds.readTranscriptWindow(
                adapter: adapter,
                fileURL: url,
                request: request,
                scratchDirectory: scratchDirectory
            )
        }
        return try await withTaskCancellationHandler {
            do {
                return try await handle.value
            } catch is CancellationError {
                throw MCPToolFailure("The transcript read was cancelled.")
            } catch {
                // Never the raw error: a parse failure's description can carry
                // the path, and this string goes to an agent and into logs.
                throw MCPToolFailure(
                    "This session's log could not be read: "
                        + SafeLog.sanitize(error.localizedDescription)
                )
            }
        } onCancel: {
            handle.cancel()
        }
    }

    /// The app-wide index, opened on this call if nothing has needed it yet.
    ///
    /// This used to open a second `SessionIndexStore` of its own. Two
    /// connections to one WAL database are legal, but two *indexers* meant an
    /// MCP backfill and a Workbench refresh could each walk all 11 000
    /// session files at the same time over the same 1 GB database.
    private func sessionIndexService() throws -> SessionIndexService {
        guard let environment, let service = environment.sessionIndex.service else {
            throw MCPToolFailure("The session index could not be opened, so sessions cannot be listed.")
        }
        return service
    }

    private func backfillSessionIndexIfNeeded() async -> Bool {
        guard !Task.isCancelled, let shared = environment?.sessionIndex,
              let store = shared.store, let refreshes = shared.refreshes
        else { return false }
        return await refreshes.backfillIfNeeded {
            ((try? await store.sessionCount()) ?? 0) > 0
        }
    }

    // MARK: - MCPDataSource: status and pricing

    private let cursorEventsProbe = CursorAccountEventsProbe()

    func cursorHistoryBackfill(retry: Bool) async -> CursorAccountEventsDiagnostic? {
        guard let environment, let ledger = environment.usageLedger else { return nil }
        let store = environment.settingsStore
        let settings = store.settings
        let target = CursorAccountEventsProbe.Backfill(ledger: ledger) { @MainActor [weak store, weak environment] in
            guard let store, let environment, !environment.costService.isCostCollectionPaused else { return false }
            let current = store.settings
            return current.mcpServer.enabled && current.mcpServer.allowRefreshTools
                && current.isCoreProviderVisible(.cursor) && current.costData == settings.costData
                && !current.costData.privacyModeEnabled && !store.mockEnabled && !DemoMode.isEnabled
        }
        return await cursorEventsProbe.run(settings: settings, mock: store.mockEnabled, demo: DemoMode.isEnabled,
                                           retry: retry, backfill: target)
    }

    func cursorAccountEventsDiagnostic(retry: Bool) async -> CursorAccountEventsDiagnostic? {
        guard let store = environment?.settingsStore else { return nil }
        let settings = store.settings
        return await cursorEventsProbe.run(
            settings: settings, mock: store.mockEnabled, demo: DemoMode.isEnabled, retry: retry
        )
    }

    func serviceStatus(tools: [ToolType]?) async throws -> MCPServiceStatusDTO {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        let controller = environment.serviceStatus
        // Status is an L1 company fact: Google AI covers Gemini + AntiGravity
        // and SpaceXSI covers Grok + Cursor, so a request naming a member
        // resolves to the company row that actually has a feed.
        let wanted = tools.map { Set($0.compactMap { $0.coreProviderRepresentative }) }
        let rows = ToolType.combinedStatusPageProviders
            .filter { wanted?.contains($0) ?? true }
            .map { tool -> MCPServiceStatusRowDTO in
                let projection = controller.projection(for: tool)
                return MCPServiceStatusRowDTO(
                    tool: tool.rawValue,
                    company: tool.vendorName,
                    indicator: projection.snapshot?.indicator.rawValue ?? "unknown",
                    // The same sentence the popover shows. `description` is
                    // the provider's own blurb and is empty for the feeds
                    // that publish only an indicator, so reading it raw
                    // answered those rows with nothing.
                    description: projection.snapshot?.effectiveDescription
                        ?? "No status has been read yet.",
                    updatedAt: projection.snapshot?.updatedAt,
                    isRefreshing: projection.isRefreshing,
                    error: projection.error
                )
            }
        return MCPServiceStatusDTO(
            generatedAt: Date(),
            lastFetched: controller.lastFetched,
            companies: rows
        )
    }

    func effectivePricing() async throws -> [EffectiveModelPricingRow] {
        PricingResolver.active.effectiveModelPrices
    }

    // MARK: - MCPDataSource: skills

    /// The only tool that writes, and it writes nothing this app could not
    /// already write: `SkillsService` owns the SSOT copy, the per-app
    /// projection, and the write allowlist (`AGENTS.md` § 7). Everything here
    /// is the gate and the hand-off.
    func installSkill(
        source: SkillInstallSource,
        apps: [SkillAppTarget],
        method: SkillSyncMethod
    ) async throws -> MCPSkillInstallDTO {
        guard let environment else { throw MCPToolFailure("Vibe Bar is shutting down.") }
        guard environment.settingsStore.settings.mcpServer.allowSkillInstall else {
            throw MCPToolFailure(
                "Installing skills from agents is switched off in Vibe Bar → Settings → MCP Server. "
                    + "The user can install it themselves from Workbench → Skills → Discover."
            )
        }
        let outcome = try await environment.skillsService.install(
            from: source,
            enableFor: apps,
            method: method
        )
        // Directory names only: the source can be a path under the user's home.
        SafeLog.info(
            "MCP: installed \(outcome.installed.map(\.skill.directory).joined(separator: ", "))"
        )
        return MCPSkillInstallDTO(outcome: outcome)
    }
}
