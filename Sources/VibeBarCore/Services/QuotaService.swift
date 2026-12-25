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
    @Published public private(set) var historyByAccountBucket: [SubscriptionHistoryKey: [SubscriptionWindowSample]] = [:] {
        didSet { resetJournalRevision &+= 1 }
    }
    @Published public private(set) var resetRedemptions: [QuotaResetRedemption] = [] {
        didSet { resetJournalRevision &+= 1 }
    }
    /// Newest-first credit record (spent and received) per account id,
    /// derived whenever the store's credit lists change.
    @Published public private(set) var resetCreditLedger: [String: [ResetCreditLedgerEntry]] = [:]
    /// Used / received counts per account id, derived with the ledger so the
    /// Workbench record heads each account without counting while rendering.
    @Published public private(set) var resetCreditSummary: [String: ResetCreditLedgerSummary] = [:]
    /// Credits received, as stored. The reset journal lists them with their
    /// tool, which the per-account ledger does not carry.
    @Published public private(set) var resetCreditGrants: [QuotaResetRedemption] = [] {
        didSet { resetJournalRevision &+= 1 }
    }
    @Published public private(set) var featureResetHistory: [SubscriptionWindowSample] = [] {
        didSet { if oldValue != featureResetHistory { resetJournalRevision &+= 1 } }
    }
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
    private var settledCapacityReadings: [String: QuotaCapacityReading] = [:]

    /// Changes only when an input to the journal projection is published.
    public private(set) var resetJournalRevision = 0

    public func capacityEvidenceIsSettled(for quota: AccountQuota) -> Bool {
        settledCapacityReadings[quota.accountId] == QuotaCapacityReading(quota)
    }

    /// Deduplication only. Thresholds and expiry always use the actual reading.
    public func alertEpochs(_ quota: AccountQuota) -> [String: Date] {
        var epochs: [String: Date] = [:]
        for bucket in quota.buckets where !bucket.hasRollingReset { epochs[bucket.id] = bucket.resetAt }
        return epochs
    }

    public func redemptionStarts(_ quota: AccountQuota) -> [String: Date] {
        var starts: [String: Date] = [:]
        for bucket in quota.buckets {
            let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
            guard let end = bucket.resetAt, let cycles = historyByAccountBucket[key] else { continue }
            starts[bucket.id] = cycles.compactMap { cycle -> Date? in
                guard let details = cycle.resetDetails, cycle.creditRedemptionDate != nil,
                      SubscriptionHistoryStore.deadlinesMatch(end, details.previousResetAt),
                      SubscriptionHistoryStore.deadlinesMatch(end, details.nextResetAt) else { return nil }
                return cycle.completedAt
            }.max()
        }
        return starts
    }

    public func capacityCountingStart(for quota: AccountQuota, bucket: QuotaBucket,
                                      windowStart: Date) -> QuotaCapacityEstimator.CountingStart {
        let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
        if let open = historyByAccountBucket[key]?.first(where: { !$0.isCompleted }),
           open.estimatePaused == true || open.lastUsedPercent != bucket.usedPercent ||
           bucket.resetAt.map({ abs($0.timeIntervalSince(open.windowEnd)) >= 120 }) == true {
            // A raw deadline can already imply a new window to preflight
            // while the store still has its predecessor open. Withhold the
            // query until the numerator and denominator belong to one window.
            return .refillTimeUnknown
        }
        let sampled = sampledReadings[quota.accountId]
        let acceptedAt = sampled.flatMap { $0.id == quota.readingID ? $0.at : nil }
        let queriedAt = quota.queriedAt

        // This reading's observation and any cycle it closed carry the
        // acceptance timestamp. Count usage through the adapter's timestamp,
        // while letting that same reading supply the refill evidence.
        var observations = (observationsByAccountBucket[key] ?? []).filter {
            $0.sampledAt != queriedAt && $0.sampledAt != acceptedAt
        }
        observations.append(FillTimelinePoint(accountId: quota.accountId, tool: quota.tool, bucketId: bucket.id,
            slotStart: queriedAt, usedPercent: bucket.usedPercent, sampledAt: queriedAt,
            resetAt: bucket.resetAt, rawWindowSeconds: bucket.rawWindowSeconds))
        var cycles = historyByAccountBucket[key] ?? []
        for index in cycles.indices {
            guard let completedAt = cycles[index].completedAt, cycles[index].hasObservationGap != true,
                  let readingAt = cycles[index].resetDetails?.observedReadingAt
                    ?? (completedAt == acceptedAt ? queriedAt : nil),
                  readingAt != completedAt else { continue }
            cycles[index].completedAt = readingAt
            if cycles[index].resetDetails?.observedBefore == completedAt {
                cycles[index].resetDetails?.observedBefore = readingAt
            }
        }
        return QuotaCapacityEstimator.countingStart(accountId: quota.accountId, bucketId: bucket.id,
            windowStart: windowStart, now: queriedAt, observations: observations, cycles: cycles)
    }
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
    private let readingStore: QuotaAccountReadingStore
    private let persistQuotaSubjects: () -> Bool
    private let subjectLoadTimeout: Double
    private let subjectWriteUptime: () -> TimeInterval
    private var retrySubjectWriteAt: [String: TimeInterval] = [:]
    private var readingStateUnavailable = false
    private var subjects: [String: QuotaAccountSubject] = [:]
    private var readingStates: [String: QuotaAccountReadingState] = [:]
    private var didLoadSubjectState = false
    private var subjectLoadAccountIDs: Set<String> = []
    private var subjectLoadReadingIDs: [String: UUID]?
    private var subjectLoadTask: Task<Void, Never>?
    private var deferredSubjectClears: Set<String> = []
    private var sampledReadings: [String: (id: UUID, at: Date)] = [:]
    private var readingTaskIDs: [String: UUID] = [:]
    private var readingTasks: [String: Task<Void, Never>] = [:]
    private var subjectPersistenceGeneration: UInt64 = 0
    private var readingsWhileDisabled: Set<String> = []
    private var unresolvedVaultSubjects: Set<String> = []
    private var pendingSubjectClears: Set<String> = []
    private var restoredQuotaIDs: Set<String> = []
    public var quotaAccountSubjectsReady: Bool { persistQuotaSubjects() && subjectLoadTask == nil }
    private var persistenceTasks: [UUID: Task<Void, Never>] = [:]

    private struct IsolatedPersistence {
        let cache: QuotaCacheWriter
        let fill: UsageFillTimelineStore
        let history: SubscriptionHistoryStore
        let apiCreditHistory: APICreditForecastStore
        let forecast: UsageForecastTimelineStore

        init(paths: VibeBarLocalStore.QuotaPaths) {
            cache = QuotaCacheWriter(
                write: { try QuotaCacheStore.save($0, base: paths.base) },
                remove: { try QuotaCacheStore.delete(accountId: $0, base: paths.base) },
                sweepLeftovers: { QuotaCacheStore.sweepAtomicWriteLeftovers(in: paths.quotaDirectory) }
            )
            fill = UsageFillTimelineStore(fileURL: paths.fillTimelineDatabaseURL, legacyJSONURL: paths.fillTimelineURL)
            history = SubscriptionHistoryStore(fileURL: paths.subscriptionHistoryURL)
            apiCreditHistory = APICreditForecastStore(base: paths.base)
            forecast = UsageForecastTimelineStore(fileURL: paths.forecastTimelineDatabaseURL,
                                                  legacyJSONURL: paths.forecastTimelineURL)
        }
    }

    private var fillStore: UsageFillTimelineStore { isolatedPersistence?.fill ?? .shared }
    private var historyStore: SubscriptionHistoryStore { isolatedPersistence?.history ?? .shared }
    private var forecastStore: UsageForecastTimelineStore { isolatedPersistence?.forecast ?? .shared }

    private let adapters: [ToolType: any QuotaAdapter]
    let exitRegionGuard: ExitRegionGuard
    private let mockProvider: () -> Bool
    private let pollInterval: () -> Int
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
        pollInterval: @escaping () -> Int = { 300 },
        retentionProvider: @escaping () -> Int = { CostDataSettings.defaultRetentionDays },
        initialAccountIds: [String] = [],
        initialSubjectAccountIDs: [String]? = nil,
        refreshTimeoutSeconds: Double = QuotaService.defaultRefreshTimeoutSeconds,
        homeDirectory: String? = nil,
        persistQuotaSubjects: @escaping () -> Bool = { false },
        exitRegionGuard: ExitRegionGuard = .shared
    ) {
        self.init(adapters: adapters, mockProvider: mockProvider, pollInterval: pollInterval, retentionProvider: retentionProvider,
                  initialAccountIds: initialAccountIds, initialSubjectAccountIDs: initialSubjectAccountIDs,
                  refreshTimeoutSeconds: refreshTimeoutSeconds,
                  homeDirectory: homeDirectory, subjectStore: homeDirectory == nil ? .vault : nil,
                  persistQuotaSubjects: persistQuotaSubjects, exitRegionGuard: exitRegionGuard)
    }

    init(
        adapters: [ToolType: any QuotaAdapter],
        mockProvider: @escaping () -> Bool,
        pollInterval: @escaping () -> Int = { 300 },
        retentionProvider: @escaping () -> Int = { CostDataSettings.defaultRetentionDays },
        initialAccountIds: [String] = [],
        initialSubjectAccountIDs: [String]? = nil,
        refreshTimeoutSeconds: Double = QuotaService.defaultRefreshTimeoutSeconds,
        homeDirectory: String? = nil,
        subjectStore: QuotaAccountSubjectStore?,
        persistQuotaSubjects: @escaping () -> Bool = { false },
        subjectLoadTimeout: Double = 10,
        subjectWriteUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        exitRegionGuard: ExitRegionGuard = .shared,
        writeReadingState: @escaping @Sendable (QuotaAccountReadingStore.States, URL, URL) throws -> Void = {
            try VibeBarLocalStore.writeJSON($0, to: $1, base: $2)
        }
    ) {
        self.subjectStore = subjectStore
        self.persistQuotaSubjects = persistQuotaSubjects
        self.subjectLoadTimeout = subjectLoadTimeout
        self.subjectWriteUptime = subjectWriteUptime
        self.adapters = adapters
        self.exitRegionGuard = exitRegionGuard
        self.mockProvider = mockProvider
        self.pollInterval = pollInterval
        self.retentionProvider = retentionProvider
        self.refreshTimeoutSeconds = max(0.01, refreshTimeoutSeconds)
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory ?? RealHomeDirectory.path)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        self.paths = paths
        readingStore = .init(paths: paths, write: writeReadingState)
        if homeDirectory != nil {
            try? VibeBarLocalStore.ensureDirectory(base)
            self.isolatedPersistence = IsolatedPersistence(paths: paths)
        } else {
            self.isolatedPersistence = nil
        }
        let cached = QuotaCacheStore.loadAll(accountIds: initialAccountIds, base: base).filter { _, quota in
            // Earlier builds wrote DeepSeek cache timestamps without the wallet.
            quota.tool != .deepSeek || quota.hasUsageData
        }
        for quota in cached.values { QuotaAmountText.prepare(quota) }
        self.lastSuccessByAccount = cached
        restoredQuotaIDs = Set(cached.keys)
        self.readingsWhileDisabled = Set(cached.values.filter(\.breaksSubjectContinuity).map(\.accountId))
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

        if persistQuotaSubjects() { loadSubjects(accountIDs: initialSubjectAccountIDs ?? initialAccountIds) }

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
            self?.featureResetHistory = await history.allFeatureResets().filter { !RetiredQuotaProviders.contains($0.tool) }
            self?.settledCapacityReadings = cached.mapValues { .init($0) }
            self?.capacityEvidenceRevision &+= 1
        }
    }

    public static func makeDefault(
        mockProvider: @escaping () -> Bool,
        pollInterval: @escaping () -> Int = { 300 },
        retentionProvider: @escaping () -> Int = { CostDataSettings.defaultRetentionDays },
        initialAccountIds: [String] = [],
        initialSubjectAccountIDs: [String]? = nil,
        geminiWebFallback: (@Sendable (AccountIdentity, String) async throws -> AccountQuota)? = nil,
        persistQuotaSubjects: @escaping () -> Bool = { false }
    ) -> QuotaService {
        QuotaService(
            adapters: [
                .codex: CodexQuotaAdapter(),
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
                .deepSeek: DeepSeekQuotaAdapter(),
                .typeSafe: TypeSafeQuotaAdapter(),
                .warp: WarpQuotaAdapter()
            ],
            mockProvider: mockProvider,
            pollInterval: pollInterval, retentionProvider: retentionProvider,
            initialAccountIds: initialAccountIds,
            initialSubjectAccountIDs: initialSubjectAccountIDs,
            persistQuotaSubjects: persistQuotaSubjects
        )
    }

    /// Fetch quota for the given account. Stores the result (or error) and
    /// returns the new AccountQuota — which may be a cached previous success
    /// if the live call failed and we have prior data.
    @discardableResult
    public func refresh(_ account: AccountIdentity) async -> AccountQuota {
        guard !RetiredQuotaProviders.contains(account.tool) else {
            return AccountQuota(accountId: account.id, tool: account.tool, buckets: [], queriedAt: Date())
        }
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
            return storeReading(MockDataProvider.sampleQuota(for: account), identity: account, isMock: true)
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

        // Before the adapter, and outside its time budget: a refused account
        // must not reach the provider at all, sign-in refresh included.
        let decision = await exitRegionGuard.evaluate(.tool(account.tool))
        if clearedDuringFetch.contains(account.id) {
            return cachedOrEmpty(for: account, error: .noCredential)
        }
        if let error = decision.quotaError {
            SafeLog.net("\(account.tool.rawValue) refresh refused: \(error.logSafeMessage)")
            store(error: error, for: account)
            return cachedOrEmpty(for: account, error: error)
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
        if case .timedOut = outcome {
            timedOutAccountIds.insert(account.id)
            Task { @MainActor [weak self] in
                await completion.wait()
                self?.timedOutAccountIds.remove(account.id)
            }
        }
        if clearedDuringFetch.contains(account.id) {
            return cachedOrEmpty(for: account, error: .noCredential)
        }
        switch outcome {
        case .completed(.success(var quota)):
            let previous = lastSuccessByAccount[account.id]
            let previousState = readingStates[account.id]
            let previousSubject = subjects[account.id]
            let restoredEmail = if let readingID = previous?.readingID, previousState?.boundReadingID == readingID,
                                   previousState?.subjectID == previousSubject?.subjectID { previousSubject?.email }
                else { nil as String? }
            let oldEmail = QuotaAccountSubject.normalizedEmail(previous?.email) ?? restoredEmail
            let newEmail = QuotaAccountSubject.normalizedEmail(quota.email)
            // A cached window has no mailbox. A new identified reading must
            // not inherit it until the restored binding proves the account.
            let switched = newEmail != nil && oldEmail != newEmail
                && (oldEmail != nil || restoredQuotaIDs.contains(account.id))
            // Claude serves reset credits to the web session only. A refresh
            // answered by the Claude Code login cannot see them, which is not
            // the same as there being none.
            if quota.tool == .claude, !switched, quota.resetCredits == nil,
               let known = previous?.resetCredits {
                var carried = known.carriedForward(now: Date())
                if previous?.amountProviderScope != quota.amountProviderScope { carried.observation = nil }
                quota.resetCredits = carried
            }
            // The prepaid wallet is web-only too, and its own request can
            // fail while the usage windows refresh. Keep the last balance
            // under its own time, beside this refresh's reason. Another
            // mailbox's balance is never carried.
            if quota.tool == .claude, !switched {
                var previousExtras = previous?.providerExtras
                if previous?.amountProviderScope != quota.amountProviderScope {
                    previousExtras?.subscriptionCreditsObservedAt = nil
                }
                quota.providerExtras = ProviderExtras.keepingPrepaidReading(quota.providerExtras, previous: previousExtras)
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
            if quota.tool == .claude, !switched {
                quota.buckets = QuotaWindowStart.carryingUnstartedWindows(
                    current: quota.buckets,
                    previous: lastSuccessByAccount[account.id]?.buckets,
                    now: Date()
                )
            }
            if let credits = quota.apiCredits, credits.wallets.contains(where: { !$0.grants.isEmpty }) {
                let store = isolatedPersistence?.apiCreditHistory ?? APICreditForecastStore.shared
                await store.observe(credits)
                if clearedDuringFetch.contains(account.id) {
                    return cachedOrEmpty(for: account, error: .noCredential)
                }
            }
            return storeReading(quota, identity: account)
        case let .completed(.failure(qe)):
            SafeLog.net("\(account.tool.rawValue) refresh failed: \(qe.logSafeMessage)")
            store(error: qe, for: account)
            return cachedOrEmpty(for: account, error: qe)
        case .timedOut:
            let qe = QuotaError.network("timeout")
            SafeLog.net("\(account.tool.rawValue) refresh timed out")
            store(error: qe, for: account)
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
        let reading = lastSuccessByAccount[identity.id]
        let snapshot = reading?.removingExpiredGrants(at: Date())
        let untrimmedBuckets = reading?.buckets == snapshot?.buckets ? nil : reading?.buckets
        let subject = subjects[identity.id]
        let readingState = readingStates[identity.id]
        let loginEmail = QuotaAccountSubject.normalizedEmail(identity.email)
        let usesProviderID = !(identity.accountId ?? "").isEmpty
        let suppressEmail = !usesProviderID && (snapshot?.emailCoversAllBuckets == false ||
            snapshot?.readingID.map { $0 == readingState?.vaultUnavailableReadingID } == true)
        let portableEmail = if persistQuotaSubjects(), !usesProviderID, !suppressEmail, !readingsWhileDisabled.contains(identity.id), let subject, let readingState,
                              subject.subjectID == readingState.subjectID,
                              let readingID = snapshot?.readingID,
                              readingID == readingState.boundReadingID, readingID == readingState.latestReadingID {
            subject.email
        } else { nil as String? }
        let restrictLoginEvidence = readingStateUnavailable || readingState?.requiresLoginEvidenceBinding == true
            || snapshot?.requiresBindingForEmailTag == true
            || (loginEmail != nil && (subject.map { $0.email != loginEmail } ?? unresolvedVaultSubjects.contains(identity.id)))
        let intervals: [ClosedRange<Date>]? = if let portableEmail, portableEmail != loginEmail || restrictLoginEvidence {
            readingState?.intervals ?? []
        } else if !usesProviderID && (suppressEmail || restrictLoginEvidence || loginEmail == nil) {
            []
        } else { nil }
        var evidence: [String: DeviceSyncQuotaEvidence] = [:]
        for bucket in snapshot?.buckets ?? [] {
            let key = SubscriptionHistoryKey(accountId: identity.id, bucketId: bucket.id)
            evidence[bucket.id] = .init(observations: observationsByAccountBucket[key] ?? [],
                                        cycles: historyByAccountBucket[key] ?? [])
        }
        guard let settings, let snapshot else {
            return .init(identity: identity, snapshot: snapshot, evidence: evidence, portableEmail: portableEmail,
                         trustedIntervals: intervals, lastTrustedEmail: subject?.email, suppressEmailIdentity: suppressEmail,
                         untrimmedBuckets: untrimmedBuckets)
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
                     state: state, lastAttemptAt: lastAttemptedByAccount[identity.id], portableEmail: portableEmail,
                     trustedIntervals: intervals, lastTrustedEmail: subject?.email, suppressEmailIdentity: suppressEmail,
                     untrimmedBuckets: untrimmedBuckets)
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
            guard !RetiredQuotaProviders.contains(snapshot.tool), !clearedSyncAccounts.contains(id) else { return false }
            guard let local = lastSuccessByAccount[id] else { return true }
            if let readingID = incoming.boundReadingIDs[id], readingID != local.readingID { return false }
            return snapshot.fetchedAt.timeIntervalSince1970 >= floor(local.queriedAt.timeIntervalSince1970)
        }
        let shared = incoming.sharedSnapshots.filter { current($0.key, $0.value) }
        let selection = DeviceSyncQuotaSelection(
            localDevice: incoming.localDevice,
            preferredRemoteByLocalAccountID: incoming.preferredRemoteByLocalAccountID.filter { current($0.key, $0.value) },
            remoteOnly: incoming.remoteOnly.filter { !RetiredQuotaProviders.contains($0.tool) }, sharedSnapshots: shared,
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
            QuotaAmountText.prepare(quota)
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
        pendingSubjectClears.insert(accountId)
        restoredQuotaIDs.remove(accountId)
        let pendingSubject = subjectLoadTask
        enqueueReading(for: accountId) { [weak self] in
            await pendingSubject?.value
            guard let self else { return }
            await (self.isolatedPersistence?.cache ?? .shared).delete(accountId: accountId)
            self.sampledReadings.removeValue(forKey: accountId)
            defer { self.pendingSubjectClears.remove(accountId) }
            let subject = self.subjects.removeValue(forKey: accountId)
            let key = QuotaAccountReadingStore.key(accountId)
            let stored = await self.readingStore.snapshot()
            let existing = stored?[key]
            self.readingStates.removeValue(forKey: accountId)
            self.unresolvedVaultSubjects.remove(accountId)
            self.retrySubjectWriteAt.removeValue(forKey: accountId)
            guard stored == nil || subject != nil || existing?.subjectID != nil
                || existing?.pendingDeletion == true || self.deferredSubjectClears.contains(accountId) else { return }
            _ = await self.persistSubjectClear(for: accountId)
        }
        lastSuccessByAccount.removeValue(forKey: accountId)
        settledCapacityReadings.removeValue(forKey: accountId)
        if selectedSyncSnapshot(for: accountId) != nil { updateVisibleSyncQuota() }
        lastErrorByAccount.removeValue(forKey: accountId)
        lastUpdatedByAccount.removeValue(forKey: accountId)
        lastAttemptedByAccount.removeValue(forKey: accountId)
        capacityEvidenceRevision &+= 1

    }

    private func persistSubjectClear(for id: String) async -> Bool {
        guard let subjectStore else { return true }
        let key = QuotaAccountReadingStore.key(id)
        var state = QuotaAccountReadingState(migrationDecided: true)
        state.pendingDeletion = true
        readingStates[id] = state
        do {
            try await readingStore.save(state, for: key)
        } catch {
            // Keep the intent in memory until a later operation can make
            // the tombstone durable. The vault has not been touched.
            deferredSubjectClears.insert(id)
            return false
        }
        deferredSubjectClears.remove(id)
        guard await subjectStore.save(nil, for: id) else { return false }
        state.pendingDeletion = nil
        try? await readingStore.save(state, for: key)
        readingStates[id] = state
        return true
    }

    public func quotaSubjectPersistenceChanged(enabled: Bool, accountIDs: [String]) {
        if enabled {
            if !didLoadSubjectState { loadSubjects(accountIDs: accountIDs) }
        } else {
            subjectPersistenceGeneration &+= 1
            for id in accountIDs where !readingsWhileDisabled.contains(id) {
                guard var quota = lastSuccessByAccount[id], let readingID = quota.readingID,
                      readingStates[id]?.boundReadingID == readingID || subjectLoadTask != nil else { continue }
                // A restart before the next raw reading must also see the
                // break, without changing the vault or reading-state file.
                quota.readingID = nil
                quota.breaksSubjectContinuity = true
                lastSuccessByAccount[id] = quota
                let cache = isolatedPersistence?.cache ?? .shared
                enqueueReading(for: id) { _ = await cache.saveImmediately(quota) }
            }
            readingsWhileDisabled.formUnion(lastSuccessByAccount.keys)
        }
    }

    public func readingID(for accountId: String) -> UUID? { lastSuccessByAccount[accountId]?.readingID }

    @discardableResult
    public func replaceBucket(_ bucket: QuotaBucket, for accountId: String, readingID: UUID?) -> Bool {
        guard var quota = lastSuccessByAccount[accountId], quota.readingID == readingID else { return false }
        quota.buckets.removeAll { $0.id == bucket.id }
        quota.buckets.append(bucket)
        quota.queriedAt = Date()
        store(success: quota, patchedBucket: bucket)
        return true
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

    private func loadSubjects(accountIDs: [String]) {
        subjectLoadAccountIDs.formUnion(accountIDs)
        guard let subjectStore, subjectLoadTask == nil, !subjectLoadAccountIDs.isEmpty else { return }
        let accountIDs = subjectLoadAccountIDs
        // While startup state is unreadable, a provider refresh may update
        // the live display. Keep the disk identities from the initial load.
        let cachedReadingIDs = subjectLoadReadingIDs ?? lastSuccessByAccount.compactMapValues(\.readingID)
        subjectLoadReadingIDs = cachedReadingIDs
        let generation = subjectPersistenceGeneration
        subjectLoadTask = Task { [weak self, readingStore, subjectLoadTimeout] in
            defer { self?.subjectLoadTask = nil }
            guard let stored = await readingStore.snapshot() else {
                self?.readingStateUnavailable = true
                return
            }
            let accounts = Set(accountIDs.filter { stored[QuotaAccountReadingStore.key($0)]?.subjectID != nil })
            let deletionKeys = Set(stored.filter { $0.value.pendingDeletion == true }.keys)
            let result = await AsyncTimeout.run(seconds: subjectLoadTimeout) {
                await subjectStore.load(accounts: accounts, deletionKeys: deletionKeys)
            }
            guard let self else { return }
            let loaded: [String: QuotaAccountSubject]?
            if case .completed(let values) = result { loaded = values } else { loaded = nil }
            if let loaded {
                for id in loaded.keys where deletionKeys.contains(QuotaAccountReadingStore.key(id)) {
                    let key = QuotaAccountReadingStore.key(id)
                    guard await readingStore.snapshot()?[key]?.pendingDeletion == true,
                          await subjectStore.save(nil, for: id) else { continue }
                    try? await readingStore.save(.init(migrationDecided: true), for: key)
                }
            }
            guard let currentStates = await readingStore.snapshot() else {
                self.readingStateUnavailable = true
                return
            }
            for id in accountIDs where !self.pendingSubjectClears.contains(id) && !self.deferredSubjectClears.contains(id) {
                guard var state = currentStates[QuotaAccountReadingStore.key(id)], state.pendingDeletion != true else { continue }
                if loaded == nil, state.subjectID != nil {
                    self.unresolvedVaultSubjects.insert(id)
                }
                let cacheMismatch = cachedReadingIDs[id] != state.latestReadingID
                let vaultMismatch = loaded != nil && loaded?[id]?.subjectID != state.subjectID
                if cacheMismatch || vaultMismatch {
                    state.intervals = []
                    state.boundReadingID = nil
                    state.migrationSample = nil
                    if self.persistQuotaSubjects(), (cacheMismatch || loaded != nil),
                       state != stored[QuotaAccountReadingStore.key(id)] {
                        try? await readingStore.save(state, for: QuotaAccountReadingStore.key(id))
                    }
                }
                // The cached gap marker is superseded once both stores confirm
                // that this reading already recorded the break.
                if !cacheMismatch, !vaultMismatch, state.migrationDecided,
                   generation == self.subjectPersistenceGeneration,
                   cachedReadingIDs[id] == self.lastSuccessByAccount[id]?.readingID {
                    self.readingsWhileDisabled.remove(id)
                }
                self.readingStates[id] = state
                self.subjects[id] = state.subjectID == nil ? nil : loaded?[id]
            }
            self.readingStateUnavailable = false
            self.didLoadSubjectState = true
            self.subjectLoadReadingIDs = nil
        }
    }

    private func recoverReadingState() async -> Bool {
        guard readingStateUnavailable else { return true }
        if !didLoadSubjectState {
            loadSubjects(accountIDs: [])
            await subjectLoadTask?.value
            return !readingStateUnavailable
        }
        guard await readingStore.snapshot() != nil else { return false }
        readingStateUnavailable = false
        return true
    }

    @discardableResult
    func storeReading(_ quota: AccountQuota, identity: AccountIdentity? = nil, isMock: Bool = false,
                      now: Date = Date()) -> AccountQuota {
        let sampledAt = Date(timeIntervalSince1970: now.timeIntervalSince1970)
        var quota = quota
        let readingID = UUID()
        quota.readingID = readingID
        let id = quota.accountId
        let canBind = quota.tool != .gemini && (identity?.accountId ?? "").isEmpty
        let enabled = persistQuotaSubjects()
        if canBind && enabled { subjectLoadAccountIDs.insert(id) }
        let generation = subjectPersistenceGeneration
        let login = QuotaAccountSubject.normalizedEmail(identity?.email)
        let email = isMock || !quota.emailCoversAllBuckets ? nil : QuotaAccountSubject.normalizedEmail(quota.email)
        quota.requiresBindingForEmailTag = canBind && login != nil && email != nil && email != login
        if canBind && !enabled { readingsWhileDisabled.insert(id) }
        quota.breaksSubjectContinuity = canBind && readingsWhileDisabled.contains(id)
        let pendingLoad = subjectLoadTask
        let precedingReadingID = lastSuccessByAccount[id]?.readingID
        restoredQuotaIDs.remove(id)
        let reading = quota
        store(success: quota, now: sampledAt, skipCacheWrite: canBind,
              persistBeforeSampling: { [weak self] in
            await pendingLoad?.value
            guard let self else { return false }
            if self.deferredSubjectClears.contains(id), !(await self.persistSubjectClear(for: id)) { return false }
            guard canBind else {
                guard self.readingStates[id] != nil else { return true }
                return await (self.isolatedPersistence?.cache ?? .shared).saveImmediately(reading)
            }
            guard enabled, generation == self.subjectPersistenceGeneration, self.persistQuotaSubjects() else {
                self.readingsWhileDisabled.insert(id)
                var disabledReading = reading
                disabledReading.breaksSubjectContinuity = true
                return await (self.isolatedPersistence?.cache ?? .shared).saveImmediately(disabledReading)
            }
            guard await self.recoverReadingState(),
                  generation == self.subjectPersistenceGeneration, self.persistQuotaSubjects() else { return false }
            let cache = self.isolatedPersistence?.cache ?? .shared
            let offGap = self.readingsWhileDisabled.contains(id)
            if let login, email == login, self.readingStates[id] == nil, !offGap {
                // Stable login-only accounts still use the existing throttle.
                await cache.save(reading)
                return true
            }
            // Write the matching cache before advancing reading state.
            guard await cache.saveImmediately(reading) else { return false }
            return await self.persistReading(id: id, readingID: readingID, email: email, login: login,
                                             sampledAt: sampledAt, precedingReadingID: precedingReadingID,
                                             offGap: offGap, generation: generation)
        })
        return quota
    }

    private func persistReading(id: String, readingID: UUID, email: String?, login: String?,
                                sampledAt: Date, precedingReadingID: UUID?, offGap: Bool, generation: UInt64) async -> Bool {
        guard let subjectStore else { return true }
        let key = QuotaAccountReadingStore.key(id)
        guard let stored = await readingStore.snapshot() else {
            readingStateUnavailable = true
            return false
        }
        var state: QuotaAccountReadingState
        if let liveState = readingStates[id] {
            state = liveState
        } else {
            let previousState = stored[key]
            state = .init(migrationDecided: previousState?.migrationDecided ?? false)
            state.pendingDeletion = previousState?.pendingDeletion
            state.requiresLoginEvidenceBinding = previousState?.requiresLoginEvidenceBinding
        }
        // Once a slot has carried a different mailbox, even its login mailbox
        // needs a fresh interval. Earlier local history is no longer attributable.
        if let login, email != nil,
           email != login || unresolvedVaultSubjects.contains(id) || (subjects[id] != nil && subjects[id]?.email != login) {
            state.requiresLoginEvidenceBinding = true
            state.migrationSample = nil
            state.migrationDecided = true
        }
        let mailbox = (email != login || state.requiresLoginEvidenceBinding == true) ? email : nil
        guard mailbox != nil || readingStates[id] != nil || login == nil || offGap else { return true }
        var lookupUnavailable = false
        if mailbox != nil, unresolvedVaultSubjects.contains(id) {
            if subjectWriteUptime() < retrySubjectWriteAt[id, default: 0] {
                lookupUnavailable = true
            } else {
                let result = await AsyncTimeout.run(seconds: subjectLoadTimeout) {
                    await subjectStore.load(accounts: [id])
                }
                if case .completed(let loaded?) = result {
                    unresolvedVaultSubjects.remove(id)
                    retrySubjectWriteAt.removeValue(forKey: id)
                    subjects[id] = loaded[id]
                    if state.subjectID != loaded[id]?.subjectID {
                        state.intervals = []
                        state.boundReadingID = nil
                        state.migrationSample = nil
                    }
                } else {
                    retrySubjectWriteAt[id] = subjectWriteUptime() + 600
                    lookupUnavailable = true
                }
            }
        }
        let previous = subjects[id]
        let wasOpen = state.boundReadingID != nil && state.boundReadingID == state.latestReadingID
            && state.latestReadingID == precedingReadingID
        if offGap {
            state.intervals = []
            state.boundReadingID = nil
            state.migrationSample = nil
            state.migrationDecided = true
        }
        var subject = previous
        var subjectUnavailable = lookupUnavailable
        if state.pendingDeletion == true {
            if await subjectStore.save(nil, for: id) {
                state.pendingDeletion = nil
            } else {
                subjectUnavailable = true
            }
        }
        if let mailbox, !subjectUnavailable {
            if previous?.email != mailbox || previous?.subjectID != state.subjectID {
                let sameMailbox = previous.flatMap { $0.email == mailbox ? $0 : nil }
                let replacement = sameMailbox ?? QuotaAccountSubject(email: mailbox, subjectID: UUID())
                if replacement != previous {
                    if subjectWriteUptime() < retrySubjectWriteAt[id, default: 0] {
                        subjectUnavailable = true
                    } else if !(await subjectStore.save(replacement, for: id)) {
                        retrySubjectWriteAt[id] = subjectWriteUptime() + 600
                        subjectUnavailable = true
                    }
                }
                if !subjectUnavailable {
                    retrySubjectWriteAt.removeValue(forKey: id)
                    subject = replacement
                    subjects[id] = replacement
                    state.intervals = []
                    state.subjectID = replacement.subjectID
                    state.migrationSample = state.migrationDecided ? nil : sampledAt
                    state.migrationDecided = true
                }
            }
            if !subjectUnavailable {
                if !offGap, subject == previous, wasOpen, let last = state.intervals.last, sampledAt >= last.upperBound {
                    state.intervals[state.intervals.count - 1] = last.lowerBound...sampledAt
                } else {
                    state.intervals.append(sampledAt...sampledAt)
                }
                state.boundReadingID = readingID
            }
        }
        state.vaultUnavailableReadingID = subjectUnavailable ? readingID : nil
        if subjectUnavailable { state.boundReadingID = nil }
        if (mailbox == nil || subjectUnavailable),
           !state.migrationDecided || (subjectUnavailable && state.subjectID == nil) {
            state.legacyBoundary = state.legacyBoundary ?? sampledAt
        }
        guard generation == subjectPersistenceGeneration, persistQuotaSubjects() else { return false }
        state.latestReadingID = readingID
        state.prune(retentionDays: retentionProvider(), now: sampledAt)
        do {
            try await readingStore.save(state, for: key)
            readingStates[id] = state
            if generation == subjectPersistenceGeneration { readingsWhileDisabled.remove(id) }
            return true
        } catch {
            downgradeReading(id, state: state)
            return false
        }
    }

    private func downgradeReading(_ id: String, state: QuotaAccountReadingState) {
        var state = state
        state.boundReadingID = nil
        state.intervals = []
        state.migrationSample = nil
        readingStates[id] = state
    }

    public func resolveQuotaSubjectContinuity(
        _ hasPublishedLane: @escaping (ToolType, String) async -> Bool?
    ) async {
        guard quotaAccountSubjectsReady, await recoverReadingState(), persistQuotaSubjects() else { return }
        for id in deferredSubjectClears where readingTasks[id] == nil {
            await enqueueReading(for: id) { [weak self] in
                _ = await self?.persistSubjectClear(for: id)
            }.value
        }
        // The writer snapshots legacy lanes before any forecast mutation.
        // An in-flight reading can finish its check on a subsequent pass.
        for (id, state) in readingStates where state.migrationSample != nil && readingTasks[id] == nil {
            guard let subject = subjects[id], let tool = lastSuccessByAccount[id]?.tool else { continue }
            guard let inherited = await hasPublishedLane(tool, subject.email), readingTasks[id] == nil else { continue }
            await enqueueReading(for: id) { [weak self] in
                guard let self, self.persistQuotaSubjects(), self.subjects[id] == subject,
                      var current = self.readingStates[id], let firstSample = current.migrationSample else { return }
                current.migrationSample = nil
                if inherited {
                    if let boundary = current.legacyBoundary, boundary <= firstSample {
                        // Earlier device-local samples open a gap before the
                        // new binding. Keep only the evidence before the gap.
                        let end = Date(timeIntervalSinceReferenceDate: boundary.timeIntervalSinceReferenceDate.nextDown)
                        current.intervals.insert(.distantPast...end, at: 0)
                    } else if let first = current.intervals.first, first.lowerBound == firstSample {
                        current.intervals[0] = .distantPast...first.upperBound
                    }
                    current.prune(retentionDays: self.retentionProvider(), now: Date())
                }
                do {
                    try await self.readingStore.save(current, for: QuotaAccountReadingStore.key(id))
                    self.readingStates[id] = current
                } catch {
                    self.downgradeReading(id, state: current)
                }
            }.value
        }
    }

    // MARK: - Private

    private func store(success: AccountQuota, now: Date = Date(), patchedBucket: QuotaBucket? = nil,
                       skipCacheWrite: Bool = false,
                       persistBeforeSampling: @escaping @MainActor () async -> Bool = { true }) {
        let restored = clearedSyncAccounts.remove(success.accountId) != nil
        QuotaAmountText.prepare(success)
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
        let poll = pollInterval()
        let quota = success
        enqueueReading(for: quota.accountId) { [weak self, isolatedPersistence] in
            // Every step below is deliberately actor work rather than main-actor
            // work: the cache write is an encode plus an atomic file write, and
            // the two stores parse and prune their whole file.
            if !skipCacheWrite { await (isolatedPersistence?.cache ?? .shared).save(quota) }
            guard await persistBeforeSampling(), let self else { return }

            var sampledQuota = quota
            let sampledAt: Date
            if let patchedBucket {
                // A patch enriches one accepted raw reading. Its sample
                // belongs to that reading's slot and trusted interval.
                guard let sampledReading = self.sampledReadings[quota.accountId],
                      sampledReading.id == quota.readingID else { return }
                sampledQuota.buckets = [patchedBucket]
                sampledQuota.resetCredits = nil
                sampledAt = sampledReading.at
            } else {
                sampledQuota.buckets = Self.samplingBuckets(for: quota)
                sampledAt = now
            }
            await (isolatedPersistence?.fill ?? .shared).observe(sampledQuota, now: sampledAt, retentionDays: retention)
            await (isolatedPersistence?.history ?? .shared).observe(sampledQuota, now: sampledAt, retentionDays: retention, pollSeconds: poll)
            if patchedBucket == nil {
                self.sampledReadings[quota.accountId] = quota.readingID.map { ($0, sampledAt) }
            }
            await self.refreshObservations(for: sampledQuota)
            await self.refreshSubscriptionHistory(for: sampledQuota)
            self.settledCapacityReadings[quota.accountId] = .init(quota)
            self.capacityEvidenceRevision &+= 1
            // Forecasts see the just-recorded sample. A patch uses the local
            // enriched bucket even if a shared snapshot is being displayed.
            await self.recordForecastObservations(
                for: sampledQuota,
                retentionDays: retention,
                now: patchedBucket == nil ? Date() : sampledAt,
                usesSharedQuota: patchedBucket == nil
            )
        }
    }

    @discardableResult
    private func enqueueReading(for accountID: String, _ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = readingTasks[accountID]
        let taskID = UUID()
        let task = Task { [weak self] in
            await previous?.value
            await operation()
            self?.persistenceTasks.removeValue(forKey: taskID)
            if self?.readingTaskIDs[accountID] == taskID {
                self?.readingTasks.removeValue(forKey: accountID)
                self?.readingTaskIDs.removeValue(forKey: accountID)
            }
        }
        readingTaskIDs[accountID] = taskID
        readingTasks[accountID] = task
        persistenceTasks[taskID] = task
        return task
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
        await subjectLoadTask?.value
        await isolatedPersistence.cache.flushPendingWrites()
        await isolatedPersistence.history.flushPendingWrites()
        await isolatedPersistence.history.closeReadingJournal()
        await isolatedPersistence.fill.close()
        await isolatedPersistence.forecast.close()
    }

    private static func samplingBuckets(for quota: AccountQuota) -> [QuotaBucket] {
        guard quota.tool == .claude else { return quota.buckets }
        // The provider's weekly Routines alias may be shown while the app
        // fetches the daily budget. Keep it out of the daily history lane.
        return quota.buckets.filter { $0.id != "daily_routines" || $0.shortLabel.contains("/") }
    }

    /// Snapshot the pace forecast for every bucket that has one, so the history
    /// chart can later draw what was predicted instead of re-deriving it with
    /// hindsight. Buckets without enough information to forecast are skipped
    /// rather than recorded as zero.
    private func recordForecastObservations(
        for quota: AccountQuota,
        retentionDays: Int,
        now: Date,
        usesSharedQuota: Bool
    ) async {
        let shared = usesSharedQuota ? synchronizedSelection.sharedSnapshots[quota.accountId] : nil
        let quota = shared == nil ? quota : synchronizedQuotas[quota.accountId] ?? quota
        let context = shared.map { synchronizedActivity[$0.tool] ?? .empty }
            ?? activityContextProvider?(quota.tool) ?? .empty
        let buckets = usesSharedQuota ? Self.samplingBuckets(for: quota) : quota.buckets
        let inputs = buckets.compactMap { bucket -> ForecastInput? in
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
        for point in points where !RetiredQuotaProviders.contains(point.tool) {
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

    private static func isPublishableHistorySample(_ sample: SubscriptionWindowSample) -> Bool {
        // A proven false boundary can outlive its neighbour on disk. Keep
        // that fragment recoverable without publishing it as a reset.
        !RetiredQuotaProviders.contains(sample.tool)
            && !AntigravityRefillEvidence.isUncorroboratedStoredRefill(sample)
    }

    private func applyInitialSubscriptionHistory(_ samples: [SubscriptionWindowSample]) {
        var grouped: [SubscriptionHistoryKey: [SubscriptionWindowSample]] = [:]
        for sample in samples where Self.isPublishableHistorySample(sample) {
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
        let redemptions = await historyStore.allRedemptions().filter { !RetiredQuotaProviders.contains($0.resolvedTool) }
        let grants = await historyStore.allResetCreditGrants().filter { !RetiredQuotaProviders.contains($0.resolvedTool) }
        if redemptions != resetRedemptions { resetRedemptions = redemptions }
        if grants != resetCreditGrants { resetCreditGrants = grants }
        let ledger = ResetCreditLedgerEntry.ledger(redemptions: redemptions, grants: grants)
        if ledger != resetCreditLedger {
            resetCreditLedger = ledger
            resetCreditSummary = ResetCreditLedgerSummary.summaries(ledger)
        }
    }

    private func refreshSubscriptionHistory(for quota: AccountQuota) async {
        var bucketIds = Set(quota.buckets.map(\.id))
        let all = await historyStore.allSamples()
        await reloadResetCredits()
        if quota.resetCredits != nil {
            bucketIds.formUnion(all.lazy.filter { $0.accountId == quota.accountId }.map(\.bucketId))
        }
        featureResetHistory = await historyStore.allFeatureResets().filter { !RetiredQuotaProviders.contains($0.tool) }
        var grouped: [String: [SubscriptionWindowSample]] = [:]
        for sample in all
        where sample.accountId == quota.accountId && bucketIds.contains(sample.bucketId) && Self.isPublishableHistorySample(sample) {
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
        if historyByAccountBucket != merged { historyByAccountBucket = merged }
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
