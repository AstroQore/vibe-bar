import XCTest
@testable import VibeBarCore

@MainActor
final class QuotaRefreshSchedulerTests: XCTestCase {
    func testTriggerRefreshRunsSupplementalRefreshEvenWithoutAccounts() throws {
        var supplementalRefreshCount = 0
        let service = try makeQuotaService(adapters: [:], mockProvider: { false })
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [] },
            intervalProvider: { 600 },
            onRefreshTriggered: {
                supplementalRefreshCount += 1
            }
        )

        scheduler.triggerRefresh()

        XCTAssertEqual(supplementalRefreshCount, 1)
    }

    func testStartRefreshesSupplementalSourcesWithoutQuotaAccounts() throws {
        var supplementalRefreshCount = 0
        let scheduler = QuotaRefreshScheduler(
            service: try makeQuotaService(adapters: [:], mockProvider: { false }),
            accountsProvider: { [] },
            intervalProvider: { 600 },
            onRefreshTriggered: { supplementalRefreshCount += 1 }
        )
        scheduler.start()
        defer { scheduler.stop() }
        XCTAssertEqual(supplementalRefreshCount, 1)

        scheduler.triggerRefresh()
        XCTAssertEqual(supplementalRefreshCount, 2)
    }

    func testPopoverOpenRefreshHonorsToggleAndCooldown() throws {
        var refreshCount = 0
        let service = try makeQuotaService(adapters: [:], mockProvider: { false })
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [] },
            intervalProvider: { 600 },
            onRefreshTriggered: { refreshCount += 1 }
        )
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

        XCTAssertFalse(scheduler.triggerRefreshForPopoverOpenIfNeeded(
            enabled: false,
            cooldownSeconds: 60,
            now: start
        ))
        XCTAssertTrue(scheduler.triggerRefreshForPopoverOpenIfNeeded(
            enabled: true,
            cooldownSeconds: 60,
            now: start
        ))
        XCTAssertFalse(scheduler.triggerRefreshForPopoverOpenIfNeeded(
            enabled: true,
            cooldownSeconds: 60,
            now: start.addingTimeInterval(59)
        ))
        XCTAssertTrue(scheduler.triggerRefreshForPopoverOpenIfNeeded(
            enabled: true,
            cooldownSeconds: 60,
            now: start.addingTimeInterval(60)
        ))
        XCTAssertEqual(refreshCount, 2)
    }

    func testCredentialFailureDoesNotPoisonVisibleCachedQuota() async throws {
        let account = AccountIdentity(id: "cached-claude", tool: .claude, source: .oauthCLI)
        let service = try makeQuotaService(
            adapters: [.claude: SequenceAdapter(results: [
                .success(AccountQuota(
                    accountId: account.id,
                    tool: .claude,
                    buckets: [
                        QuotaBucket(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 10)
                    ],
                    queriedAt: Date()
                )),
                .failure(.needsLogin)
            ])],
            mockProvider: { false }
        )

        let first = await service.refresh(account)
        XCTAssertNil(first.error)
        XCTAssertNil(service.lastErrorByAccount[account.id])

        let second = await service.refresh(account)
        XCTAssertEqual(second.buckets.count, 1)
        XCTAssertNil(second.error)
        XCTAssertNil(service.lastErrorByAccount[account.id])
    }

    func testCredentialFailureSurfacesWhenCachedQuotaIsStale() async throws {
        let account = AccountIdentity(id: "stale-gemini", tool: .gemini, source: .webCookie)
        let staleDate = Date().addingTimeInterval(-2 * 3_600)
        let service = try makeQuotaService(
            adapters: [.gemini: SequenceAdapter(tool: .gemini, results: [
                .success(AccountQuota(
                    accountId: account.id,
                    tool: .gemini,
                    buckets: [
                        QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Wk", usedPercent: 1)
                    ],
                    queriedAt: staleDate
                )),
                .failure(.needsLogin)
            ])],
            mockProvider: { false }
        )

        _ = await service.refresh(account)
        XCTAssertTrue(service.needsRefresh(accountId: account.id, maxAge: 600))
        let fallback = await service.refresh(account)

        XCTAssertEqual(fallback.error, .needsLogin)
        XCTAssertEqual(service.lastErrorByAccount[account.id], .needsLogin)
        XCTAssertEqual(fallback.buckets.count, 1)
    }

    func testExpiredResetMakesFreshCacheRefreshable() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let account = AccountIdentity(id: "expired-reset", tool: .antigravity, source: .localProbe)
        let service = try makeQuotaService(
            adapters: [.antigravity: SequenceAdapter(tool: .antigravity, results: [
                .success(AccountQuota(
                    accountId: account.id,
                    tool: .antigravity,
                    buckets: [QuotaBucket(
                        id: "gemini_five_hour",
                        title: "5 Hours",
                        shortLabel: "5 Hours",
                        usedPercent: 2,
                        resetAt: now.addingTimeInterval(-1),
                        rawWindowSeconds: 18_000
                    )],
                    queriedAt: now
                ))
            ])],
            mockProvider: { false }
        )

        _ = await service.refresh(account)
        XCTAssertTrue(service.needsRefresh(accountId: account.id, now: now, maxAge: 600))
    }

    func testPopoverStaleCachePathActuallyRefreshesExpiredReset() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let account = AccountIdentity(id: "expired-page", tool: .antigravity, source: .localProbe)
        let expired = QuotaBucket(
            id: "gemini_five_hour",
            title: "5 Hours",
            shortLabel: "5 Hours",
            usedPercent: 2,
            resetAt: now.addingTimeInterval(-1),
            rawWindowSeconds: 18_000
        )
        let refreshed = QuotaBucket(
            id: "gemini_five_hour",
            title: "5 Hours",
            shortLabel: "5 Hours",
            usedPercent: 0,
            resetAt: now.addingTimeInterval(18_000),
            rawWindowSeconds: 18_000
        )
        let service = try makeQuotaService(
            adapters: [.antigravity: SequenceAdapter(tool: .antigravity, results: [
                .success(AccountQuota(
                    accountId: account.id,
                    tool: .antigravity,
                    buckets: [expired],
                    queriedAt: now
                )),
                .success(AccountQuota(
                    accountId: account.id,
                    tool: .antigravity,
                    buckets: [refreshed],
                    queriedAt: now
                ))
            ])],
            mockProvider: { false }
        )
        _ = await service.refresh(account)
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [account] },
            intervalProvider: { 600 }
        )

        XCTAssertTrue(scheduler.triggerRefreshForStaleCacheIfNeeded(now: now))
        XCTAssertFalse(scheduler.triggerRefreshForStaleCacheIfNeeded(now: now))
        // The walk stores before it ends; wait for the walk, not a guess.
        await scheduler.waitUntilIdle()
        XCTAssertEqual(
            service.cachedQuota(for: account.id)?.buckets.first?.resetAt,
            refreshed.resetAt
        )
        XCTAssertFalse(scheduler.triggerRefreshForStaleCacheIfNeeded(now: now))
    }

    /// The X Subscription stops *polling* Cursor's account, never a refresh
    /// a caller asked for by name: MCP `quota.refresh` with `tools: ["cursor"]`
    /// must still reach a missing or expired Cursor cache.
    func testAutomaticFilterSparesARefreshThatNamesTheTool() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let grok = AccountIdentity(id: "oauth-grok", tool: .grok, source: .oauthCLI)
        let cursor = AccountIdentity(id: "misc-cursor", tool: .cursor, source: .cliDetected)
        let unifiedGrok = AccountQuota(
            accountId: grok.id, tool: .grok,
            buckets: [QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 59,
                                  resetAt: now.addingTimeInterval(86_400), rawWindowSeconds: 604_800)],
            queriedAt: now, xSubscription: true)
        let cursorQuota = AccountQuota(accountId: cursor.id, tool: .cursor, buckets: [], queriedAt: now)
        let service = try makeQuotaService(
            adapters: [
                .grok: SequenceAdapter(tool: .grok, results: [.success(unifiedGrok)]),
                .cursor: SequenceAdapter(tool: .cursor, results: [.success(cursorQuota)])
            ],
            mockProvider: { false }
        )
        _ = await service.refresh(grok)
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [grok, cursor] },
            automaticAccountFilter: { candidates in
                XSubscriptionPolicy.automaticallyPolledAccounts(candidates, grok: service.cachedQuota(for: grok.id))
            },
            intervalProvider: { 600 }
        )

        XCTAssertFalse(scheduler.triggerRefreshForStaleCacheIfNeeded(now: now),
                       "An unnamed stale sweep leaves Cursor to the pool Grok already reports")
        XCTAssertNil(service.cachedQuota(for: cursor.id))

        XCTAssertTrue(scheduler.triggerRefreshForStaleCacheIfNeeded(tools: [.cursor], now: now),
                      "Naming cursor refreshes its missing cache")
        await scheduler.waitUntilIdle()
        XCTAssertNotNil(service.cachedQuota(for: cursor.id))
    }

    func testFullRefreshQueuesAccountsMissingFromActiveStaleWalk() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stale = AccountIdentity(id: "stale-a", tool: .antigravity, source: .localProbe)
        let other = AccountIdentity(id: "full-b", tool: .claude, source: .oauthCLI)
        func quota(_ account: AccountIdentity, reset: Date?) -> AccountQuota {
            AccountQuota(
                accountId: account.id,
                tool: account.tool,
                buckets: [QuotaBucket(
                    id: "weekly",
                    title: "Weekly",
                    shortLabel: "Weekly",
                    usedPercent: 1,
                    resetAt: reset
                )],
                queriedAt: now
            )
        }
        let service = try makeQuotaService(
            adapters: [
                .antigravity: SequenceAdapter(tool: .antigravity, results: [
                    .success(quota(stale, reset: now.addingTimeInterval(-1))),
                    .success(quota(stale, reset: now.addingTimeInterval(600)))
                ]),
                .claude: SequenceAdapter(tool: .claude, results: [
                    .success(quota(other, reset: now.addingTimeInterval(600)))
                ])
            ],
            mockProvider: { false }
        )
        _ = await service.refresh(stale)
        var accounts = [stale]
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { accounts },
            intervalProvider: { 600 }
        )

        XCTAssertTrue(scheduler.triggerRefreshForStaleCacheIfNeeded(now: now))
        accounts = [stale, other]
        scheduler.triggerRefresh()
        // Both refreshes run on one drain loop; a fixed number of yields
        // raced it (and lost on a busy machine).
        await scheduler.waitUntilIdle()
        XCTAssertNotNil(service.cachedQuota(for: other.id))
    }

    /// `quota.refresh {tools:[...]}` without `force` reaches this method, so a
    /// scoped ask must not sweep the providers the caller did not name — and
    /// an explicitly empty list must select nothing rather than everything.
    func testStaleCacheRefreshHonorsTheToolsFilter() async throws {
        let claude = AccountIdentity(id: "scoped-claude", tool: .claude, source: .oauthCLI)
        let gemini = AccountIdentity(id: "scoped-gemini", tool: .gemini, source: .webCookie)
        let claudeAdapter = CountingQuotaAdapter(tool: .claude)
        let geminiAdapter = CountingQuotaAdapter(tool: .gemini)
        let service = try makeQuotaService(
            adapters: [.claude: claudeAdapter, .gemini: geminiAdapter],
            mockProvider: { false }
        )
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [claude, gemini] },
            intervalProvider: { 600 }
        )

        // Nothing has ever been fetched, so both accounts are stale.
        XCTAssertFalse(scheduler.triggerRefreshForStaleCacheIfNeeded(tools: []))
        XCTAssertTrue(scheduler.triggerRefreshForStaleCacheIfNeeded(tools: [.claude]))
        await scheduler.waitUntilIdle()

        XCTAssertEqual(claudeAdapter.fetchCount, 1)
        XCTAssertEqual(geminiAdapter.fetchCount, 0, "A scoped refresh must leave the others alone.")
    }

    func testBoundaryRefreshRequeuesAccountCompletedEarlierInActiveWalk() async throws {
        let first = AccountIdentity(id: "finished-a", tool: .claude, source: .oauthCLI)
        let blocking = AccountIdentity(id: "blocking-b", tool: .gemini, source: .webCookie)
        let counter = CountingQuotaAdapter(tool: .claude)
        let gate = QuotaRefreshGate()
        let service = try makeQuotaService(
            adapters: [
                .claude: counter,
                .gemini: GatedQuotaAdapter(tool: .gemini, gate: gate)
            ],
            mockProvider: { false }
        )
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [first, blocking] },
            intervalProvider: { 600 }
        )

        scheduler.triggerRefresh()
        await gate.waitUntilStarted()
        XCTAssertEqual(counter.fetchCount, 1)

        scheduler.triggerBoundaryRefresh(accountIds: [first.id])
        await gate.release()
        await scheduler.waitUntilIdle()

        XCTAssertEqual(counter.fetchCount, 2)
    }

    func testTimedOutAccountDoesNotBlockFollowingAccount() async throws {
        let blocking = AccountIdentity(id: "blocking-antigravity", tool: .antigravity, source: .localProbe)
        let following = AccountIdentity(id: "following-claude", tool: .claude, source: .oauthCLI)
        let gate = QuotaRefreshGate()
        let blockingAdapter = GatedQuotaAdapter(tool: .antigravity, gate: gate)
        let counter = CountingQuotaAdapter(tool: .claude)
        let service = try makeQuotaService(
            adapters: [
                .antigravity: blockingAdapter,
                .claude: counter,
            ],
            mockProvider: { false },
            refreshTimeoutSeconds: 0.05
        )
        let scheduler = QuotaRefreshScheduler(
            service: service,
            accountsProvider: { [blocking, following] },
            intervalProvider: { 600 }
        )

        scheduler.triggerRefresh()
        await gate.waitUntilStarted()
        // The walk ends after the blocking account's timeout is recorded
        // and the following account's result is stored.
        await scheduler.waitUntilIdle()

        XCTAssertEqual(counter.fetchCount, 1)
        XCTAssertEqual(service.lastErrorByAccount[blocking.id], .network("timeout"))
        XCTAssertFalse(service.inFlightAccountIds.contains(blocking.id))
        XCTAssertNotNil(service.cachedQuota(for: following.id))
        XCTAssertNil(service.cachedQuota(for: blocking.id))

        _ = await service.refresh(blocking)
        XCTAssertEqual(
            blockingAdapter.fetchCount,
            1,
            "A timed-out, non-cooperative fetch must stay single-flight until it really finishes."
        )

        // Let the abandoned adapter finish. Its late success must not overwrite
        // the timeout state because only the winning parent path may store.
        await gate.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(service.cachedQuota(for: blocking.id))
    }
}

