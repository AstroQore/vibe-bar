import XCTest
@testable import VibeBarCore

final class QuotaAccountPolicyTests: XCTestCase {
    private let now: Int64 = 1_800_000_000
    private let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 20)

    func testVisibleMiscAndHiddenPollingCoreQualifyRegardlessOfCredentialSource() {
        var settings = AppSettings.default
        settings.setCoreProviderVisible(false, for: .grok)
        settings.miscProviderInstances = [
            .init(id: "visible", tool: .openRouter),
            .init(id: "hidden", tool: .openRouter, isVisible: false),
            .init(id: "key", tool: .vercelTokenPass),
            .init(id: "no-key", tool: .vercelTokenPass)
        ]
        let accounts: [AccountIdentity] = [
            .init(id: "grok", tool: .grok, source: .oauthCLI),
            .init(id: "misc-visible", tool: .openRouter, source: .notConfigured),
            .init(id: "misc-hidden", tool: .openRouter, source: .apiToken),
            .init(id: "misc-key", tool: .vercelTokenPass, source: .apiToken),
            .init(id: "misc-no-key", tool: .vercelTokenPass, source: .notConfigured),
            .init(id: "signed-out", tool: .museAgent, source: .notConfigured)
        ]
        XCTAssertEqual(QuotaAccountPolicy.publishableAccountIDs(accounts, settings: settings, grok: nil),
                       ["grok", "misc-visible", "misc-key", "misc-no-key", "signed-out"])
        let polled = QuotaAccountPolicy.automaticallyPolled(
            QuotaAccountPolicy.candidates(accounts, settings: settings), grok: nil)
        XCTAssertFalse(polled.contains { $0.id == "misc-hidden" })
        XCTAssertTrue(polled.contains { $0.id == "grok" })
    }

    func testUnifiedGrokKeepsPollingWhileCursorLeavesOnlyAutomaticSelection() {
        let grok = AccountIdentity(id: "grok", tool: .grok, source: .oauthCLI)
        let cursor = AccountIdentity(id: "misc-cursor", tool: .cursor, source: .browserCookie)
        let accounts = [grok, cursor]
        let settings = AppSettings.default
        var quota = AccountQuota(accountId: grok.id, tool: .grok, buckets: [bucket])
        quota.xSubscription = true
        let candidates = QuotaAccountPolicy.candidates(accounts, settings: settings)
        XCTAssertTrue(candidates.contains(cursor))
        XCTAssertEqual(QuotaAccountPolicy.automaticallyPolled(candidates, grok: quota), [grok])
        XCTAssertEqual(QuotaAccountPolicy.publishableAccountIDs(accounts, settings: settings, grok: quota), [grok.id])
        quota.xSubscription = false
        XCTAssertEqual(QuotaAccountPolicy.publishableAccountIDs(accounts, settings: settings, grok: quota),
                       [grok.id, cursor.id])
    }

    func testTypeSafeIsPolledLocallyAndOmittedFromDeviceSyncInput() {
        var settings = AppSettings.default
        settings.setMiscProviderInstanceVisible(true, forID: ToolType.typeSafe.rawValue)
        let typeSafe = AccountIdentity(id: "misc-typeSafe", tool: .typeSafe, source: .browserCookie)
        let codex = AccountIdentity(id: "codex", tool: .codex, source: .oauthCLI)

        XCTAssertTrue(QuotaAccountPolicy.candidates([typeSafe], settings: settings).contains(typeSafe))
        let input = DeviceSyncQuotaInput(
            accounts: [.init(identity: typeSafe, snapshot: nil), .init(identity: codex, snapshot: nil)],
            settings: settings
        )
        XCTAssertEqual(input.accounts.map(\.identity), [codex])
        XCTAssertFalse(settings.deviceSyncQuotaPresentation(registry: .empty).miscOrder?.contains(.typeSafe) == true)
        XCTAssertFalse(settings.deviceSyncQuotaPresentation(registry: .empty).visibleMisc?.contains(.typeSafe) == true)
    }

    func testWalletOnlyDeepSeekIsExcludedFromQuotaPublication() throws {
        let observedAt = Date(timeIntervalSince1970: Double(now))
        let credits = APICredits(wallets: [.init(unit: "CNY", observedAt: observedAt, total: 0)], source: .officialAPI)
        let identity = AccountIdentity(id: "misc-deepSeek", tool: .deepSeek, source: .apiToken)
        let quota = AccountQuota(accountId: identity.id, tool: .deepSeek, buckets: [], queriedAt: observedAt,
                                 providerExtras: .init(tool: .deepSeek, updatedAt: observedAt, apiCredits: credits))
        let local = DeviceSyncLocalQuota(identity: identity, snapshot: quota)
        XCTAssertTrue(local.isPublishableAccount)
        XCTAssertNotNil(SyncQuota.entry(local, scalar: Data(repeating: 1, count: 32), device: "synthetic-device", now: now))
        XCTAssertNil(entry(local))
        let empty = AccountQuota(accountId: identity.id, tool: .deepSeek, buckets: [], queriedAt: observedAt)
        XCTAssertEqual(try XCTUnwrap(entry(.init(identity: identity, snapshot: empty))).buckets, [])
    }

    func testWalletOnlyCodexIsExcludedButItsBucketsStillPublish() throws {
        let observedAt = Date(timeIntervalSince1970: Double(now))
        let identity = AccountIdentity(id: "fixture-codex", tool: .codex, source: .oauthCLI)
        // A partial wallet with no display rows is still an API wallet.
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: observedAt, granted: 1)], source: .manual)
        var quota = AccountQuota(accountId: identity.id, tool: .codex, buckets: [], queriedAt: observedAt,
                                 providerExtras: .init(tool: .codex, updatedAt: observedAt, apiCredits: credits))
        XCTAssertNil(entry(.init(identity: identity, snapshot: quota)))
        quota.buckets = [bucket]
        XCTAssertEqual(try XCTUnwrap(entry(.init(identity: identity, snapshot: quota))).buckets.map(\.id), [bucket.id])
    }

    func testThirtyDayBoundaryUsesObservation() {
        let identity = AccountIdentity(id: "synthetic", tool: .codex, source: .oauthCLI)
        let boundary = Date(timeIntervalSince1970: Double(now - SyncQuota.longestPublishedAge))
        var quota = AccountQuota(accountId: identity.id, tool: identity.tool, buckets: [bucket], queriedAt: boundary)
        XCTAssertNotNil(entry(.init(identity: identity, snapshot: quota, state: .refreshFailed)))
        quota.queriedAt = boundary.addingTimeInterval(-1)
        XCTAssertNil(entry(.init(identity: identity, snapshot: quota, state: .needsSignIn,
                                 lastAttemptAt: Date(timeIntervalSince1970: Double(now)))))

    }

    @MainActor
    func testPartialBucketReplacementKeepsReadingIDAndUpdatesSnapshotClock() throws {
        let home = try makeTemporaryVibeBarHome()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let identity = AccountIdentity(id: "synthetic-partial", tool: .codex, source: .oauthCLI)
        var untouched = bucket
        untouched.id = "untouched"
        let old = Date().addingTimeInterval(-31 * 86_400)
        try QuotaCacheStore.save(.init(accountId: identity.id, tool: .codex, buckets: [bucket, untouched], queriedAt: old),
                                 base: base)
        let service = try makeQuotaService(adapters: [:], mockProvider: { false }, initialAccountIds: [identity.id],
                                           homeDirectory: home)
        XCTAssertNil(entry(service.localQuotaForSync(identity), at: try XCTUnwrap(SyncQuota.seconds(Date()))))
        let readingID = service.readingID(for: identity.id)
        var replacement = bucket
        replacement.usedPercent = 42
        XCTAssertTrue(service.replaceBucket(replacement, for: identity.id, readingID: readingID))
        let updated = service.localQuotaForSync(identity)
        let time = try XCTUnwrap(SyncQuota.seconds(Date()))
        XCTAssertGreaterThan(try XCTUnwrap(updated.snapshot?.queriedAt), old)
        XCTAssertEqual(updated.snapshot?.readingID, readingID)
        XCTAssertEqual(updated.snapshot?.buckets.first(where: { $0.id == "untouched" }), untouched)
        XCTAssertEqual(updated.snapshot?.buckets.first(where: { $0.id == "weekly" })?.usedPercent, 42)
        XCTAssertEqual(entry(updated, at: time)?.buckets.map(\.id).sorted(), ["untouched", "weekly"])
    }

    private func entry(_ local: DeviceSyncLocalQuota, at time: Int64? = nil) -> SyncQuota.Entry? {
        SyncQuota.publishableEntry(local, scalar: Data(repeating: 1, count: 32), device: "synthetic-device",
                                   now: time ?? now)
    }
}
