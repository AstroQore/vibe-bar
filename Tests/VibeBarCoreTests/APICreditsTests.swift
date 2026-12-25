import XCTest
@testable import VibeBarCore

final class APICreditsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testOldAndMalformedWalletCachesKeepSubscriptionCredits() throws {
        let quota = AccountQuota(
            accountId: "fixture", tool: .codex, buckets: [], queriedAt: now,
            providerExtras: ProviderExtras(tool: .codex, updatedAt: now, subscriptionCredits: .codex(balance: 12))
        )
        let encoded = try JSONEncoder().encode(quota)
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AccountQuota.self, from: encoded), quota)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var extras = try XCTUnwrap(object["providerExtras"] as? [String: Any])
        XCTAssertNil(extras["apiCredits"])
        extras["apiCredits"] = ["wallets": "future shape", "source": "officialAPI"]
        object["providerExtras"] = extras
        let malformed = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try decoder.decode(AccountQuota.self, from: malformed), quota)
    }

    func testWalletCacheRoundTripAndDataPredicates() throws {
        let wallet = APICreditWallet(
            unit: "CNY", observedAt: now, total: decimal("10.012345"), toppedUp: 10, granted: decimal("0.012345"),
            grants: [grant("example", expiresInDays: 2)], reportedNextExpiry: now.addingTimeInterval(600),
            spend: APICreditSpend(used: decimal("0.000001"), limit: 100, observedAt: now)
        )
        let credits = APICredits(wallets: [wallet, .init(unit: "USD", observedAt: now, total: 0)], source: .officialAPI)
        let extras = ProviderExtras(tool: .deepSeek, updatedAt: now, apiCredits: credits)
        let quota = AccountQuota(accountId: "example", tool: .deepSeek, buckets: [], queriedAt: now, providerExtras: extras)
        XCTAssertTrue(extras.hasAnyData)
        XCTAssertTrue(quota.hasUsageData)
        XCTAssertEqual(try JSONDecoder().decode(AccountQuota.self, from: JSONEncoder().encode(quota)), quota)
        XCTAssertEqual(credits.nextExpiry(at: now), now.addingTimeInterval(600))
        XCTAssertFalse(ProviderExtras(tool: .codex, apiCredits: .init(wallets: [], source: .manual)).hasAnyData)
    }

    func testMicrosAreExactAndRejectOverflowOrSubmicros() {
        XCTAssertEqual(APICreditWallet.exactMicros(decimal("0.1") + decimal("0.2")), 300_000)
        XCTAssertEqual(APICreditWallet.exactMicros(decimal("59.370001")), 59_370_001)
        XCTAssertEqual(APICreditWallet.exactMicros(decimal("-0.000001")), -1)
        XCTAssertNil(APICreditWallet.exactMicros(decimal("0.000000001")))
        XCTAssertNil(APICreditWallet.exactMicros(decimal("1000000000000000000")))
    }

    func testGrantIdentityAndStateBoundaries() {
        let expires = grant("opaque-demo-id", expiresInDays: 2)
        XCTAssertEqual(expires.id, grant("opaque-demo-id", expiresInDays: 3).id)
        XCTAssertEqual(expires.id.count, 64)
        XCTAssertNotEqual(expires.id, "opaque-demo-id")
        XCTAssertEqual(expires.state(at: now), .available)
        XCTAssertEqual(expires.state(at: now.addingTimeInterval(2 * 86_400)), .expired)
        XCTAssertEqual(grant("used", state: .usedUp, expiresInDays: 1).state(at: now), .usedUp)
        let upcoming = APICreditGrant(provider: .codex, providerID: "next", kind: .monthly, state: .pending,
                                      remaining: 5, startsAt: now.addingTimeInterval(60))
        XCTAssertEqual(upcoming.state(at: now), .pending)
        XCTAssertEqual(upcoming.state(at: now.addingTimeInterval(60)), .available)
    }

    func testCardRowsPrioritizePositiveWalletsAndOrderVisibleGrantsByExpiry() {
        let near = grant("near", expiresInDays: 3)
        let later = grant("later", expiresInDays: 30)
        let expired = grant("expired", expiresInDays: -1)
        let used = grant("used", state: .usedUp, expiresInDays: 2)
        let pending = grant("pending", state: .pending, expiresInDays: 2)
        let noExpiry = grant("no-expiry")
        let credits = APICredits(wallets: [
            APICreditWallet(unit: "AUD", observedAt: now, total: 0),
            APICreditWallet(unit: "CNY", observedAt: now, total: 40, grants: [later, used, pending, expired]),
            APICreditWallet(unit: "USD", observedAt: now, total: 0, grants: [noExpiry, near]),
        ], source: .consoleSession)
        let result = APICreditCardProjection(credits: credits, now: now)
        XCTAssertEqual(result.rows.prefix(3).map(\.unit), ["CNY", "AUD", "USD"])
        XCTAssertEqual(result.rows.compactMap(\.grant), [pending, near, later, noExpiry])
        XCTAssertTrue(result.rows.first { $0.grant == pending }?.isPending == true)
        XCTAssertEqual(result.rows.filter(\.expiresSoon).compactMap(\.grant), [near])
        XCTAssertEqual(result.nextChangeAt, pending.expiresAt)
        XCTAssertEqual(credits.nextExpiry(at: now), near.expiresAt)
    }

    func testCardRowsDistinguishSameCurrencyWalletsAndGrants() {
        let sharedGrant = grant("shared-fixture-id")
        let credits = APICredits(wallets: [
            .init(unit: "USD", observedAt: now, total: 20, grants: [sharedGrant]),
            .init(unit: "USD", observedAt: now, total: 50, grants: [sharedGrant])
        ], source: .consoleSession)
        let rows = APICreditCardProjection(credits: credits, now: now).rows

        XCTAssertEqual(Set(rows.map(\.id)).count, 4)
        XCTAssertEqual(rows.filter { $0.grant == nil }.map(\.amount), [20, 50])
        XCTAssertEqual(rows.map(\.walletNumber), [1, 2, 1, 2])
    }

    func testDataPredicateMatchesCardRowsForPartialAndExpiredWallets() {
        let wallets = [
            APICreditWallet(unit: "USD", observedAt: now, toppedUp: 1),
            APICreditWallet(unit: "USD", observedAt: now, granted: 1),
            APICreditWallet(unit: "USD", observedAt: now, spend: .init(used: 1, observedAt: now)),
            APICreditWallet(unit: "USD", observedAt: now, grants: [grant("past", expiresInDays: -1)]),
            APICreditWallet(unit: "USD", observedAt: now, grants: [grant("live", expiresInDays: 1)]),
            APICreditWallet(unit: "USD", observedAt: now, total: 0),
        ]
        for (wallet, expected) in zip(wallets, [false, false, false, false, true, true]) {
            let credits = APICredits(wallets: [wallet], source: .manual)
            XCTAssertEqual(credits.hasAmounts(at: now), expected)
            XCTAssertEqual(!APICreditCardProjection(credits: credits, now: now).rows.isEmpty, expected)
        }
    }

    @MainActor
    func testDisplayCacheReusesRowsUntilWalletLocaleOrExpiryChanges() {
        let cache = APICreditDisplayCache()
        let locale = Locale(identifier: "en_US")
        let near = grant("near", expiresInDays: 1)
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: now, total: 1, grants: [near])],
                                 source: .manual)
        let first = cache.reading(for: credits, locale: locale, now: now)
        XCTAssertEqual(first.rows.count, 2)
        XCTAssertTrue(first === cache.reading(for: credits, locale: locale, now: now.addingTimeInterval(1)))
        XCTAssertFalse(first === cache.reading(for: credits, locale: Locale(identifier: "fr_FR"), now: now))
        let changed = APICredits(wallets: [.init(unit: "USD", observedAt: now, total: 2)], source: .manual)
        XCTAssertFalse(first === cache.reading(for: changed, locale: locale, now: now))
        let expired = cache.reading(for: credits, locale: locale, now: now.addingTimeInterval(86_400))
        XCTAssertFalse(first === expired)
        XCTAssertEqual(expired.rows.count, 1)
    }

    @MainActor
    func testConsoleGrantKindsRemainAvailableToTheView() {
        let cache = APICreditDisplayCache()
        let grants: [APICreditGrant] = [.promotional, .purchased, .other].map { kind in
            APICreditGrant(provider: .codex, providerID: kind.rawValue, kind: kind, state: .available, remaining: 1)
        }
        let credits = APICredits(wallets: [.init(unit: "USD", observedAt: now, total: 3, grants: grants)],
                                 source: .consoleSession)
        let rows = cache.reading(for: credits, locale: .current, now: now).rows
        XCTAssertNil(rows.first?.grant)
        XCTAssertEqual(Set(rows.compactMap { $0.grant?.kind }), [.promotional, .purchased, .other])
    }

    private func grant(_ id: String, state: APICreditGrant.State = .available, expiresInDays: Int? = nil) -> APICreditGrant {
        APICreditGrant(provider: .codex, providerID: id, kind: .subscriptionGrant, state: state,
                       name: "Sample Grant", remaining: 1, limit: 3,
                       expiresAt: expiresInDays.map { now.addingTimeInterval(Double($0) * 86_400) })
    }

    private func decimal(_ value: String) -> Decimal {
        Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))!
    }
}
