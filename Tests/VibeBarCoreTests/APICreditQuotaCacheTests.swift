import XCTest
@testable import VibeBarCore

final class APICreditQuotaCacheTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testDiskCacheRoundTripsAPIWalletAndSubscriptionCredits() throws {
        let base = try makeTemporaryVibeBarHome()
        let credits = APICredits(wallets: [.init(unit: "CNY", observedAt: now, total: 12)], source: .officialAPI)
        let extras = ProviderExtras(tool: .codex, updatedAt: now.addingTimeInterval(-60), subscriptionCredits: .codex(balance: 3),
                                    apiCredits: credits)
        var quota = AccountQuota(accountId: "fixture", tool: .codex, buckets: [], queriedAt: now, providerExtras: extras)
        quota.readingID = UUID()
        try QuotaCacheStore.save(quota, base: base)
        let loaded = try XCTUnwrap(QuotaCacheStore.load(accountId: quota.accountId, base: base))
        XCTAssertEqual(loaded, quota)
    }

    func testOldDiskCacheWithoutAPIWalletStillLoads() throws {
        let loaded = try loadFixture(apiCredits: "")
        XCTAssertNil(loaded.apiCredits)
        XCTAssertEqual(loaded.buckets.map(\.id), ["weekly"])
        XCTAssertEqual(loaded.queriedAt, Date(timeIntervalSinceReferenceDate: 100))
    }

    func testMalformedDiskWalletDropsOnlyThatField() throws {
        let loaded = try loadFixture(apiCredits: #","apiCredits":{"wallets":"invalid"}"#)
        XCTAssertNil(loaded.apiCredits)
        XCTAssertEqual(loaded.buckets.map(\.id), ["weekly"])
        XCTAssertEqual(loaded.queriedAt, Date(timeIntervalSinceReferenceDate: 100))
    }

    @MainActor
    func testOldEmptyDeepSeekCacheIsRefreshableImmediately() throws {
        let home = try makeTemporaryVibeBarHome()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let quota = AccountQuota(accountId: "misc-deepSeek", tool: .deepSeek, buckets: [], queriedAt: now)
        try QuotaCacheStore.save(quota, base: base)
        let service = try makeQuotaService(adapters: [:], mockProvider: { false }, initialAccountIds: [quota.accountId],
                                           homeDirectory: home)
        XCTAssertNil(service.cachedQuota(for: quota.accountId))
        XCTAssertTrue(service.needsRefresh(accountId: quota.accountId, now: now, maxAge: 600))
    }

    private func loadFixture(apiCredits: String) throws -> AccountQuota {
        let base = try makeTemporaryVibeBarHome()
        let directory = VibeBarLocalStore.QuotaPaths(base: base).quotaDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = "fixture"
        let url = directory.appendingPathComponent(QuotaCacheStore.cacheFileComponent(for: id)).appendingPathExtension("json")
        let bucket = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 50)
        let buckets = String(decoding: try JSONEncoder().encode([bucket]), as: UTF8.self)
        let data = Data(#"{"tool":"codex","queriedAt":100,"buckets":\#(buckets)\#(apiCredits)}"#.utf8)
        try data.write(to: url)
        return try XCTUnwrap(QuotaCacheStore.load(accountId: id, base: base))
    }
}
