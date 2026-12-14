import Foundation
import XCTest
@testable import VibeBarCore

final class SubscriptionCreditsTests: XCTestCase {
    func testCodexBalanceIsNeitherDollarsNorResets() throws {
        let data = Data(#"{"credits":{"balance":"12345.6789","unlimited":false},"rate_limit_reset_credits":{"available_count":1}}"#.utf8)
        let extras = try XCTUnwrap(CodexResponseParser.parseCredits(data: data))
        XCTAssertEqual(extras.subscriptionCredits, .codex(balance: 12345.6789))
        XCTAssertNil(extras.creditsRemainingUSD)
        XCTAssertEqual(CodexResponseParser.parseResetCreditsAvailableCount(data: data), 1)
        let zero = Data(#"{"credits":{"balance":0,"has_credits":false}}"#.utf8)
        XCTAssertEqual(CodexResponseParser.parseCredits(data: zero)?.subscriptionCredits, .codex(balance: 0))
        for raw in ["null", "true", "-1", #""NaN""#, #""inf""#, #""invalid""#] {
            XCTAssertNil(CodexResponseParser.parseCredits(data: Data(#"{"credits":{"balance":\#(raw)}}"#.utf8)))
        }
        XCTAssertNil(CodexResponseParser.parseCredits(data: Data(#"{"credits":{"unlimited":true,"balance":0}}"#.utf8)))
        XCTAssertNil(CodexResponseParser.parseCredits(data: Data("{}".utf8)))
    }

    private let usage = """
    {"seven_day":{"utilization":40},"extra_usage":{"is_enabled":false},
     "maple_sundial":{"started":true,"limit_dollars":500,"remaining_dollars":320.75,
       "resets_at":"2030-01-08T00:00:00Z","ends_at":"2030-01-15T00:00:00Z",
       "daily_limit_dollars":75,"daily_remaining_dollars":0,
       "daily_resets_at":"2030-01-02T13:15:00.149067+00:00","daily_limit_unsure":false},
     "iguana_necktie":{"limit_dollars":100,"used_dollars":15.5,"resets_at":"2030-01-20T00:00:00Z"}}
    """

    private func promotions(_ json: String) throws -> [SubscriptionCredits.Promotion] {
        let extras = ClaudeResponseParser.parseExtraUsage(data: Data(json.utf8))
        guard case .claude(_, let rows) = extras?.subscriptionCredits else {
            XCTFail("Expected Claude credits")
            return []
        }
        return rows
    }

    func testDailyExhaustionDoesNotConsumeWeeklyOrCloudBalances() throws {
        let rows = try promotions(usage)
        XCTAssertEqual(rows.map(\.kind), [.duetDaily, .duetWeekly, .cloud])
        XCTAssertEqual(rows.map(\.remainingUSD), [0, 320.75, 84.5])
        XCTAssertEqual(rows.map(\.limitUSD), [75, 500, 100])
        let daily = try XCTUnwrap(rows.first { $0.kind == .duetDaily })
        let reset = try XCTUnwrap(daily.resetsAt)
        XCTAssertTrue(daily.isCurrent(at: reset.addingTimeInterval(-1)))
        XCTAssertEqual(rows.filter { $0.isCurrent(at: reset) }.map(\.kind), [.duetWeekly, .cloud])
        XCTAssertNil(rows.last?.resetsAt)
        let overlapping = try promotions(usage.replacingOccurrences(of: "2030-01-02", with: "2030-01-09"))
        let weeklyReset = try XCTUnwrap(overlapping.first { $0.kind == .duetWeekly }?.resetsAt)
        XCTAssertEqual(SubscriptionCredits.currentPromotions(overlapping, at: weeklyReset).map(\.kind), [.cloud])
        XCTAssertFalse(rows.contains { $0.isCurrent(at: .distantFuture) })
        XCTAssertEqual(try ClaudeResponseParser.parse(data: Data(usage.utf8), now: reset).map(\.id),
                       ["weekly", "duet_weekly"])
    }

    func testDuetUsesTwoNativeWindowsAndSharesOneGroup() throws {
        let now = try Date("2030-01-02T10:00:00Z", strategy: .iso8601)
        let buckets = try ClaudeResponseParser.parse(data: Data(usage.utf8), now: now)
        let split = QuotaBucketGroups.split(buckets)
        XCTAssertEqual(split.primary.map(\.id), ["weekly"])
        XCTAssertEqual(split.groups.map(\.title), ["Duet"])
        let duet = try XCTUnwrap(split.groups.first).buckets
        XCTAssertEqual(duet.map(\.id), ["duet_daily", "duet_weekly"])
        XCTAssertEqual(duet.map(\.title), ["Daily", "Weekly"])
        XCTAssertEqual(duet.map(\.rawWindowSeconds), [86_400, 604_800])
        XCTAssertEqual(duet.first?.remainingPercent, 0)
        XCTAssertEqual(try XCTUnwrap(duet.last?.usedPercent), 35.85, accuracy: 0.00001)
        XCTAssertNotEqual(duet.first?.resetAt, duet.last?.resetAt)
        XCTAssertTrue(duet.allSatisfy { UsagePace.compute(bucket: $0, now: now) != nil })
        XCTAssertTrue(ClaudeResetCreditsParser.bucketIDsCleared(by: "seven_day_overage_included",
                                                               in: duet.map(\.id)).isEmpty)
        let fields = MenuBarFieldCatalog.claudeFields.filter { duet.map(\.id).contains($0.bucketId) }
        XCTAssertEqual(fields.map(\.bucketId), duet.map(\.id))
        XCTAssertEqual(MenuBarFieldCatalog.runs(fields, merging: true).map(\.groupKey), ["claude.duet"])
    }

    func testSyncedQuotaPreservesOlderPeerCompatibilityWithoutStaleDollarCaptions() throws {
        let now = try Date("2030-01-02T10:00:00Z", strategy: .iso8601)
        let data = Data(usage.utf8)
        let local = AccountQuota(accountId: "demo", tool: .claude,
            buckets: try ClaudeResponseParser.parse(data: data, now: now),
            providerExtras: ClaudeResponseParser.parseExtraUsage(data: data))
        let weekly = try XCTUnwrap(try promotions(usage).first { $0.kind == .duetWeekly })
        let source = DeviceSyncOrigin(deviceID: "peer", isRemote: true)
        func overlay(_ buckets: [DeviceSyncQuotaBucket]) -> AccountQuota {
            DeviceSyncQuotaSnapshot(accountHash: "h", tool: .claude, plan: nil, buckets: buckets,
                                    fetchedAt: now, source: source).overlay(on: local, accountID: "demo")
        }
        let older = overlay([.init(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: 20)])
        XCTAssertEqual(older.buckets.map(\.id), ["weekly", "duet_daily", "duet_weekly"])
        XCTAssertTrue(weekly.matches(try XCTUnwrap(older.bucket(id: "duet_weekly"))))
        let newer = overlay([.init(id: "duet_weekly", title: "Weekly", shortLabel: "W", groupTitle: "Duet",
                                   usedPercent: 85, resetAt: weekly.resetsAt)])
        XCTAssertNil(newer.bucket(id: "duet_daily"))
        XCTAssertFalse(weekly.matches(try XCTUnwrap(newer.bucket(id: "duet_weekly"))))
        XCTAssertTrue(newer.removingExpiredGrants(at: .distantFuture).buckets.isEmpty)
    }

    func testSyncedFinalDuetWindowExpiresWithoutLocalWallet() throws {
        let now = try Date("2030-01-02T10:00:00Z", strategy: .iso8601)
        let end = try Date("2030-01-03T00:00:00Z", strategy: .iso8601)
        let data = Data(usage.replacingOccurrences(of: "2030-01-15", with: "2030-01-03").utf8)
        let identity = AccountIdentity(id: "sample", tool: .claude, source: .oauthCLI)
        let quota = AccountQuota(accountId: identity.id, tool: .claude,
            buckets: try ClaudeResponseParser.parse(data: data, now: now), queriedAt: now)
        let stamp = Int64(now.timeIntervalSince1970)
        let entry = try XCTUnwrap(SyncQuota.entry(.init(identity: identity, snapshot: quota),
            scalar: Data(repeating: 7, count: 32), device: "peer", now: stamp))
        let wire = SyncQuota.Record(publishedAt: stamp, entries: [entry]).wire
        let decoded = try XCTUnwrap(SyncQuota.Record(wire, now: stamp)?.entries.first)
        let received = decoded.snapshot(source: .init(deviceID: "peer", isRemote: true))
            .overlay(on: nil, accountID: identity.id)
        let window = try XCTUnwrap(received.bucket(id: "duet_weekly"))
        XCTAssertNil(window.resetAt)
        XCTAssertEqual(window.grantExpiresAt, end)
        XCTAssertNil(received.providerExtras)
        XCTAssertNotNil(received.removingExpiredGrants(at: end.addingTimeInterval(-1)).bucket(id: "duet_weekly"))
        XCTAssertEqual(received.removingExpiredGrants(at: end).buckets.map(\.id), ["weekly"])
    }

    func testDuetExpiryAndUncertainDailyLimit() throws {
        let end = try Date("2030-01-03T00:00:00Z", strategy: .iso8601)
        let modified = usage.replacingOccurrences(of: "2030-01-15", with: "2030-01-03")
            .replacingOccurrences(of: "\"daily_limit_unsure\":false", with: "\"daily_limit_unsure\":true")
        let data = Data(modified.utf8)
        let before = try ClaudeResponseParser.parse(data: data, now: end.addingTimeInterval(-43_200))
        XCTAssertEqual(before.map(\.id), ["weekly", "duet_weekly"])
        XCTAssertNil(before.last?.resetAt)
        let cached = AccountQuota(accountId: "demo", tool: .claude, buckets: before,
                                  providerExtras: ClaudeResponseParser.parseExtraUsage(data: data))
        XCTAssertEqual(cached.removingExpiredGrants(at: end.addingTimeInterval(-1)).buckets, before)
        XCTAssertEqual(cached.removingExpiredGrants(at: end).buckets.map(\.id), ["weekly"])
        XCTAssertEqual(try ClaudeResponseParser.parse(data: data, now: end).map(\.id), ["weekly"])
    }

    func testInvalidAndInactiveGrantsAreIndependent() throws {
        let inactive = usage.replacingOccurrences(of: "\"started\":true", with: "\"started\":false")
        XCTAssertEqual(try promotions(inactive).map(\.kind), [.cloud])
        let partial = usage.replacingOccurrences(of: "\"daily_remaining_dollars\":0", with: "\"daily_remaining_dollars\":null")
        XCTAssertEqual(try promotions(partial).map(\.kind), [.duetWeekly, .cloud])
        let locked = usage.replacingOccurrences(of: "\"used_dollars\":15.5", with: "\"locked_reason\":\"locked\",\"remaining_dollars\":50")
        XCTAssertEqual(try promotions(locked).map(\.kind), [.duetDaily, .duetWeekly])
        let ended = usage.replacingOccurrences(of: "2030-01-15", with: "2029-12-31")
        let now = try Date("2030-01-01T00:00:00Z", strategy: .iso8601)
        XCTAssertEqual(try promotions(ended).filter { $0.isCurrent(at: now) }.map(\.kind), [.cloud])
    }

    func testWalletAndEnabledMonthlySpendUseCents() {
        let prepaid = ClaudeResponseParser.prepaidBalanceUSD(data: Data(#"{"currency":"usd","amount":1290}"#.utf8))
        XCTAssertEqual(prepaid, 12.9)
        for currency in ["null", #""EUR""#] {
            XCTAssertNil(ClaudeResponseParser.prepaidBalanceUSD(data: Data(#"{"currency":\#(currency),"amount":0}"#.utf8)))
        }
        let data = Data(#"{"extra_usage":{"currency":"USD","used_credits":50,"monthly_limit":5000,"is_enabled":true}}"#.utf8)
        let extras = ClaudeResponseParser.parseExtraUsage(data: data, prepaidUSD: prepaid)
        XCTAssertEqual(extras?.subscriptionCredits, .claude(prepaidUSD: 12.9, promotions: []))
        XCTAssertEqual(extras?.extraUsageSpendUSD, 0.5)
        XCTAssertEqual(extras?.extraUsageLimitUSD, 50)
    }

    func testCacheKeepsNumericObservationsAndToleratesUnknownCreditShape() throws {
        let extras = try XCTUnwrap(ClaudeResponseParser.parseExtraUsage(data: Data(usage.utf8)))
        let quota = AccountQuota(accountId: "private-id", tool: .claude,
            buckets: try ClaudeResponseParser.parse(data: Data(usage.utf8)), providerExtras: extras)
        let data = try JSONEncoder().encode(QuotaCacheStore.StoredQuota(quota))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-id"))
        let stored = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: data)
        XCTAssertEqual(stored.quota(accountId: "a").providerExtras?.subscriptionCredits, extras.subscriptionCredits)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["subscriptionCredits"] = "unknown"
        let copy = try JSONDecoder().decode(QuotaCacheStore.StoredQuota.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(copy.subscriptionCredits)
        XCTAssertEqual(copy.buckets, quota.buckets)
    }
}
