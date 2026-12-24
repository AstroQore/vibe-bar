import Foundation

/// QuotaService routes a request to the right adapter, tracks last-success
/// quota per account so callers can fall back to cached data on transient
/// failures, and supports a global mock-mode override.
@MainActor
public final class QuotaService: ObservableObject {
    public static let credentialFallbackMaxAge: TimeInterval = 30 * 60
    nonisolated public static let defaultRefreshTimeoutSeconds: Double = 60
    @Published public private(set) var lastSuccessByAccount: [String: AccountQuota] = [:]
    @Published public private(set) var lastErrorByAccount: [String: QuotaError] = [:]
    /// Fetch timestamps from the same selected snapshot used by display.
    @Published public private(set) var lastUpdatedByAccount: [String: Date] = [:]
    /// When a refresh last ran for this account, successful or not. Paired
    /// with `lastUpdatedByAccount` this separates "we keep trying" from "the
    /// numbers are current".
    @Published public private(set) var lastAttemptedByAccount: [String: Date] = [:]
    @Published public private(set) var inFlightAccountIds: Set<String> = []
    /// Per-(accountId, bucketId) subscription fill history loaded from
    /// `SubscriptionHistoryStore`. Hydrated asynchronously on init and
    /// kept in sync as each `refresh` succeeds; views read this
    /// dictionary directly via the `@Published` projection.
    @Published public private(set) var historyByAccountBucket: [SubscriptionHistoryKey: [SubscriptionWindowSample]] = [:]
    @Published public private(set) var resetRedemptions: [QuotaResetRedemption] = []
    /// Newest-first credit record (spent and received) per account id,
    /// derived whenever the store's credit lists change.
    @Published public private(set) var resetCreditLedger: [String: [ResetCreditLedgerEntry]] = [:]
    /// Used / received counts per account id, derived with the ledger so the
    /// Workbench record heads each account without counting while rendering.
    @Published public private(set) var resetCreditSummary: [String: ResetCreditLedgerSummary] = [:]
    /// Credits received, as stored. The reset journal lists them with their
    /// tool, which the per-account ledger does not carry.
    @Published public private(set) var resetCreditGrants: [QuotaResetRedemption] = []
    @Published public private(set) var featureResetHistory: [SubscriptionWindowSample] = []
    /// Adaptive point samples for every independently resettable quota. These
    /// power personal pace forecasts; completed-cycle summaries remain in
    /// `historyByAccountBucket` for Fill History and reset outcomes.
    @Published public private(set) var observationsByAccountBucket: [SubscriptionHistoryKey: [FillTimelinePoint]] = [:]
    /// Moves once a refresh's evidence — observations, completed cycles,
    /// reset credits — has all been published after its quota, at launch once
    /// the stored evidence is loaded, and when an account is cleared. The
    /// window-capacity estimate recomputes on this, never on the quota alone,
    /// so a refill that only the new evidence shows is never missed.
    @Published public private(set) var capacityEvidenceRevision: UInt64 = 0
    /// Invalidates presentation consumers when the synchronized read model
    /// changes, independently of this Mac's refresh and alert publishers.
    @Published public private(set) var deviceSyncQuotaRevision: UInt64 = 0
    // Keep the latest input separate from the visible subset. A successful
    // reauthentication may make a peer reading eligible again.
    private var latestSyncSelection = DeviceSyncQuotaSelection()
    private var synchronizedSelection = DeviceSyncQuotaSelection()
    private var clearedSyncAccounts: Set<String> = []
    private var synchronizedBuckets: [SubscriptionHistoryKey: QuotaBucket] = [:]
    private var synchronizedQuotas: [String: AccountQuota] = [:]
    private var synchronizedActivity: [ToolType: QuotaActivityContext] = [:]

    /// Catalog-external quota buckets seen on this Mac, loaded from and
    /// persisted to `paths.quotaFieldRegistryURL`. The mini-window
    /// field picker and layouts merge this with the static catalog, which is
    /// how a bucket the provider shipped after this build (GPT-reserve, say)
    /// becomes selectable without a release.
    @Published public private(set) var fieldRegistry: QuotaFieldRegistry = .empty

    /// Supplies the cost-side activity inputs for the forecast recorded after
    /// each refresh. Optional: Core works without it, the App sets it once at
    /// wiring time.
    public var activityContextProvider: ((ToolType) -> QuotaActivityContext)?
    /// What the registry must keep even when the provider stops returning
    /// the buckets — selections, named fields, and named groups. Wired by
    /// the App from settings; nil keeps everything (prune disabled).
    public var registryKeepProvider: (() -> QuotaFieldKeepSet)?

    private let paths: VibeBarLocalStore.QuotaPaths
    private let isolatedPersistence: IsolatedPersistence?
    private let subjectStore: QuotaAccountSubjectStore?
    private var subjects: [String: QuotaAccountSubject] = [:]
    private enum StartupSubjectChange {
        case reading(firstTrustedSample: Date?, latestReadingID: UUID)
        case switchedOrCleared
    }
    private var startupSubjectChanges: [String: StartupSubjectChange] = [:]
    public private(set) var quotaAccountSubjectsReady: Bool
    private var persistenceTasks: [UUID: Task<Void, Never>] = [:]

    private struct IsolatedPersistence {
        let cache: QuotaCacheWriter
        let fill: UsageFillTimelineStore
        let history: SubscriptionHistoryStore
        let forecast: UsageForecastTimelineStore

        init(paths: VibeBarLocalStore.QuotaPaths) {
            cache = QuotaCacheWriter(
                write: { try QuotaCacheStore.save($0, base: paths.base) },
                remove: { try QuotaCacheStore.delete(accountId: $0, base: paths.base) },
                sweepLeftovers: { QuotaCacheStore.sweepAtomicWriteLeftovers(in: paths.quotaDirectory) }
            )
            fill = UsageFillTimelineStore(fileURL: paths.fillTimelineDatabaseURL, legacyJSONURL: paths.fillTimelineURL)
            history = SubscriptionHistoryStore(fileURL: paths.subscriptionHistoryURL)
            forecast = UsageForecastTimelineStore(fileURL: paths.forecastTimelineDatabaseURL,
                                                  legacyJSONURL: paths.forecastTimelineURL)
        }
    }

