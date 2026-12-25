import Foundation
import XCTest
@testable import VibeBarSyncKit

final class DeviceSyncViewerAmountLayoutTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let epoch: Int64 = 1_800_000_000

    private func account(_ tag: String, tool: ToolType = .cursor, device: String = "device-a",
                         offset: TimeInterval = 0, local: Bool = false, buckets: [SyncViewQuotaBucket] = [],
                         wallets: [SyncViewQuotaWallet] = [],
                         inventory: SyncViewAmount<SyncViewResetCredits>? = nil) -> SyncViewQuotaAccount {
        .init(tool: tool, account: tag, plan: nil, fetchedAt: now.addingTimeInterval(offset),
              buckets: buckets, device: device, isDeviceLocal: local, wallets: wallets, resetCredits: inventory)
    }

    private func bucket(_ id: String = "weekly", group: String? = nil, percent: Double = 20,
                        reset: TimeInterval = 100, money: SyncViewAmount<SyncQuotaMoney>? = nil,
                        estimates: [SyncQuotaWindowEstimateSource] = []) -> SyncViewQuotaBucket {
        .init(id: id, title: "Weekly", shortLabel: "Week", groupTitle: group, usedPercent: percent,
              resetAt: now.addingTimeInterval(reset), windowSeconds: 86_400, money: money, windowEstimates: estimates)
    }

    private func wallet(_ total: Int64, device: String = "device-a", observedAt: Date? = nil,
                        grants: [SyncQuotaWallet.Grant]? = nil,
                        spend: SyncViewAmount<SyncQuotaWallet.Spend>? = nil) -> SyncViewQuotaWallet {
        .init(walletClass: .subscription, unit: "credits",
              balance: .init(value: .init(totalMicros: total, grants: grants), device: device, observedAt: observedAt ?? now),
              spend: spend)
    }

    private func members(_ quota: SyncViewQuota, at clock: Date? = nil) -> [SyncQuotaLayout.Member] {
        let layout = SyncQuotaLayout.make(quota, now: clock ?? now)
        return SyncQuotaLayout.Section.allCases.flatMap { layout.companies(in: $0).flatMap(\.members) }
    }

    func testRowlessWalletAndScopedCursorRowsKeepExactlyOneAmountMember() {
        let rowless = account("rowless", tool: .deepSeek, wallets: [wallet(12)])
        let scoped = account("scoped", buckets: [bucket("grok_bot_weekly")], wallets: [wallet(34)])
        let entries = members(.init(accounts: [rowless, scoped]))
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.filter { !$0.amounts.isEmpty }.map(\.id).sorted(), [rowless.id, scoped.id].sorted())
        XCTAssertTrue(entries.filter { !$0.amounts.isEmpty }.allSatisfy { $0.rows.isEmpty })
        XCTAssertEqual(entries.first { !$0.rows.isEmpty }?.subProvider, "Grok Bot")
    }

    func testOriginallyEmptyAccountKeepsItsMember() throws {
        let entry = try XCTUnwrap(members(.init(accounts: [account("empty")])).first)
        XCTAssertTrue(entry.rows.isEmpty)
        XCTAssertTrue(entry.amounts.isEmpty)
    }

    func testFullyHiddenAccountDoesNotAffectCompanyBadge() throws {
        let shown = SyncViewQuotaAccount(tool: .codex, account: "shown", plan: "pro", fetchedAt: now,
                                        buckets: [bucket()], device: "device-a")
        let hidden = SyncViewQuotaAccount(tool: .codex, account: "hidden", plan: "prolite", fetchedAt: now,
                                          buckets: [bucket("daily")], device: "device-b")
        let choices = SyncQuotaPresentation(hiddenBuckets: [.init(provider: "codex", target: .bucket("daily"))])
        let company = try XCTUnwrap(SyncQuotaLayout.make(.init(accounts: [shown, hidden], presentation: choices),
                                                        now: now).primary.first)
        XCTAssertEqual(company.members.map(\.id), [shown.id])
        XCTAssertEqual(company.plan, shown.displayPlan)
        XCTAssertNil(company.members.first?.sourceLabel)
    }

    func testMemberCopiesStripAmountsAndExpiredInventoryDoesNotGoNegative() throws {
        let value = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 100, remainingMicros: 80, observedAt: epoch))
        let money = SyncViewAmount(value: value, device: "device-a", observedAt: now)
        let inventory = SyncViewAmount(value: SyncViewResetCredits(available: 0, credits: [.init(expiresAt: now)]),
                                       device: "device-a", observedAt: now)
        let original = account("raw", buckets: [bucket(money: money)], wallets: [wallet(15)], inventory: inventory)
        let choices = SyncQuotaPresentation(hiddenAmounts: [.init(provider: "cursor", amountClass: .subscriptionCredits),
                                                             .init(provider: "cursor", amountClass: .extraUsage)])
        let entry = try XCTUnwrap(members(.init(accounts: [original], presentation: choices)).first)
        for reading in [entry.account, entry.foldedAccount.account, entry.foldedAccount.identityReading] + entry.foldedAccount.readings {
            XCTAssertTrue(reading.wallets.isEmpty)
            XCTAssertNil(reading.resetCredits)
            XCTAssertTrue(reading.buckets.allSatisfy { $0.money == nil && $0.windowEstimates.isEmpty })
        }
        XCTAssertNil(entry.rows.first?.money)
        XCTAssertTrue(entry.amounts.first?.wallets.isEmpty == true)
        XCTAssertEqual(entry.amounts.first?.resetCredits?.value.available, 0)
        XCTAssertEqual(entry.amounts.first?.resetCredits?.value.credits, [])
    }

    func testCachedReadingAgeExpiresAllItsAmounts() throws {
        let money = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 100, remainingMicros: 80, observedAt: epoch))
        let reading = account("aged", offset: -30 * 86_400, buckets: [
            bucket(money: .init(value: money, device: "device-a", observedAt: now))
        ], wallets: [wallet(12)])
        let cached = SyncViewQuota(accounts: [reading])
        let before = try XCTUnwrap(members(cached).first)
        XCTAssertNotNil(before.rows.first?.money)
        XCTAssertFalse(before.amounts.isEmpty)
        let expiry = try XCTUnwrap(before.nextAmountChange(after: now))
        XCTAssertLessThan(expiry.timeIntervalSince(now), 1)
        let after = try XCTUnwrap(members(cached, at: expiry).first)
        XCTAssertNil(after.rows.first?.money)
        XCTAssertTrue(after.amounts.isEmpty)
    }

    func testSharedPoolKeepsAmountsAndEstimateWhenPercentageInvalidatesMoney() throws {
        let value = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 100, remainingMicros: 80, observedAt: epoch))
        let money = SyncViewAmount(value: value, device: "device-a", observedAt: now, endsAt: now.addingTimeInterval(100))
        let estimate = SyncQuotaWindowEstimateSource(device: "device-a",
            value: .init(basis: .device, tokens: 1_000, windowStart: epoch - 86_300, countedFrom: epoch - 200, observedAt: epoch),
            endsAt: now.addingTimeInterval(100))
        let standing = account("stand", buckets: [bucket(money: money, estimates: [estimate])])
        let source = account("source", buckets: [bucket(percent: 42)], wallets: [wallet(12)])
        let row = SyncQuotaSharedPool.Row(tool: standing.tool, account: standing.account, bucket: "weekly")
        let from = SyncQuotaSharedPool.Row(tool: source.tool, account: source.account, bucket: "weekly")
        let pool = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: row, percentFrom: from,
            members: [.init(tool: source.tool, account: source.account)]))
        let entries = members(.init(accounts: [standing, source], sharedPools: [pool]))
        let adjusted = try XCTUnwrap(entries.first { $0.id == standing.id }?.rows.first)
        XCTAssertEqual(adjusted.bucket.usedPercent, 42)
        XCTAssertNil(adjusted.money)
        XCTAssertNil(adjusted.bucket.money)
        XCTAssertEqual(adjusted.windowEstimate, estimate)
        let kept = try XCTUnwrap(entries.first { $0.id == source.id })
        XCTAssertTrue(kept.rows.isEmpty)
        XCTAssertEqual(kept.amounts.first?.wallets, source.wallets)

        let agrees = source.with(buckets: [bucket(percent: 20.1)])
        XCTAssertEqual(members(.init(accounts: [standing, agrees], sharedPools: [pool]))
            .first { $0.id == standing.id }?.rows.first?.money, money)
    }

    func testFoldedReadingsKeepSeparateAmountsAndPresentationReplacementKeepsFold() throws {
        let local = account("local", device: "device-a", local: true, buckets: [bucket()], wallets: [wallet(10)])
        let portable = account("portable", device: "device-b", offset: -5, buckets: [bucket()],
                               wallets: [wallet(20, device: "device-b")])
        let quota = SyncViewQuota(accounts: [local, portable], presentation: .init(displayMode: .used),
                                 presentationDevice: "device-b", annotatingDevices: ["device-b"],
                                 readingDevicesByAccountID: [portable.id: ["device-b"], local.id: ["device-a"]])
        let changed = quota.with(presentation: .init(displayMode: .remaining))
        XCTAssertEqual(changed.with(presentation: quota.presentation), quota)
        XCTAssertEqual(changed.presentation?.displayMode, .remaining)
        let entries = members(changed)
        XCTAssertEqual(entries.count, 1)
        let member = try XCTUnwrap(entries.first)
        XCTAssertEqual(member.id, portable.id)
        XCTAssertEqual(member.amounts.map(\.device), ["device-a", "device-b"])
        XCTAssertEqual(member.amounts.compactMap { $0.wallets.first?.balance?.value.totalMicros }, [10, 20])
    }

    func testCachedAmountsReprojectAtCreditGrantWindowAndAgeBoundaries() throws {
        let grant = try XCTUnwrap(SyncQuotaWallet.Grant(kind: .promotional, state: .available, remainingMicros: 10,
                                                        startsAt: epoch + 5, expiresAt: epoch + 15))
        let spend = try XCTUnwrap(SyncQuotaWallet.Spend(periodStart: epoch - 31 * 86_400 + 25,
                                                        usedMicros: 11, observedAt: epoch))
        let money = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 100, remainingMicros: 80, observedAt: epoch))
        let moneyAmount = SyncViewAmount(value: money, device: "device-a", observedAt: now, endsAt: now.addingTimeInterval(20))
        let estimate = SyncQuotaWindowEstimateSource(device: "device-b",
            value: .init(basis: .synced, tokens: 1_000, windowStart: epoch - 86_370, countedFrom: epoch - 30, observedAt: epoch),
            endsAt: now.addingTimeInterval(30))
        let inventory = SyncViewAmount(value: SyncViewResetCredits(available: 2, credits: [
            .init(expiresAt: now.addingTimeInterval(10)),
            .init(expiresAt: now.addingTimeInterval(12))
        ]), device: "device-a", observedAt: now)
        let reading = account("cached", buckets: [bucket(reset: 20, money: moneyAmount, estimates: [estimate])],
                              wallets: [wallet(100, grants: [grant], spend: .init(value: spend, device: "device-b",
                                  observedAt: now, endsAt: now.addingTimeInterval(25)))], inventory: inventory)
        let quota = SyncViewQuota(accounts: [reading])

        func member(_ offset: TimeInterval) throws -> SyncQuotaLayout.Member {
            try XCTUnwrap(members(quota, at: now.addingTimeInterval(offset)).first)
        }
        let transitions: [(TimeInterval, TimeInterval)] = [(0, 5), (5, 10), (10, 12), (12, 15), (15, 20), (20, 25), (25, 30)]
        for (at, next) in transitions {
            XCTAssertEqual(try member(at).nextAmountChange(after: now.addingTimeInterval(at)), now.addingTimeInterval(next))
        }
        XCTAssertEqual(try member(10).amounts.first?.resetCredits?.value.available, 1)
        XCTAssertEqual(try member(12).amounts.first?.resetCredits?.value.available, 0)
        let balance = try XCTUnwrap(member(15).amounts.first?.wallets.first?.balance)
        XCTAssertEqual(balance.value.grants?.first?.state(at: epoch + 15), .expired)
        XCTAssertEqual(balance.value.totalMicros, 100)
        XCTAssertNil(try member(20).rows.first?.money)
        XCTAssertEqual(try member(20).rows.first?.windowEstimate, estimate)
        XCTAssertNil(try member(25).amounts.first?.wallets.first?.spend)
        XCTAssertNil(try member(30).rows.first?.windowEstimate)
        XCTAssertTrue(balance.isCurrent(at: now.addingTimeInterval(86_400)))
        let nextAgeChange = try XCTUnwrap(member(86_400).nextAmountChange(after: now.addingTimeInterval(86_400)))
        XCTAssertFalse(balance.isCurrent(at: nextAgeChange))
        XCTAssertTrue(balance.isUsable(at: now.addingTimeInterval(30 * 86_400)))
        let nextExpiry = try XCTUnwrap(member(30 * 86_400).nextAmountChange(after: now.addingTimeInterval(30 * 86_400)))
        XCTAssertTrue(members(quota, at: nextExpiry).first?.amounts.isEmpty == true)
    }

    func testRawGroupHidingUsesExactBytesAndFiltersCreditReach() throws {
        let composed = "Caf\u{00e9}"
        let decomposed = "Cafe\u{0301}"
        let reference = SyncViewBucketReference(id: "hidden", title: "Raw title", groupTitle: composed)
        let kept = SyncViewBucketReference(id: "kept", title: "Other title", groupTitle: decomposed)
        let inventory = SyncViewAmount(value: SyncViewResetCredits(available: 3, credits: [
            .init(expiresAt: now.addingTimeInterval(10), clears: [reference, kept]),
            .init(expiresAt: now.addingTimeInterval(11), clears: [reference]),
            .init(expiresAt: now.addingTimeInterval(12))
        ]), device: "device-b", observedAt: now)
        let reading = account("raw", buckets: [bucket("hidden", group: composed), bucket("kept", group: decomposed)],
                              inventory: inventory)
        let choices = SyncQuotaPresentation(hiddenBuckets: [.init(provider: "cursor", target: .group(composed))])
        let entry = try XCTUnwrap(members(.init(accounts: [reading], presentation: choices)).first)
        XCTAssertEqual(entry.rows.map(\.bucket.id), ["kept"])
        XCTAssertEqual(entry.amounts.first?.resetCredits?.device, "device-b")
        XCTAssertEqual(entry.amounts.first?.resetCredits?.value.credits?.map(\.clears), [[kept], [], nil])
    }

    func testMalformedEstimateCostIsolatedAndTokensBounded() throws {
        let wire = SyncJSON.object(["basis": .string("device"), "tokens": .int(10_000_000_000_000),
                                    "window_start": .int(epoch - 100), "counted_from": .int(epoch - 100),
                                    "observed_at": .int(epoch)])
        func decode(_ value: SyncJSON) -> SyncQuotaWindowEstimate? {
            .init(value, ppm: 100_000, reset: epoch + 100, duration: 200, portable: true, now: epoch)
        }
        for invalid: SyncJSON in [.int(-1), .int(10_000_000_000_001), .string("unknown")] {
            let estimate = try XCTUnwrap(decode(wire.setting("cost_micros", invalid)))
            XCTAssertEqual(estimate.tokens, 10_000_000_000_000)
            XCTAssertNil(estimate.costMicros)
        }
        XCTAssertEqual(decode(wire.setting("cost_micros", .int(10_000_000_000_000)))?.costMicros, 10_000_000_000_000)
        XCTAssertNil(decode(wire.setting("tokens", .int(10_000_000_000_001))))
    }
}
