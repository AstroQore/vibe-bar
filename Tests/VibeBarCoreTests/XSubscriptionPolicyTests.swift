import XCTest
import SQLite3
@testable import VibeBarCore

/// The X Subscription proper: a Grok account on the unified pool is the
/// SpaceXAI family's one card, and Cursor's account steps aside.
final class XSubscriptionPolicyTests: XCTestCase {
    private let reset = Date(timeIntervalSince1970: 1_792_092_466)
    private let shares = [
        QuotaBucketShare(label: "Grok Build", usedPercent: 28),
        QuotaBucketShare(label: "Grok Bot", usedPercent: 19),
        QuotaBucketShare(label: "Bugbot", usedPercent: 12)
    ]

    private func grokQuota(flag: Bool?, shares: [QuotaBucketShare]? = nil, percent: Double = 59) -> AccountQuota {
        AccountQuota(
            accountId: "oauth-grok", tool: .grok,
            buckets: [QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: percent,
                                  resetAt: reset, rawWindowSeconds: 604_800, shares: shares)],
            plan: "X Ultra",
            xSubscription: flag)
    }

    private func cursorQuota(percent: Double = 58.7) -> AccountQuota {
        AccountQuota(
            accountId: "misc-cursor", tool: .cursor,
            buckets: [QuotaBucket(id: "grok_bot_weekly", title: "Weekly", shortLabel: "Grok Bot", usedPercent: percent,
                                  resetAt: reset, rawWindowSeconds: 604_800, groupTitle: "Grok Bot")],
            plan: "X Ultra")
    }

    private func account(_ id: String, _ tool: ToolType) -> AccountIdentity {
        AccountIdentity(id: id, tool: tool, source: .cliDetected)
    }

    private var accounts: [AccountIdentity] {
        [account("oauth-codex", .codex), account("oauth-grok", .grok), account("misc-cursor", .cursor)]
    }

    // MARK: Detection

    func testUnifiedDetectionReadsTheGrokFlagFirst() {
        XCTAssertTrue(XSubscriptionPolicy.isUnified(grok: grokQuota(flag: true)))
        XCTAssertFalse(XSubscriptionPolicy.isUnified(grok: grokQuota(flag: false, shares: shares)),
                       "xAI's explicit answer wins over the shares heuristic")
        XCTAssertTrue(XSubscriptionPolicy.isUnified(grok: grokQuota(flag: nil, shares: shares)),
                      "A cache from before the flag: shares are only ever attached to the unified pool")
        XCTAssertFalse(XSubscriptionPolicy.isUnified(grok: grokQuota(flag: nil)))
        XCTAssertFalse(XSubscriptionPolicy.isUnified(grok: nil))
        XCTAssertFalse(XSubscriptionPolicy.isUnified(grok: cursorQuota()), "Only the Grok account decides")
    }

    func testAdapterFlagPrefersAnyExplicitPositive() {
        let rpc = GrokWebBillingSnapshot(usedPercent: 59, resetsAt: reset, isUnified: nil)
        let unifiedCredits = GrokCreditsBillingSnapshot(usedPercent: 59, periodStart: nil, periodEnd: nil,
                                                        productUsage: [], isUnifiedBillingUser: true)
        let legacyCredits = GrokCreditsBillingSnapshot(usedPercent: 59, periodStart: nil, periodEnd: nil,
                                                       productUsage: [], isUnifiedBillingUser: false)
        let commerce = GrokSubscriptionSnapshot(tier: "SUBSCRIPTION_TIER_SUPER_GROK_PRO",
                                                billingSystem: "BILLING_SYSTEM_COMMERCE",
                                                periodEnd: nil, dominantPlanDisplay: nil)
        let legacyPlan = GrokSubscriptionSnapshot(tier: "SUBSCRIPTION_TIER_SUPER_GROK_PRO",
                                                  billingSystem: "BILLING_SYSTEM_LEGACY",
                                                  periodEnd: nil, dominantPlanDisplay: nil)

        XCTAssertEqual(GrokQuotaAdapter.xSubscriptionFlag(credits: unifiedCredits, subscription: nil, snapshot: rpc), true)
        XCTAssertEqual(GrokQuotaAdapter.xSubscriptionFlag(credits: legacyCredits, subscription: commerce, snapshot: rpc), true)
        XCTAssertEqual(GrokQuotaAdapter.xSubscriptionFlag(credits: legacyCredits, subscription: legacyPlan, snapshot: rpc), false)
        XCTAssertNil(GrokQuotaAdapter.xSubscriptionFlag(credits: nil, subscription: nil, snapshot: rpc),
                     "No signal at all: unknown, so the previous answer is kept")
        let rpcUnified = GrokWebBillingSnapshot(usedPercent: 59, resetsAt: reset, isUnified: true)
        XCTAssertEqual(GrokQuotaAdapter.xSubscriptionFlag(credits: nil, subscription: nil, snapshot: rpcUnified), true,
                       "A cookie-only refresh still has the RPC's flag")
        XCTAssertEqual(GrokQuotaAdapter.xSubscriptionFlag(credits: legacyCredits, subscription: nil, snapshot: rpcUnified), false,
                       "The inferred RPC field is read only when the JSON did not answer")
    }

    /// The pre-bundle monthly credits shape has no `isUnifiedBillingUser`
    /// key: no answer, not "legacy".
    private let legacyShapedCredits =
        #"{"config":{"monthlyLimit":{"val":0},"used":{"val":0},"billingPeriodStart":"2026-10-01T00:00:00+00:00","billingPeriodEnd":"2026-11-01T00:00:00+00:00","history":[]}}"#

    func testLegacyShapedCreditsDoNotOverrideAPositiveRPCFlag() throws {
        let credits = try GrokCreditsBillingFetcher.parse(Data(legacyShapedCredits.utf8))
        XCTAssertNil(credits.unifiedBillingFlag, "The key was absent")
        XCTAssertFalse(credits.isUnifiedBillingUser)

        let rpcUnified = GrokWebBillingSnapshot(usedPercent: 59, resetsAt: reset, isUnified: true)
        XCTAssertEqual(GrokQuotaAdapter.xSubscriptionFlag(credits: credits, subscription: nil, snapshot: rpcUnified), true)
        let rpcSilent = GrokWebBillingSnapshot(usedPercent: 59, resetsAt: reset)
        XCTAssertNil(GrokQuotaAdapter.xSubscriptionFlag(credits: credits, subscription: nil, snapshot: rpcSilent))

        let quota = GrokQuotaAdapter.makeQuota(snapshot: rpcUnified, account: account("oauth-grok", .grok), plan: nil,
                                               email: nil, credits: credits, now: reset)
        XCTAssertEqual(quota.xSubscription, true)
    }

    @MainActor
    func testLegacyShapedCreditsKeepThePreviouslyKnownUnifiedState() async throws {
        let grok = account("oauth-grok", .grok)
        let credits = try GrokCreditsBillingFetcher.parse(Data(legacyShapedCredits.utf8))
        let silent = GrokQuotaAdapter.makeQuota(snapshot: GrokWebBillingSnapshot(usedPercent: 60, resetsAt: reset),
                                                account: grok, plan: nil, email: nil, credits: credits, now: reset)
        XCTAssertNil(silent.xSubscription, "No flag supplied anywhere: unknown, not false")

        let service = try makeQuotaService(
            adapters: [.grok: GrokQuotaSequence(quotas: [grokQuota(flag: true, shares: shares), silent])],
            mockProvider: { false }
        )
        _ = await service.refresh(grok)
        _ = await service.refresh(grok)
        XCTAssertEqual(service.cachedQuota(for: grok.id)?.weeklyBucket?.usedPercent, 60, "The new reading landed")
        XCTAssertEqual(service.cachedQuota(for: grok.id)?.xSubscription, true, "The known unified state is kept")
        XCTAssertTrue(XSubscriptionPolicy.isUnified(grok: service.cachedQuota(for: grok.id)))
    }

    @MainActor
    func testInferredUnifiedStateOfAPreFlagCacheIsCarriedForward() async throws {
        let grok = account("oauth-grok", .grok)
        // A cache written before the flag: no `xSubscription`, but shares.
        let legacyCache = grokQuota(flag: nil, shares: shares)
        let silent = grokQuota(flag: nil, shares: nil, percent: 60)
        let service = try makeQuotaService(
            adapters: [.grok: GrokQuotaSequence(quotas: [legacyCache, silent])],
            mockProvider: { false }
        )
        _ = await service.refresh(grok)
        _ = await service.refresh(grok)
        XCTAssertEqual(service.cachedQuota(for: grok.id)?.xSubscription, true,
                       "The inferred unified state survives a refresh with no signal and no shares")

        let unknown = try makeQuotaService(
            adapters: [.grok: GrokQuotaSequence(quotas: [grokQuota(flag: nil), silent])],
            mockProvider: { false }
        )
        _ = await unknown.refresh(grok)
        _ = await unknown.refresh(grok)
        XCTAssertNil(unknown.cachedQuota(for: grok.id)?.xSubscription, "Unknown stays unknown, not false")
    }

    func testFlagSurvivesTheQuotaCache() throws {
        let data = try JSONEncoder().encode(grokQuota(flag: true))
        XCTAssertEqual(try JSONDecoder().decode(AccountQuota.self, from: data).xSubscription, true)
        let legacy = try JSONEncoder().encode(grokQuota(flag: nil))
        XCTAssertNil(try JSONDecoder().decode(AccountQuota.self, from: legacy).xSubscription)
    }

    // MARK: Single card

    func testUnifiedGrokIsThePoolByItselfEvenWhenCursorFails() throws {
        let pool = try XCTUnwrap(SharedPoolSummary.resolve(grok: grokQuota(flag: true, shares: shares),
                                                           cursor: nil, cursorRefreshFailed: true))
        XCTAssertEqual(pool.bucket.usedPercent, 59, "Grok's own reading: Cursor's account is not consulted")
        XCTAssertEqual(pool.members.map(\.label), ["Grok Build", "Grok Bot", "Bugbot"])

        let withStaleCursor = try XCTUnwrap(SharedPoolSummary.resolve(grok: grokQuota(flag: true, shares: shares),
                                                                      cursor: cursorQuota(), cursorRefreshFailed: false))
        XCTAssertEqual(withStaleCursor.bucket.usedPercent, 59)
    }

    func testLegacyPairingIsUnchanged() {
        let legacyGrok = grokQuota(flag: false)
        XCTAssertNotNil(SharedPoolSummary.resolve(grok: legacyGrok, cursor: cursorQuota(), cursorRefreshFailed: false),
                        "The old pairing by reset still stands for a non-unified Grok account")
        XCTAssertNil(SharedPoolSummary.resolve(grok: legacyGrok, cursor: cursorQuota(), cursorRefreshFailed: true))
        XCTAssertNil(SharedPoolSummary.resolve(grok: nil, cursor: cursorQuota(), cursorRefreshFailed: false))
    }

    func testUsageTableDropsTheCursorAccountWhenUnified() {
        let rows = [
            UsageQuotaTable.Account(tool: .grok, accountId: "oauth-grok", label: "Grok", plan: "X Ultra",
                                    buckets: grokQuota(flag: true, shares: shares).buckets),
            UsageQuotaTable.Account(tool: .cursor, accountId: "misc-cursor", label: "Cursor", plan: "X Ultra",
                                    buckets: cursorQuota().buckets)
        ]
        let pool = SharedPoolSummary.make(unifiedGrok: grokQuota(flag: true, shares: shares))
        let folded = UsageQuotaTable.foldingSharedPool(rows, pool: pool, grokAccountId: "oauth-grok",
                                                       cursorAccountId: nil, subsumesCursorAccount: true)
        XCTAssertEqual(folded.map(\.accountId), ["oauth-grok"])
        XCTAssertEqual(folded.first?.name, SharedPoolSummary.subProviderName)
    }

    // MARK: Polling, alerts, MCP

    func testCursorIsNotPolledWhenUnified() {
        let polled = XSubscriptionPolicy.automaticallyPolledAccounts(accounts, grok: grokQuota(flag: true))
        XCTAssertEqual(polled.map(\.id), ["oauth-codex", "oauth-grok"])
        XCTAssertEqual(XSubscriptionPolicy.presentedAccounts(accounts, grok: grokQuota(flag: true)).map(\.id),
                       ["oauth-codex", "oauth-grok"])
    }

    func testLegacyAccountsAreAllPolled() {
        XCTAssertEqual(XSubscriptionPolicy.automaticallyPolledAccounts(accounts, grok: grokQuota(flag: false)).count, 3)
        XCTAssertEqual(XSubscriptionPolicy.automaticallyPolledAccounts(accounts, grok: nil).count, 3)
    }

    func testMCPOmitsCursorUnlessNamed() {
        let unified = grokQuota(flag: true)
        XCTAssertEqual(XSubscriptionPolicy.mcpQuotaAccounts(accounts, requestedTools: nil, grok: unified).map(\.id),
                       ["oauth-codex", "oauth-grok"])
        XCTAssertEqual(XSubscriptionPolicy.mcpQuotaAccounts(accounts, requestedTools: [.grok, .cursor], grok: unified).map(\.id),
                       ["oauth-grok", "misc-cursor"])
        XCTAssertEqual(XSubscriptionPolicy.mcpQuotaAccounts(accounts, requestedTools: nil, grok: grokQuota(flag: false)).count, 3)
        XCTAssertEqual(XSubscriptionPolicy.subProviderName(for: unified), "X Subscription")
        XCTAssertEqual(XSubscriptionPolicy.subProviderName(for: grokQuota(flag: false)), ToolType.grok.quotaSubProviderName())
    }

    // MARK: Cursor's encrypted token

    /// Shape of Cursor 3.32's encrypted value; random bytes, not a real token.
    private let syntheticEncrypted = "v10:fixture:" + Data((0..<48).map { UInt8($0) }).base64EncodedString()

    func testEncryptedTokenShapeIsRecognised() {
        XCTAssertTrue(CursorAppAuthStore.isEncryptedAtRest(syntheticEncrypted))
        XCTAssertFalse(CursorAppAuthStore.isEncryptedAtRest("eyJhbGciOiJub25lIn0.eyJzdWIiOiJ4In0.sig"), "A JWT is not encrypted")
        XCTAssertFalse(CursorAppAuthStore.isEncryptedAtRest("a:b"))
        XCTAssertFalse(CursorAppAuthStore.isEncryptedAtRest("a::" + String(repeating: "A", count: 24)))
    }

    func testEncryptedTokenInTheDatabaseReportsItsOwnState() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCursorEncrypted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state.vscdb")
        try writeDatabase(database, token: syntheticEncrypted)

        let store = CursorAppAuthStore(dbPath: database.path)
        XCTAssertEqual(try store.loadStoredSession(), .encrypted)
        XCTAssertNil(try store.loadSession())
    }

    func testAdapterReportsTheEncryptedStateInsteadOfNoAccount() async {
        let plan = CursorSessionResolutionPlan(preferred: nil, fallbacks: [], appSessionEncrypted: true)
        let adapter = CursorQuotaAdapter(session: .shared, now: { Date() }, resolutionPlanProvider: { _, _ in plan })
        do {
            _ = try await adapter.fetch(for: account("misc-cursor", .cursor))
            XCTFail("expected an error")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .cursorSessionEncrypted)
            XCTAssertNotEqual(error.userFacingMessage, QuotaError.noCredential.userFacingMessage)
        } catch {
            XCTFail("unexpected \(error)")
        }

        let empty = CursorSessionResolutionPlan(preferred: nil, fallbacks: [])
        XCTAssertEqual(empty.exhaustedError, .noCredential)
    }

    private func writeDatabase(_ url: URL, token: String) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(
            sqlite3_exec(database, "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);", nil, nil, nil),
            SQLITE_OK
        )
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(database, "INSERT INTO ItemTable(key, value) VALUES(?, ?);", -1, &statement, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, "cursorAuth/accessToken", -1, transient)
        sqlite3_bind_text(statement, 2, token, -1, transient)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }
}

private final class GrokQuotaSequence: QuotaAdapter, @unchecked Sendable {
    let tool: ToolType = .grok
    private var quotas: [AccountQuota]

    init(quotas: [AccountQuota]) { self.quotas = quotas }

    func fetch(for account: AccountIdentity) async throws -> AccountQuota {
        guard !quotas.isEmpty else { throw QuotaError.unknown("empty sequence") }
        return quotas.removeFirst()
    }
}