private final class SequenceAdapter: QuotaAdapter, @unchecked Sendable {
    let tool: ToolType
    private var results: [Result<AccountQuota, QuotaError>]

    init(tool: ToolType = .claude, results: [Result<AccountQuota, QuotaError>]) {
        self.tool = tool
        self.results = results
    }

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        guard !results.isEmpty else { throw QuotaError.unknown("empty sequence") }
        switch results.removeFirst() {
        case .success(let quota):
            return quota
        case .failure(let error):
            throw error
        }
    }
}

private final class CountingQuotaAdapter: QuotaAdapter, @unchecked Sendable {
    let tool: ToolType
    private let lock = NSLock()
    private var count = 0

    init(tool: ToolType) {
        self.tool = tool
    }

    var fetchCount: Int {
        lock.withLock { count }
    }

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        lock.withLock { count += 1 }
        return AccountQuota(accountId: account.id, tool: tool, buckets: [], queriedAt: Date())
    }
}

private actor QuotaRefreshGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func block() async {
        started = true
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private final class GatedQuotaAdapter: QuotaAdapter, @unchecked Sendable {
    let tool: ToolType
    private let gate: QuotaRefreshGate
    private let lock = NSLock()
    private var count = 0

    init(tool: ToolType, gate: QuotaRefreshGate) {
        self.tool = tool
        self.gate = gate
    }

    var fetchCount: Int {
        lock.withLock { count }
    }

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        lock.withLock { count += 1 }
        await gate.block()
        return AccountQuota(accountId: account.id, tool: tool, buckets: [], queriedAt: Date())
    }
}
