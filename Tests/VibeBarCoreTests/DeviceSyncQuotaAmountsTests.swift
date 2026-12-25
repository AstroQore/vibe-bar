import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncQuotaAmountsTests: XCTestCase {
    private let now: Int64 = 1_800_000_000
    private func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

    func testLegacyCacheKeepsFiguresForDisplayOnly() throws {
        let raw = Data("""
        {"used":20,"limit":100,"currencyCode":"USD","isEstimated":false}
        """.utf8)
        let old = try JSONDecoder().decode(QuotaAmount.self, from: raw)
        XCTAssertEqual(old.remaining, 80)
        XCTAssertNil(old.unit)
        XCTAssertNil(old.observedAt)
        XCTAssertNil(SyncQuota.money(old, usedPPM: 200_000, now: now))
        let reset = try JSONDecoder().decode(ResetCredits.self, from: Data(#"{"availableCount":0}"#.utf8))
        XCTAssertEqual(reset.availableCount, 0)
        XCTAssertNil(SyncQuota.resetInventory(reset, bucketIDs: [], now: now))
    }

    func testMoneyRequiresProviderUnitValidRangeAndAge() throws {
        func money(used: Double, at: Int64, unit: QuotaAmount.Unit = .credits, estimated: Bool = false) -> SyncQuotaMoney? {
            SyncQuota.money(QuotaAmount(used: used, limit: 100.0, isEstimated: estimated, unit: unit, observedAt: date(at)),
                            usedPPM: used > 100 ? 1_000_000 : 0, now: now)
        }
        XCTAssertNotNil(money(used: 0, at: now - 2_592_000))
        XCTAssertNil(money(used: 0, at: now - 2_592_001))
        XCTAssertNil(money(used: 0, at: now + 301))
        XCTAssertNil(money(used: 0, at: now, unit: .other))
        XCTAssertNil(money(used: -0.01, at: now))
        XCTAssertNil(money(used: 100.01, at: now))
        XCTAssertNil(money(used: .infinity, at: now))
        XCTAssertNil(money(used: 0, at: now, estimated: true))
        let negative = try XCTUnwrap(QuotaAmount(used: -1.0, limit: 100.0, unit: .credits, observedAt: date(now)))
        let restored = try JSONDecoder().decode(QuotaAmount.self, from: JSONEncoder().encode(negative))
        XCTAssertEqual(restored.used, 0)
        XCTAssertNil(SyncQuota.money(restored, usedPPM: 0, now: now))
    }

    func testResetZeroPartialExpiryAndSameDayClearsSurviveCarry() throws {
        let buckets = ["five_hour", "weekly"].map {
            QuotaBucket(id: $0, title: $0, shortLabel: $0, usedPercent: 20)
        }
        let empty = try XCTUnwrap(ClaudeResetCreditsParser.parse(
            data: Data(#"{"cedar_ember":{"grants":[]}}"#.utf8), buckets: buckets, now: date(now)))
        XCTAssertEqual(SyncQuota.resetInventory(empty, bucketIDs: [], now: now)?.available, 0)
        let expiry = date(now + 300).ISO8601Format()
        let raw = Data("""
        {"cedar_ember":{"grants":[
          {"id":"synthetic-one","resets_left":1,"ends_at":"\(expiry)","clears":["five_hour","five_hour"]},
          {"id":"synthetic-two","resets_left":1,"ends_at":"\(expiry)","clears":["seven_day"]},
          {"id":"synthetic-three","resets_left":1}
        ]}}
        """.utf8)
        let read = try XCTUnwrap(ClaudeResetCreditsParser.parse(data: raw, buckets: buckets, now: date(now)))
        XCTAssertNil(read.availableExpirations)
        let carried = read.carriedForward(now: date(now + 500))
        XCTAssertEqual(carried.availableCount, 1)
        let published = try XCTUnwrap(SyncQuota.resetInventory(carried, bucketIDs: buckets.map(\.id), now: now + 500))
        XCTAssertEqual(published.available, 3)
        XCTAssertEqual(published.observedAt, now)
        XCTAssertEqual(published.credits?.map(\.clears), [["five_hour"], ["weekly"]])
        XCTAssertEqual(SyncQuota.resetInventory(read, bucketIDs: ["weekly"], now: now)?.credits?.map(\.clears),
                       [nil, ["weekly"]])
    }

    func testWalletOnlyAndIndependentSpendAge() throws {
        let grant = APICreditGrant(provider: .deepSeek, providerID: "synthetic-grant", kind: .promotional,
                                   state: .available, remaining: 2, expiresAt: date(now - 1), scope: "synthetic scope")
        let first = APICreditWallet(unit: "USD", observedAt: date(now - 2_592_001), total: 5, grants: [grant],
                                    spend: .init(used: 9, limit: 3, observedAt: date(now), periodStart: date(now - 2_700_000)))
        let second = APICreditWallet(unit: "credits", observedAt: date(now), total: -2, grants: [grant],
                                     spend: .init(used: 9, observedAt: date(now - 2_592_001), periodStart: date(now - 3_000_000)))
        let identity = AccountIdentity(id: "fixture-wallet", tool: .deepSeek, source: .localProbe)
        let extras = ProviderExtras(tool: .deepSeek, apiCredits: .init(wallets: [first, second], source: .officialAPI))
        let local = DeviceSyncLocalQuota(identity: identity, snapshot: .init(
            accountId: identity.id, tool: identity.tool, buckets: [], queriedAt: date(now), providerExtras: extras))
        let scalar = Data(repeating: 0x23, count: 32)
        XCTAssertNil(SyncQuota.publishableEntry(local, scalar: scalar, device: "fixture", now: now))
        let entry = try XCTUnwrap(SyncQuota.publishableEntry(local, scalar: scalar, device: "fixture", now: now, includeAmounts: true))
        XCTAssertEqual(entry.wire(now: now)["buckets"], .array([]))
        XCTAssertTrue(entry.extras.deviceLocal)
        XCTAssertEqual(entry.credits?.count, 2)
        XCTAssertNil(entry.credits?.first?.totalMicros)
        XCTAssertEqual(entry.credits?.first?.observedAt, now)
        XCTAssertEqual(entry.credits?.first?.spend?.usedMicros, 9_000_000)
        XCTAssertEqual(entry.credits?.last?.totalMicros, -2_000_000)
        XCTAssertNil(entry.credits?.last?.spend)
        XCTAssertEqual(entry.credits?.last?.grants?.first?.state, .available)
        XCTAssertEqual(entry.credits?.last?.grants?.first?.expiresAt, now - 1)
        XCTAssertFalse(String(decoding: try entry.wire(now: now).encoded(), as: UTF8.self).contains("synthetic"))
    }

    func testAmountComparisonUsesSixHoursAndIndependentSpendTime() throws {
        func entry(balance: Int64 = 5, at: Int64, spendAt: Int64, lastAttemptAt: Date? = nil) throws -> SyncQuota.Entry {
            let wallet = try XCTUnwrap(SyncQuotaWallet(wire: .object([
                "class": .string("api"), "unit": .string("USD"), "total_micros": .int(balance), "observed_at": .int(at),
                "spend": .object(["period": .string("month"), "period_start": .int(now - 90_000),
                                  "used_micros": .int(5), "observed_at": .int(spendAt)])
            ]), now: now))
            return .init(tool: .deepSeek, accountHash: String(repeating: "A", count: 43), fetchedAt: now, plan: nil,
                         buckets: [], extras: .init(lastAttemptAt: lastAttemptAt), credits: [wallet])
        }
        let before = now - 22_000
        let old = try entry(at: before, spendAt: before)
        XCTAssertFalse(try entry(at: before + 21_600, spendAt: before + 21_600, lastAttemptAt: date(now))
            .differsForPublication(from: old, now: now))
        XCTAssertTrue(try entry(at: before + 21_601, spendAt: before).differsForPublication(from: old, now: now))
        XCTAssertTrue(try entry(at: before, spendAt: before + 21_601).differsForPublication(from: old, now: now))
        XCTAssertTrue(try entry(balance: 6, at: before, spendAt: before).differsForPublication(from: old, now: now))
    }
}
