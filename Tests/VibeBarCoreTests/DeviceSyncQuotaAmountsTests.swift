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
    func testCodexUnboundOrMismatchedReadingPublishesPercentagesOnly() throws {
        let identity = AccountIdentity(id: "fixture-slot", tool: .codex, accountId: "fixture-account-a", source: .cliDetected)
        var snapshot = AccountQuota(accountId: identity.id, tool: .codex,
            buckets: [.init(id: "weekly", title: "Weekly", shortLabel: "Week", usedPercent: 25)], queriedAt: date(now),
            providerExtras: .init(tool: .codex, subscriptionCredits: .codex(balance: 5), subscriptionCreditsObservedAt: date(now)),
            resetCredits: ResetCredits(availableCount: 1).observed(at: date(now)))
        for sourceID in [nil, "fixture-account-b", "fixture-account-a"] {
            if let sourceID { snapshot.bindAmountProviderID(sourceID) }
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: snapshot)
            let entry = try XCTUnwrap(SyncQuota.publishableEntry(local, scalar: Data(repeating: 1, count: 32),
                                                                 device: "fixture", now: now, includeAmounts: true))
            XCTAssertEqual(entry.buckets.first?.usedPercent, 25)
            XCTAssertEqual(entry.credits != nil, sourceID == identity.accountId)
            XCTAssertEqual(entry.resetCredits != nil, sourceID == identity.accountId)
        }
    }

    func testReconciliationKeepsNewerBalanceAndInventoryAndAcceptsNewerSpend() throws {
        func entry(fetched: Int64, observed: Int64, spendAt: Int64, total: Int64) throws -> SyncQuota.Entry {
            let wallet = try XCTUnwrap(SyncQuotaWallet(wire: .object([
                "class": .string("api"), "unit": .string("USD"), "total_micros": .int(total),
                "topped_up_micros": .int(total), "granted_micros": .int(0), "observed_at": .int(observed),
                "spend": .object(["period": .string("month"), "period_start": .int(now - 900),
                                  "used_micros": .int(total), "observed_at": .int(spendAt)])
            ]), now: now))
            let money = SyncQuotaMoney(unit: "USD", limitMicros: total, remainingMicros: total / 2, observedAt: observed)
            return .init(tool: .deepSeek, accountHash: String(repeating: "A", count: 43), fetchedAt: fetched, plan: nil,
                buckets: [.init(id: "weekly", title: "Weekly", shortLabel: "Week", usedPercent: 50, money: money)],
                resetCredits: .init(observedAt: observed, available: total / 100), credits: [wallet])
        }
        let published = try entry(fetched: now - 10, observed: now - 10, spendAt: now - 20, total: 100)
        let earlier = try entry(fetched: now - 60, observed: now - 60, spendAt: now, total: 200)
        let retained = published.reconcilingAmounts(with: earlier, now: now, keepQuota: true)
        XCTAssertEqual(retained.buckets.first?.money?.limitMicros, 100)
        XCTAssertEqual(retained.credits?.first?.totalMicros, 100)
        XCTAssertEqual(retained.credits?.first?.toppedUpMicros, 100)
        XCTAssertEqual(retained.credits?.first?.spend?.usedMicros, 200)
        XCTAssertEqual(retained.resetCredits?.available, 1)
        let newerPercentage = try entry(fetched: now, observed: now - 60, spendAt: now, total: 200)
        let replaced = published.reconcilingAmounts(with: newerPercentage, now: now, keepQuota: false)
        XCTAssertNil(replaced.buckets.first?.money)
        XCTAssertEqual(replaced.credits?.first?.totalMicros, 100)
    }

    func testMalformedProviderResetCountsAreUnknown() throws {
        for value in ["-1", "true", "0.25", #""bad""#] {
            let claude = Data("""
            {"cedar_ember":{"grants":[{"id":"fixture-grant","resets_left":\(value)}]}}
            """.utf8)
            XCTAssertNil(ClaudeResetCreditsParser.parse(data: claude, buckets: [], now: date(now)))
        }
        for value in ["true", "0.25"] {
            XCTAssertNil(CodexResponseParser.parseResetCreditsAvailableCount(data: Data("""
            {"rate_limit_reset_credits":{"available_count":\(value)}}
            """.utf8)))
            XCTAssertNil(CodexResetCreditsFetcher.parse(data: Data("""
            {"available_count":\(value)}
            """.utf8), now: date(now)))
        }
    }

}