    private var fillStore: UsageFillTimelineStore { isolatedPersistence?.fill ?? .shared }
    private var historyStore: SubscriptionHistoryStore { isolatedPersistence?.history ?? .shared }
    private var forecastStore: UsageForecastTimelineStore { isolatedPersistence?.forecast ?? .shared }

    private let adapters: [ToolType: any QuotaAdapter]
    private let mockProvider: () -> Bool
    private let retentionProvider: () -> Int
    private let refreshTimeoutSeconds: Double
    /// A timed-out adapter may ignore cancellation and keep running. Do not
    /// start another fetch for that account until the abandoned operation
    /// actually returns; otherwise each scheduler tick can leak another task
    /// or provider subprocess.
    private var timedOutAccountIds: Set<String> = []
    private var clearedDuringFetch: Set<String> = []

    public convenience init(
        adapters: [ToolType: any QuotaAdapter],
        mockProvider: @escaping () -> Bool,
        retentionProvider: @escaping () -> Int = { CostDataSettings.defaultRetentionDays },
        initialAccountIds: [String] = [],
        refreshTimeoutSeconds: Double = QuotaService.defaultRefreshTimeoutSeconds,
        homeDirectory: String? = nil
    ) {
        self.init(adapters: adapters, mockProvider: mockProvider, retentionProvider: retentionProvider,
                  initialAccountIds: initialAccountIds, refreshTimeoutSeconds: refreshTimeoutSeconds,
                  homeDirectory: homeDirectory, subjectStore: homeDirectory == nil ? .vault : nil)
    }

    init(
        adapters: [ToolType: any QuotaAdapter],
        mockProvider: @escaping () -> Bool,
        retentionProvider: @escaping () -> Int = { CostDataSettings.defaultRetentionDays },
        initialAccountIds: [String] = [],
        refreshTimeoutSeconds: Double = QuotaService.defaultRefreshTimeoutSeconds,
        homeDirectory: String? = nil,
        subjectStore: QuotaAccountSubjectStore?
    ) {
        self.subjectStore = subjectStore
        quotaAccountSubjectsReady = subjectStore == nil
        self.adapters = adapters
        self.mockProvider = mockProvider
        self.retentionProvider = retentionProvider
        self.refreshTimeoutSeconds = max(0.01, refreshTimeoutSeconds)
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory ?? RealHomeDirectory.path)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        self.paths = paths
        if homeDirectory != nil {
            try? VibeBarLocalStore.ensureDirectory(base)
            self.isolatedPersistence = IsolatedPersistence(paths: paths)
        } else {
            self.isolatedPersistence = nil
        }
        let cached = QuotaCacheStore.loadAll(accountIds: initialAccountIds, base: base)
        self.lastSuccessByAccount = cached
        self.lastUpdatedByAccount = cached.mapValues(\.queriedAt)
        // A cache entry is by definition the last thing that succeeded, so at
        // launch the two timestamps agree; they diverge on the first failure.
        self.lastAttemptedByAccount = cached.mapValues(\.queriedAt)

        // Load the discovered-field registry, then fold the cached quotas in
        // so a bucket the catalog doesn't know is selectable before the first
        // live refresh of this launch.
        var registry = (try? VibeBarLocalStore.readJSON(
            QuotaFieldRegistry.self,
            from: paths.quotaFieldRegistryURL
        )) ?? .empty
        var registryChanged = false
        for quota in cached.values where ToolType.dedicatedCardProviders.contains(quota.tool) {
            registryChanged = registry.record(tool: quota.tool, buckets: quota.buckets, now: quota.queriedAt) || registryChanged
        }
        self.fieldRegistry = registry
        if registryChanged {
            try? VibeBarLocalStore.writeJSON(registry, to: paths.quotaFieldRegistryURL, base: paths.base)
        }

        if let subjectStore {
            let cachedReadingIDs = cached.compactMapValues(\.readingID)
            startPersistenceTask { [weak self] in
                let outcome = await AsyncTimeout.run(seconds: 10) { await subjectStore.load() }
                switch outcome {
                case .completed(let loaded): self?.restoreSubjects(loaded, cachedReadingIDs: cachedReadingIDs)
                case .timedOut: self?.restoreSubjects([:], cachedReadingIDs: cachedReadingIDs)
                }
            }
        }