extension DeviceSyncQuotaAmountsTests {
    func testPublicationLabelsKeepStablePlanModelAndWindowSemantics() throws {
        struct Example {
            let provider: ToolType
            let id: String
            let group: String?
            let expectedGroup: String?
            var title = "Model M2.5"
            var shortLabel = "5h"
            var window = 18_000
            var plan: String? = "Pro 2"
            var expectedPlan: String? = "Pro 2"
        }
        let examples: [Example] = [
            .init(provider: .openRouter, id: "openrouter.key", group: "$1.25 / $5.00", expectedGroup: nil,
                  plan: "$5 cap", expectedPlan: nil),
            .init(provider: .openRouter, id: "openrouter.credits", group: "$3.00 left", expectedGroup: nil,
                  plan: "API key label", expectedPlan: nil),
            .init(provider: .kiro, id: "kiro.credits", group: "12 / 50 covered", expectedGroup: nil),
            .init(provider: .kiro, id: "kiro.bonus", group: "7 / 20 credits", expectedGroup: nil),
            .init(provider: .kilo, id: "kilo.credits", group: "7/20 credits", expectedGroup: nil,
                  plan: "Pro 2 · Auto top-up: $5", expectedPlan: "Pro 2 · Auto top-up: enabled"),
            .init(provider: .kilo, id: "kilo.pass", group: "$2 / $5 (+ $3 bonus)", expectedGroup: nil,
                  plan: "Auto top-up: $5", expectedPlan: "Auto top-up: enabled"),
            .init(provider: .minimax, id: "minimax.coding.0.m2-5", group: "70/100 · 5 hours", expectedGroup: "5 hours"),
            .init(provider: .minimax, id: "minimax.weekly", group: "70% left · weekly", expectedGroup: "weekly"),
            .init(provider: .minimax, id: "minimax.service", group: "70/100 left", expectedGroup: nil),
            .init(provider: .claude, id: "daily_routines", group: "Daily Routines", expectedGroup: "Daily Routines",
                  title: "Today · 4 / 15", shortLabel: "4/15", window: 86_400),
            .init(provider: .warp, id: "warp.credits", group: "60 / 100 credits", expectedGroup: nil),
            .init(provider: .warp, id: "warp.credits", group: "Unlimited", expectedGroup: "Unlimited"),
            .init(provider: .warp, id: "warp.bonus", group: "7 bonus left · expires Jan 5", expectedGroup: nil),
            .init(provider: .museAgent, id: "weekly", group: nil, expectedGroup: nil,
                  plan: "Pro 2 · Additional tokens: 70 / 100", expectedPlan: "Pro 2"),
            .init(provider: .museAgent, id: "weekly", group: nil, expectedGroup: nil,
                  plan: "Provider top-up row: 70 / 100", expectedPlan: nil)
        ]
        let formattedKiloPlan = "Kilo Pro 2 · Auto Top Up: $5"
        XCTAssertEqual(SyncQuotaPublicationLabels.plan(formattedKiloPlan, provider: "kilo"),
                       "Kilo Pro 2 · Auto top-up: enabled")
        let now: Int64 = 1_900_000_000
        for example in examples {
            let identity = AccountIdentity(id: "fixture", tool: example.provider, source: .cliDetected)
            let bucket = QuotaBucket(id: example.id, title: example.title, shortLabel: example.shortLabel,
                usedPercent: 20, rawWindowSeconds: example.window, groupTitle: example.group)
            let quota = AccountQuota(accountId: identity.id, tool: identity.tool, buckets: [bucket],
                                     plan: example.plan, queriedAt: Date(timeIntervalSince1970: Double(now)))
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: quota, planLabel: example.plan)
            for includesAmounts in [false, true] {
                let entry = try XCTUnwrap(SyncQuota.entry(local, scalar: Data(count: 32), device: "fixture", now: now,
                                                          includeAmounts: includesAmounts))
                XCTAssertEqual(entry.plan, example.expectedPlan, example.id)
                XCTAssertEqual(entry.extras.planLabel, example.expectedPlan, example.id)
                let published = try XCTUnwrap(entry.buckets.first)
                XCTAssertEqual(published.groupTitle, example.expectedGroup, example.id)
                XCTAssertEqual(published.title, example.id == "daily_routines" ? "Today" : example.title, example.id)
                XCTAssertEqual(published.shortLabel, example.id == "daily_routines" ? "Routines" : bucket.shortLabel, example.id)
                XCTAssertEqual(published.id, example.id)
                let localProjection = SyncQuota.entry(local, scalar: Data(count: 32), device: "fixture", now: now,
                                                     publicationLabels: false)
                XCTAssertEqual(localProjection?.buckets.first?.groupTitle, example.group)
                XCTAssertEqual(localProjection?.buckets.first?.shortLabel, bucket.shortLabel)
            }
        }
    }
}