        // Hydrate the subscription history dictionary from disk. The
        // store is an actor, so this has to be deferred — the popover
        // and mini window won't render samples until this Task resolves,
        // but neither is open at launch so the brief flicker is invisible.
        startPersistenceTask { [weak self, isolatedPersistence] in
            // Salvage only genuine refill jumps from the retired hourly
            // timeline before hydrating the cycle-based history UI.
            let points = await (isolatedPersistence?.fill ?? .shared).allPoints()
            self?.applyInitialObservations(points)
            let history = isolatedPersistence?.history ?? .shared
            await history.importLegacyTimeline(
                points,
                retentionDays: retentionProvider()
            )
            let samples = await history.allSamples()
            self?.applyInitialSubscriptionHistory(samples)
            await self?.reloadResetCredits()
            self?.featureResetHistory = await history.allFeatureResets()
            self?.capacityEvidenceRevision &+= 1
        }
    }

    public static func makeDefault(
        mockProvider: @escaping () -> Bool,
        retentionProvider: @escaping () -> Int = { CostDataSettings.defaultRetentionDays },
        initialAccountIds: [String] = [],
        chatGPTChatWebFallback: ChatGPTChatQuotaAdapter.WebFallback? = nil,
        geminiWebFallback: (@Sendable (AccountIdentity, String) async throws -> AccountQuota)? = nil
    ) -> QuotaService {
        QuotaService(
            adapters: [
                .codex: CodexQuotaAdapter(),
                .chatgptChat: ChatGPTChatQuotaAdapter(webFallback: chatGPTChatWebFallback),
                .claude: ClaudeQuotaAdapter(),
                .zai: ZaiQuotaAdapter(),
                .copilot: CopilotQuotaAdapter(),
                .gemini: GeminiQuotaAdapter(webFallback: geminiWebFallback),
                .alibaba: AlibabaQuotaAdapter(),
                .alibabaTokenPlan: AlibabaTokenPlanQuotaAdapter(),
                .minimax: MiniMaxQuotaAdapter(),
                .kimi: KimiQuotaAdapter(),
                .cursor: CursorQuotaAdapter(),
                .antigravity: AntigravityQuotaAdapter(),
                .grok: GrokQuotaAdapter(),
                .muse: MuseQuotaAdapter(),
                .museAgent: MuseAgentQuotaAdapter(),
                .devin: DevinQuotaAdapter(),
                .mistralVibe: MistralVibeQuotaAdapter(),
                .mimo: MimoQuotaAdapter(),
                .iflytek: IFlyTekQuotaAdapter(),
                .tencentHunyuan: TencentHunyuanQuotaAdapter(),
                .tencentTokenPlan: TencentTokenPlanQuotaAdapter(),
                .volcengine: VolcengineQuotaAdapter(),
                .volcengineAgentPlan: VolcengineAgentPlanQuotaAdapter(),
                .baiduQianfan: BaiduQianfanQuotaAdapter(),
                .openCodeGo: OpenCodeGoQuotaAdapter(),
                .vercelTokenPass: VercelTokenPassQuotaAdapter(),
                .kilo: KiloQuotaAdapter(),
                .kiro: KiroQuotaAdapter(),
                .ollama: OllamaQuotaAdapter(),
                .openRouter: OpenRouterQuotaAdapter(),
                .warp: WarpQuotaAdapter()
            ],
            mockProvider: mockProvider,
            retentionProvider: retentionProvider,
            initialAccountIds: initialAccountIds
        )
    }

    /// Fetch quota for the given account. Stores the result (or error) and
    /// returns the new AccountQuota — which may be a cached previous success
    /// if the live call failed and we have prior data.
    @discardableResult
    public func refresh(_ account: AccountIdentity) async -> AccountQuota {
        if inFlightAccountIds.contains(account.id) {
            return lastSuccessByAccount[account.id]
                ?? AccountQuota(accountId: account.id, tool: account.tool, buckets: [], queriedAt: Date(), error: nil)
        }
        if timedOutAccountIds.contains(account.id) {
            return cachedOrEmpty(for: account, error: .network("timeout"))
        }
        inFlightAccountIds.insert(account.id)
        defer {
            inFlightAccountIds.remove(account.id)
            clearedDuringFetch.remove(account.id)
        }

        if mockProvider() {
            return storeReading(MockDataProvider.sampleQuota(for: account), isMock: true)
        }

        // Demo mode never reaches a provider: the cache the demo home shipped
        // with is the answer, and a missing cache stays visibly empty.
        if DemoMode.isEnabled {
            return lastSuccessByAccount[account.id]
                ?? AccountQuota(accountId: account.id, tool: account.tool, buckets: [], queriedAt: Date(), error: nil)
        }

        guard let adapter = adapters[account.tool] else {
            let err = QuotaError.notImplemented
            store(error: err, for: account)
            return cachedOrEmpty(for: account, error: err)
        }

        let completion = QuotaFetchCompletion()
        let outcome = await AsyncTimeout.run(seconds: refreshTimeoutSeconds) {
            defer { completion.finish() }
            do {
                let quota = try await adapter.fetch(for: account)
                if let error = quota.error {
                    return QuotaAdapterFetchResult.failure(error)
                }
                return QuotaAdapterFetchResult.success(quota)
            } catch let qe as QuotaError {
                return QuotaAdapterFetchResult.failure(qe)
            } catch {
                return QuotaAdapterFetchResult.failure(mapURLError(error))
            }
        }
        if clearedDuringFetch.contains(account.id) {
            return cachedOrEmpty(for: account, error: .noCredential)
        }
        switch outcome {
        case .completed(.success(var quota)):
            // Claude serves reset credits to the web session only. A refresh
            // answered by the Claude Code login cannot see them, which is not
            // the same as there being none.
            if quota.tool == .claude, quota.resetCredits == nil,
               let known = lastSuccessByAccount[account.id]?.resetCredits {
                quota.resetCredits = known.carriedForward(now: Date())
            }
            // Claude leaves a window that has not started out of the payload;
            // keep one this account was seen with, as not started, instead of
            // letting it vanish from the card (`QuotaWindowStart`).
            // Grok's X Subscription flag comes from enrichment calls that can
            // each fail; a refresh that heard nothing either way keeps what
            // the last one knew, so the SpaceXAI family keeps its layout
            // (`XSubscriptionPolicy`).
            // A cache from before the flag existed is unified by inference
            // (its Weekly carried shares); that answer is carried too.
            if quota.tool == .grok, quota.xSubscription == nil,
               let previous = lastSuccessByAccount[account.id] {
                quota.xSubscription = previous.xSubscription
                    ?? (XSubscriptionPolicy.isUnified(grok: previous) ? true : nil)
            }
            if quota.tool == .claude {
                quota.buckets = QuotaWindowStart.carryingUnstartedWindows(
                    current: quota.buckets,
                    previous: lastSuccessByAccount[account.id]?.buckets,
                    now: Date()
                )
            }
            return storeReading(quota)
        case let .completed(.failure(qe)):
            SafeLog.net("\(account.tool.rawValue) refresh failed: \(qe.logSafeMessage)")
            store(error: qe, for: account)
            return cachedOrEmpty(for: account, error: qe)
        case .timedOut:
            let qe = QuotaError.network("timeout")
            SafeLog.net("\(account.tool.rawValue) refresh timed out")
            store(error: qe, for: account)
            timedOutAccountIds.insert(account.id)
            Task { @MainActor [weak self] in
                await completion.wait()
                self?.timedOutAccountIds.remove(account.id)
            }
            return cachedOrEmpty(for: account, error: qe)
        }
    }

    public func cachedQuota(for accountId: String) -> AccountQuota? {
        synchronizedQuotas[accountId]?.removingExpiredGrants(at: Date()) ?? localCachedQuota(for: accountId)
    }

    public func localCachedQuota(for accountId: String) -> AccountQuota? {
        lastSuccessByAccount[accountId]?.removingExpiredGrants(at: Date())
    }

    /// This Mac's reading of an account for device sync. With `settings`,
    /// it also carries what a viewer needs to draw the account as this Mac's
    /// card does: the plan badge (`AppSettings.planBadgeLabel`) and the
    /// refresh state the card's freshness line describes (needs sign-in or
    /// failed while an error is current, else stale past
    /// `max(300, 2 × refresh interval)`, else ok). Error text stays here.
    public func localQuotaForSync(_ identity: AccountIdentity, settings: AppSettings? = nil,
                                  now: Date = Date()) -> DeviceSyncLocalQuota {
        let snapshot = localCachedQuota(for: identity.id)
        let subject = subjects[identity.id]
        let bound = subject.flatMap { subject in
            snapshot?.readingID == subject.readingID && subject.latestReadingID == subject.readingID ? subject : nil
        }
        let requiresBoundEvidence = (identity.accountId ?? "").isEmpty
            && QuotaAccountSubject.normalizedEmail(identity.email) == nil
        let intervals: [ClosedRange<Date>]? = requiresBoundEvidence ? bound?.intervals ?? [] : nil
        var evidence: [String: DeviceSyncQuotaEvidence] = [:]
        for bucket in snapshot?.buckets ?? [] {
            let key = SubscriptionHistoryKey(accountId: identity.id, bucketId: bucket.id)
            evidence[bucket.id] = .init(observations: observationsByAccountBucket[key] ?? [],
                                        cycles: historyByAccountBucket[key] ?? [])
        }
        guard let settings, let snapshot else {
            return .init(identity: identity, snapshot: snapshot, evidence: evidence, portableEmail: bound?.email,
                         trustedIntervals: intervals, lastTrustedEmail: subject?.email)
        }
        let state: SyncQuotaAccountState
        if let error = lastErrorByAccount[identity.id] {
            state = error.isCredentialState ? .needsSignIn : .refreshFailed
        } else {
            let success = lastUpdatedByAccount[identity.id] ?? snapshot.queriedAt
            let staleAfter = TimeInterval(settings.quotaStaleAfterSeconds)
            state = now.timeIntervalSince(success) >= staleAfter ? .stale : .ok
        }
        return .init(identity: identity, snapshot: snapshot, evidence: evidence,
                     planLabel: settings.planBadgeLabel(for: identity.tool, quotaPlan: snapshot.plan,
                                                        accountPlan: identity.plan),
                     state: state, lastAttemptAt: lastAttemptedByAccount[identity.id], portableEmail: bound?.email,
                     trustedIntervals: intervals, lastTrustedEmail: subject?.email)
    }

    public func applyDeviceSyncQuota(_ selection: DeviceSyncQuotaSelection) {
        latestSyncSelection = selection
        updateVisibleSyncQuota()
    }

    private func updateVisibleSyncQuota() {
        let incoming = latestSyncSelection
        // A sync pass may have started before the latest provider read. The
        // wire clock has second precision, including for our own snapshots.
        func current(_ id: String, _ snapshot: DeviceSyncQuotaSnapshot) -> Bool {
            guard !clearedSyncAccounts.contains(id) else { return false }
            guard let local = lastSuccessByAccount[id] else { return true }
            if let readingID = incoming.boundReadingIDs[id], readingID != local.readingID { return false }
            return snapshot.fetchedAt.timeIntervalSince1970 >= floor(local.queriedAt.timeIntervalSince1970)
        }
        let shared = incoming.sharedSnapshots.filter { current($0.key, $0.value) }
        let selection = DeviceSyncQuotaSelection(
            localDevice: incoming.localDevice,
            preferredRemoteByLocalAccountID: incoming.preferredRemoteByLocalAccountID.filter { current($0.key, $0.value) },
            remoteOnly: incoming.remoteOnly, sharedSnapshots: shared,
            forecastEvidence: incoming.forecastEvidence.filter { shared[$0.key.accountId] != nil }
        )
        guard synchronizedSelection != selection else { return }
        synchronizedSelection = selection
        let snapshots = selection.preferredRemoteByLocalAccountID.merging(selection.sharedSnapshots) { _, shared in shared }
        synchronizedQuotas = Dictionary(uniqueKeysWithValues: snapshots.map { id, selected in
            (id, selected.overlay(on: localCachedQuota(for: id), accountID: id))
        })
        var buckets: [SubscriptionHistoryKey: QuotaBucket] = [:]
        for (id, quota) in synchronizedQuotas {
            for bucket in quota.buckets { buckets[.init(accountId: id, bucketId: bucket.id)] = bucket }
        }
        synchronizedBuckets = buckets
        let updated = lastSuccessByAccount.mapValues(\.queriedAt)
            .merging(snapshots.mapValues(\.fetchedAt)) { _, selected in selected }
        if lastUpdatedByAccount != updated { lastUpdatedByAccount = updated }
        deviceSyncQuotaRevision &+= 1
    }

    public func applyDeviceSyncActivity(_ activity: [ToolType: QuotaActivityContext]) {
        guard synchronizedActivity != activity else { return }
        synchronizedActivity = activity
        if !synchronizedSelection.sharedSnapshots.isEmpty { deviceSyncQuotaRevision &+= 1 }
    }

    public func selectedSyncSnapshot(for accountID: String) -> DeviceSyncQuotaSnapshot? {
        synchronizedSelection.sharedSnapshots[accountID] ?? synchronizedSelection.preferredRemoteByLocalAccountID[accountID]
    }

    /// Opening a provider page should refresh both missing and stale cache.
    /// Previously any cache entry — even one from months ago — suppressed the
    /// page refresh indefinitely.
    public func needsRefresh(
        accountId: String,
        now: Date = Date(),
        maxAge: TimeInterval
    ) -> Bool {
        guard let cached = lastSuccessByAccount[accountId] else { return true }
        if cached.buckets.contains(where: { bucket in
            bucket.resetAt.map { $0 <= now } ?? false
        }) {
            return true
        }
        return now.timeIntervalSince(cached.queriedAt) >= max(0, maxAge)
    }

    public func clear(accountId: String) {
        clearedSyncAccounts.insert(accountId)
        if inFlightAccountIds.contains(accountId) { clearedDuringFetch.insert(accountId) }
        if !quotaAccountSubjectsReady {
            startupSubjectChanges[accountId] = .switchedOrCleared
        }
        subjects.removeValue(forKey: accountId)
        subjectStore?.save(nil, for: accountId)
        lastSuccessByAccount.removeValue(forKey: accountId)
        if selectedSyncSnapshot(for: accountId) != nil { updateVisibleSyncQuota() }
        lastErrorByAccount.removeValue(forKey: accountId)
        lastUpdatedByAccount.removeValue(forKey: accountId)
        lastAttemptedByAccount.removeValue(forKey: accountId)
        capacityEvidenceRevision &+= 1
        // Through the writer so a coalesced write for this account cannot land
        // after the delete and resurrect the file.
        startPersistenceTask { [isolatedPersistence] in
            await (isolatedPersistence?.cache ?? .shared).delete(accountId: accountId)
        }
    }

    public func replaceBucket(_ bucket: QuotaBucket, for accountId: String) {
        guard var quota = lastSuccessByAccount[accountId] else { return }
        quota.buckets.removeAll { $0.id == bucket.id }
        quota.buckets.append(bucket)
        quota.queriedAt = Date()
        store(success: quota)
    }

    /// Grid the forecast clock is snapped to.
    ///
    /// The forecast answers "how much will be left when this refills" — a
    /// question whose answer cannot move measurably in five minutes, and whose
    /// cheapest input (`bucket.usedPercent`) only changes when a refresh
    /// lands. Countdown labels, run-out ETAs, and the reset strings keep their
    /// own clocks and are not affected by this.
    nonisolated public static let paceForecastClockQuantumSeconds: TimeInterval = 300

    /// The forecast clock for `now`, floored to the 5-minute grid.
    nonisolated public static func quantizedForecastClock(_ now: Date) -> Date {
        let quantum = paceForecastClockQuantumSeconds
        return Date(
            timeIntervalSince1970: (now.timeIntervalSince1970 / quantum).rounded(.down) * quantum
        )
    }

    /// Personal pace forecast for one bucket, memoised per data generation.
    ///
    /// Local forecasts floor `now` to a 5-minute grid. Shared forecasts use
    /// the timestamp of the selected snapshot and a UTC activity profile.
    /// Wall time only gates expiry for a shared snapshot.
    ///
    /// For local forecasts, the grid replaces per-surface clocks.
    /// Every render surface used to hand this a clock of its own — a per-row
    /// `TimelineView(.periodic(from: .now, by: 30))` re-anchors on every body
    /// pass, `StatusItemController` passed a fresh `Date()` per menu-bar
    /// render, `MCPController` omitted the parameter entirely — so no two asks
    /// ever agreed and the memo below never hit. Snapping the clock here fixes
    /// all of them at once without a call-site change, and the forecast is not
    /// a value that can move meaningfully inside one grid step. The one
    /// exception is the reset boundary: if flooring would step back across
    /// `bucket.resetAt` the exact `now` is used, so "this window is over"
    /// still happens at the second it happens.
    ///
    /// The memo is keyed on the *exact* remaining inputs, so a hit is provably
    /// the same pure-function call and behaviour cannot drift. It is evicted
    /// by data generation rather than by age: a refresh replaces the
    /// observation and cycle arrays wholesale, so entries from the previous
    /// generation can never match again and are dropped in one go — which also
    /// stops them retaining thousands of points per bucket.
    public func paceForecast(
        accountId: String,
        bucket: QuotaBucket,
        activityHeatmap: UsageHeatmap? = nil,
        dailyActivity: [DailyCostPoint] = [],
        now: Date = Date(),
        allowsPostResetGrace: Bool = false
    ) -> QuotaPaceForecast? {
        let key = SubscriptionHistoryKey(accountId: accountId, bucketId: bucket.id)
        let shared = synchronizedSelection.sharedSnapshots[accountId]
        let bucket = synchronizedBuckets[key] ?? bucket
        let evidence = shared.map { _ in synchronizedSelection.forecastEvidence[key] ?? .empty }
        let observations = evidence?.observations ?? observationsByAccountBucket[key] ?? []
        let cycles = evidence?.cycles ?? historyByAccountBucket[key] ?? []
        let context = shared.map { synchronizedActivity[$0.tool] ?? .empty }
            ?? QuotaActivityContext(heatmap: activityHeatmap, dailyActivity: dailyActivity)
        let calendar = shared == nil ? Calendar.current : QuotaActivityContext.synchronizedCalendar
        if shared != nil, let resetAt = bucket.resetAt,
           QuotaWindowEvaluation.date(resetAt: resetAt, now: now, allowsPostResetGrace: allowsPostResetGrace) == nil {
            return nil
        }
        // Shared inputs describe the same point-in-time read on every peer.
        // Wall time still expires a window, but never changes its prediction.
        let floored = Self.quantizedForecastClock(now)
        let clock = shared?.fetchedAt ?? {
            guard let resetAt = bucket.resetAt else { return floored }
            return (resetAt > floored && resetAt <= now) ? now : floored
        }()
        let memoKey = PaceForecastMemoKey(now: clock, calendar: calendar, allowsPostResetGrace: allowsPostResetGrace)

        if var generation = paceForecastMemo[key] {
            if generation.matchesData(
                bucket: bucket,
                observations: observations,
                cycles: cycles,
                heatmap: context.heatmap,
                dailyActivity: context.dailyActivity
            ) {
                if let hit = generation.results[memoKey] { return hit }
                let result = QuotaPaceForecast.compute(
                    bucket: bucket,
                    observations: observations,
                    cycles: cycles,
                    activityHeatmap: context.heatmap,
                    dailyActivity: context.dailyActivity,
                    now: clock,
                    calendar: calendar,
                    allowsPostResetGrace: allowsPostResetGrace
                )
                generation.record(memoKey, result: result)
                paceForecastMemo[key] = generation
                return result
            }
        }

        let result = QuotaPaceForecast.compute(
            bucket: bucket,
            observations: observations,
            cycles: cycles,
            activityHeatmap: context.heatmap,
            dailyActivity: context.dailyActivity,
            now: clock,
            calendar: calendar,
            allowsPostResetGrace: allowsPostResetGrace
        )
        var generation = PaceForecastMemo(
            bucket: bucket,
            observations: observations,
            cycles: cycles,
            heatmap: context.heatmap,
            dailyActivity: context.dailyActivity
        )
        generation.record(memoKey, result: result)
        paceForecastMemo[key] = generation
        return result
    }

    private struct PaceForecastMemoKey: Hashable {
        let now: Date
        let calendar: Calendar
        let allowsPostResetGrace: Bool
    }

    /// One data generation's worth of memoised forecasts for one bucket.
    private struct PaceForecastMemo {
        let bucket: QuotaBucket
        let observations: [FillTimelinePoint]
        let cycles: [SubscriptionWindowSample]
        let heatmap: UsageHeatmap?
        let dailyActivity: [DailyCostPoint]
        /// Keyed by clock and grace flag. Held alongside `order` so the
        /// oldest entry can be evicted without sorting.
        private(set) var results: [PaceForecastMemoKey: QuotaPaceForecast?] = [:]
        private var order: [PaceForecastMemoKey] = []

        init(
            bucket: QuotaBucket,
            observations: [FillTimelinePoint],
            cycles: [SubscriptionWindowSample],
            heatmap: UsageHeatmap?,
            dailyActivity: [DailyCostPoint]
        ) {
            self.bucket = bucket
            self.observations = observations
            self.cycles = cycles
            self.heatmap = heatmap
            self.dailyActivity = dailyActivity
        }

        mutating func record(_ memoKey: PaceForecastMemoKey, result: QuotaPaceForecast?) {
            if results.updateValue(result, forKey: memoKey) == nil {
                order.append(memoKey)
            }
            while order.count > Self.limit {
                let evicted = order.removeFirst()
                results.removeValue(forKey: evicted)
            }
        }

        /// Distinct clocks retained per bucket per data generation. Generous
        /// because the surfaces no longer evict each other: the popover, the
        /// Workbench, every mini window, the status item, and the MCP server
        /// all land on the same 5-minute grid, and the two
        /// `allowsPostResetGrace` variants plus a reset-boundary exact clock
        /// are the only spread left.
        static let limit = 16

        /// One data generation: the inputs a refresh replaces wholesale.
        /// Array `==` short-circuits on buffer identity, so the usual answer
        /// costs a few pointer comparisons.
        func matchesData(
            bucket: QuotaBucket,
            observations: [FillTimelinePoint],
            cycles: [SubscriptionWindowSample],
            heatmap: UsageHeatmap?,
            dailyActivity: [DailyCostPoint]
        ) -> Bool {
            self.bucket == bucket
                && self.observations == observations
                && self.cycles == cycles
                && self.heatmap == heatmap
                && self.dailyActivity == dailyActivity
        }
    }

    private var paceForecastMemo: [SubscriptionHistoryKey: PaceForecastMemo] = [:]

    /// The picker's explicit "forget": drop one discovered field from the
    /// registry and persist. The caller removes its own references
    /// (selections, labels) — this only owns the registry file.
    public func forgetDiscoveredField(id: String) {
        var registry = fieldRegistry
        guard registry.forget(id: id) else { return }
        fieldRegistry = registry
        try? VibeBarLocalStore.writeJSON(registry, to: paths.quotaFieldRegistryURL, base: paths.base)
    }

    // MARK: - Reading identity

    private func restoreSubjects(_ loaded: [String: QuotaAccountSubject], cachedReadingIDs: [String: UUID]) {
        let now = Date()
        let retention = retentionProvider()
        for (id, var subject) in loaded {
            let coherent = cachedReadingIDs[id] == subject.latestReadingID
            // An interrupted write is also a break in the evidence chain.
            // The mailbox can still recognize an older writer tag.
            if !coherent { subject.intervals = [] }
            switch startupSubjectChanges[id] {
            case .switchedOrCleared:
                continue
            case .reading(let firstTrustedSample, let readingID):
                if var current = subjects[id] {
                    // The fresh reading owns the binding. Adopt earlier history
                    // only if it belongs to the same uninterrupted subject.
                    guard coherent, current.email == subject.email else { continue }
                    if let last = subject.intervals.last, let first = current.intervals.first,
                       subject.readingID == subject.latestReadingID, first.lowerBound == firstTrustedSample,
                       last.upperBound <= first.lowerBound {
                        subject.intervals.removeLast()
                        current.intervals[0] = last.lowerBound...first.upperBound
                    }
                    current.intervals = subject.intervals + current.intervals
                    subject = current
                } else {
                    subject.latestReadingID = readingID
                }
            case nil:
                break
            }
            subject.prune(retentionDays: retention, now: now)
            if subject != (subjects[id] ?? loaded[id]) {
                subjectStore?.save(subject, for: id)
            }
            subjects[id] = subject
        }
        startupSubjectChanges.removeAll()
        quotaAccountSubjectsReady = true
    }

    @discardableResult
    func storeReading(_ quota: AccountQuota, isMock: Bool = false, now: Date = Date()) -> AccountQuota {
        // Gemini Web and mock readings do not supply a trusted mailbox.
        let email = isMock || quota.tool == .gemini ? nil : QuotaAccountSubject.normalizedEmail(quota.email)
        // Use the representation the fill store round-trips through SQLite.
        let sampledAt = Date(timeIntervalSince1970: now.timeIntervalSince1970)
        var quota = quota
        let readingID = UUID()
        quota.readingID = readingID
        let id = quota.accountId
        let previous = subjects[id]
        var subject = previous
        if let email {
            var intervals = previous?.email == email ? previous?.intervals ?? [] : []
            if let last = intervals.last, previous?.readingID == previous?.latestReadingID,
               sampledAt >= last.upperBound {
                intervals[intervals.count - 1] = last.lowerBound...sampledAt
            } else {
                intervals.append(sampledAt...sampledAt)
            }
            subject = .init(email: email, readingID: readingID, latestReadingID: readingID, intervals: intervals)
        } else {
            subject?.latestReadingID = readingID
        }
        if !quotaAccountSubjectsReady {
            if let email, let previous, email != previous.email {
                startupSubjectChanges[id] = .switchedOrCleared
            } else {
                switch startupSubjectChanges[id] {
                case nil:
                    startupSubjectChanges[id] = .reading(firstTrustedSample: email.map { _ in sampledAt },
                                                         latestReadingID: readingID)
                case .reading(let firstTrustedSample, _):
                    startupSubjectChanges[id] = .reading(firstTrustedSample: firstTrustedSample, latestReadingID: readingID)
                case .switchedOrCleared:
                    break
                }
            }
        }
        subject?.prune(retentionDays: retentionProvider(), now: sampledAt)
        if subject != previous {
            subjects[id] = subject
            subjectStore?.save(subject, for: id)
        }
        store(success: quota, now: sampledAt)
        return quota
    }

    // MARK: - Private

    private func store(success: AccountQuota, now: Date = Date()) {
        let restored = clearedSyncAccounts.remove(success.accountId) != nil
        lastSuccessByAccount[success.accountId] = success
        if restored || selectedSyncSnapshot(for: success.accountId) != nil { updateVisibleSyncQuota() }
        lastErrorByAccount.removeValue(forKey: success.accountId)
        lastUpdatedByAccount[success.accountId] = selectedSyncSnapshot(for: success.accountId)?.fetchedAt ?? success.queriedAt
        lastAttemptedByAccount[success.accountId] = now

        // Mock-mode buckets must not be remembered as real discoveries.
        if !mockProvider(), ToolType.dedicatedCardProviders.contains(success.tool) {
            var registry = fieldRegistry
            var changed = registry.record(tool: success.tool, buckets: success.buckets, now: now)
            if let keep = registryKeepProvider?() {
                changed = registry.prune(
                    tool: success.tool,
                    liveBucketIds: Set(success.buckets.map(\.id)),
                    keeping: keep
                ) || changed
            }
            if changed {
                fieldRegistry = registry
                try? VibeBarLocalStore.writeJSON(registry, to: paths.quotaFieldRegistryURL, base: paths.base)
            }
        }

        // Store both the point observations used by the personal forecast and
        // the inferred completed cycles used by reset history. Both paths
        // retain every bucket, including model-scoped limits.
        let retention = retentionProvider()
        let quota = success
        startPersistenceTask { [weak self, isolatedPersistence] in
            // Every step below is deliberately actor work rather than main-actor
            // work: the cache write is an encode plus an atomic file write, and
            // the two stores parse and prune their whole file.
            await (isolatedPersistence?.cache ?? .shared).save(quota)
            await (isolatedPersistence?.fill ?? .shared).observe(quota, now: now, retentionDays: retention)
            await (isolatedPersistence?.history ?? .shared).observe(quota, now: now, retentionDays: retention)
            await self?.refreshObservations(for: quota)
            await self?.refreshSubscriptionHistory(for: quota)
            self?.capacityEvidenceRevision &+= 1
            // Runs last so the forecast sees the observation this very refresh
            // just recorded. Refresh-time only — the history chart must never
            // pay for a forecast at render time.
            await self?.recordForecastObservations(for: quota, retentionDays: retention)
        }
    }

    private func startPersistenceTask(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { [weak self] in
            await operation()
            self?.persistenceTasks.removeValue(forKey: id)
        }
        persistenceTasks[id] = task
    }

    /// Drain persistence and release SQLite handles before removing the isolated home.
    func finishPersistence() async {
        guard let isolatedPersistence else { return }
        while let task = persistenceTasks.values.first {
            await task.value
        }
        await subjectStore?.flush()
        await isolatedPersistence.cache.flushPendingWrites()
        await isolatedPersistence.history.flushPendingWrites()
        await isolatedPersistence.fill.close()
        await isolatedPersistence.forecast.close()
    }

    /// Snapshot the pace forecast for every bucket that has one, so the history
    /// chart can later draw what was predicted instead of re-deriving it with
    /// hindsight. Buckets without enough information to forecast are skipped
    /// rather than recorded as zero.
    private func recordForecastObservations(
        for quota: AccountQuota,
        retentionDays: Int,
        now: Date = Date()
    ) async {
        let shared = synchronizedSelection.sharedSnapshots[quota.accountId]
        let quota = shared == nil ? quota : synchronizedQuotas[quota.accountId] ?? quota
        let context = shared.map { synchronizedActivity[$0.tool] ?? .empty }
            ?? activityContextProvider?(quota.tool) ?? .empty
        let inputs = quota.buckets.compactMap { bucket -> ForecastInput? in
            if shared != nil, let resetAt = bucket.resetAt, resetAt <= now { return nil }
            let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
            let evidence = shared.map { _ in synchronizedSelection.forecastEvidence[key] ?? .empty }
            return ForecastInput(
                bucket: bucket,
                observations: evidence?.observations ?? observationsByAccountBucket[key] ?? [],
                cycles: evidence?.cycles ?? historyByAccountBucket[key] ?? []
            )
        }
        // Snapshot the inputs here, blend them there: the forecast is pure value
        // math, but it is a full blend per bucket over every stored observation,
        // and a thirty-bucket account paid for all of it on the main actor while
        // the popover was trying to draw.
        let calendar = shared == nil ? Calendar.current : QuotaActivityContext.synchronizedCalendar
        let clock = shared?.fetchedAt ?? now
        let observations = await Task.detached(priority: .utility) {
            Self.forecastObservations(inputs: inputs, context: context, now: clock, calendar: calendar)
        }.value
        guard !observations.isEmpty else { return }
        await forecastStore.observe(
            observations,
            accountId: quota.accountId,
            tool: quota.tool,
            now: now,
            retentionDays: retentionDays
        )
    }

    /// One bucket's forecast inputs, snapshotted from main-actor state so the
    /// blend itself can run off it.
    private struct ForecastInput: Sendable {
        let bucket: QuotaBucket
        let observations: [FillTimelinePoint]
        let cycles: [SubscriptionWindowSample]
    }

    private nonisolated static func forecastObservations(
        inputs: [ForecastInput],
        context: QuotaActivityContext,
        now: Date,
        calendar: Calendar
    ) -> [BucketForecastObservation] {
        inputs.compactMap { input in
            guard let forecast = QuotaPaceForecast.compute(
                bucket: input.bucket,
                observations: input.observations,
                cycles: input.cycles,
                activityHeatmap: context.heatmap,
                dailyActivity: context.dailyActivity,
                now: now,
                calendar: calendar
            ) else { return nil }
            return BucketForecastObservation(bucket: input.bucket, forecast: forecast)
        }
    }

    private func applyInitialObservations(_ points: [FillTimelinePoint]) {
        var grouped: [SubscriptionHistoryKey: [FillTimelinePoint]] = [:]
        for point in points {
            let key = SubscriptionHistoryKey(accountId: point.accountId, bucketId: point.bucketId)
            grouped[key, default: []].append(point)
        }
        observationsByAccountBucket = grouped.mapValues { $0.sorted { $0.sampledAt < $1.sampledAt } }
    }

    /// Republish every bucket's observation lane for one account.
    ///
    /// Gathering across the single `await` and applying the result in one
    /// assignment is load-bearing, not tidiness: this dictionary is
    /// `@Published`, and the previous shape — one store round trip and one
    /// assignment per bucket — put every bucket in its own main-actor tick.
    /// A Claude account with thirty buckets therefore re-rendered the whole
    /// popover thirty times per refresh, and the all-providers history card
    /// re-segmented every lane on each of them.
    private func refreshObservations(for quota: AccountQuota) async {
        let bucketIds = quota.buckets.map(\.id)
        guard !bucketIds.isEmpty else { return }
        let grouped = await fillStore.points(
            accountId: quota.accountId,
            bucketIds: bucketIds
        )
        var updated = observationsByAccountBucket
        for bucketId in bucketIds {
            let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucketId)
            updated[key] = grouped[bucketId] ?? []
        }
        observationsByAccountBucket = updated
    }

    private func applyInitialSubscriptionHistory(_ samples: [SubscriptionWindowSample]) {
        var grouped: [SubscriptionHistoryKey: [SubscriptionWindowSample]] = [:]
        for sample in samples {
            let key = SubscriptionHistoryKey(accountId: sample.accountId, bucketId: sample.bucketId)
            grouped[key, default: []].append(sample)
        }
        for key in grouped.keys {
            grouped[key]?.sort { $0.windowEnd > $1.windowEnd }
        }
        historyByAccountBucket = grouped
    }

    /// Republish every bucket's cycle history for one account.
    ///
    /// One actor hop, for the same reason as `refreshObservations`. The
    /// previous shape awaited `SubscriptionHistoryStore.samples` once per
    /// bucket, and each of those calls filters and sorts the whole stored
    /// sample list — a thirty-bucket account paid for thirty suspensions and
    /// thirty full scans per refresh. `allSamples()` is the same file read
    /// once; the grouping and the newest-first order are the store's own
    /// (`completedAt ?? lastSeenAt`), reproduced here so nothing downstream
    /// sees a different order than it used to.
    /// Publishes only on change: every refresh lands here, and an equal
    /// assignment would still re-render every card that reads the record.
    private func reloadResetCredits() async {
        let redemptions = await historyStore.allRedemptions()
        let grants = await historyStore.allResetCreditGrants()
        if redemptions != resetRedemptions { resetRedemptions = redemptions }
        if grants != resetCreditGrants { resetCreditGrants = grants }
        let ledger = ResetCreditLedgerEntry.ledger(redemptions: redemptions, grants: grants)
        if ledger != resetCreditLedger {
            resetCreditLedger = ledger
            resetCreditSummary = ResetCreditLedgerSummary.summaries(ledger)
        }
    }

    private func refreshSubscriptionHistory(for quota: AccountQuota) async {
        let bucketIds = Set(quota.buckets.map(\.id))
        guard !bucketIds.isEmpty else { return }
        let all = await historyStore.allSamples()
        await reloadResetCredits()
        featureResetHistory = await historyStore.allFeatureResets()
        var grouped: [String: [SubscriptionWindowSample]] = [:]
        for sample in all
        where sample.accountId == quota.accountId && bucketIds.contains(sample.bucketId) {
            grouped[sample.bucketId, default: []].append(sample)
        }
        for bucketId in grouped.keys {
            grouped[bucketId]?.sort { Self.sampleSortDate($0) > Self.sampleSortDate($1) }
        }
        // Same one-publish rule as `refreshObservations`.
        var merged = historyByAccountBucket
        for bucketId in bucketIds {
            let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucketId)
            merged[key] = grouped[bucketId] ?? []
        }
        historyByAccountBucket = merged
    }

    /// The store's own sort key for a cycle, mirrored so the batched read
    /// above orders exactly like `SubscriptionHistoryStore.samples` did.
    private nonisolated static func sampleSortDate(_ sample: SubscriptionWindowSample) -> Date {
        sample.completedAt ?? sample.lastSeenAt
    }

    private func store(error: QuotaError, for account: AccountIdentity, now: Date = Date()) {
        // A failed refresh is an attempt, never an update: `lastUpdated` must
        // keep pointing at the snapshot the UI is actually drawing, otherwise
        // the freshness label ages from the failure instead of from the data.
        lastAttemptedByAccount[account.id] = now
        if error.isCredentialState,
           let cached = lastSuccessByAccount[account.id],
           cached.hasUsageData,
           now.timeIntervalSince(cached.queriedAt) < Self.credentialFallbackMaxAge {
            lastErrorByAccount.removeValue(forKey: account.id)
            return
        }
        lastErrorByAccount[account.id] = error
    }

    private func cachedOrEmpty(for account: AccountIdentity, error: QuotaError) -> AccountQuota {
        if var cached = lastSuccessByAccount[account.id] {
            if error.isCredentialState,
               cached.hasUsageData,
               Date().timeIntervalSince(cached.queriedAt) < Self.credentialFallbackMaxAge {
                cached.error = nil
                return cached
            }
            cached.error = error
            return cached
        }
        return AccountQuota(
            accountId: account.id,
            tool: account.tool,
            buckets: [],
            plan: account.plan,
            email: account.email,
            queriedAt: Date(),
            error: error
        )
    }
}

private enum QuotaAdapterFetchResult: Sendable {
    case success(AccountQuota)
    case failure(QuotaError)
}

private final class QuotaFetchCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                if finished { return true }
                waiters.append(continuation)
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func finish() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !finished else { return [] }
            finished = true
            let pending = waiters
            waiters = []
            return pending
        }
        for waiter in pending { waiter.resume() }
    }
}
