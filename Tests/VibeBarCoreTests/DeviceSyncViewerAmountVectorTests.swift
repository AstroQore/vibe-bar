import Foundation
import XCTest
@testable import VibeBarSyncKit

final class DeviceSyncViewerAmountVectorTests: XCTestCase {
    private struct Vector {
        let name: String
        let fields: [String: Any]

        var now: Int64 { (fields["now"] as? NSNumber)?.int64Value ?? 0 }
        var clock: Date { Date(timeIntervalSince1970: TimeInterval(now)) }

        func json(_ key: String) throws -> SyncJSON {
            let value = try XCTUnwrap(fields[key], name)
            return try SyncJSON.decode(JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
        }

        func records() throws -> [String: [SyncJSON]] {
            let roster = try json("roster")
            return try XCTUnwrap(json("records").dictionary, name).reduce(into: [:]) { result, entry in
                if roster[entry.key.text]?["active"]?.boolean == true { result[entry.key.text] = [entry.value] }
            }
        }
    }

    private func vectors() throws -> [Vector] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "quota", withExtension: "json", subdirectory: "device-sync-v2"))
        // Parse the wrapper separately so the two forbidden-number records reach the wire parser.
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(file["version"] as? Int, 1)
        let cases = try XCTUnwrap(file["cases"] as? [String: [String: Any]])
        return cases.sorted { $0.key < $1.key }.map { Vector(name: $0.key, fields: $0.value) }
    }

    func testMergeVectors() throws {
        let cases = try vectors().filter { $0.fields["operation"] as? String == "merge" }
        // The viewer accepts plaintext grouped by device. It cannot rank multiple heads or envelope keys.
        let envelopeCases: Set<String> = [
            "later-head-lower-envelope-key", "later-head-with-duplicate", "later-head-and-devices-reversed"
        ]
        XCTAssertEqual(cases.count, 60)
        XCTAssertEqual(Set(cases.map(\.name)).intersection(envelopeCases), envelopeCases)
        for vector in cases where !envelopeCases.contains(vector.name) {
            let records = try vector.records()
            let expected = try vector.json("expected")
            let quota = SyncViewerPayloads.quotaSnapshot(records, now: vector.now)
            XCTAssertEqual(quota.presentationDevice, expected["presentation_owner"]?.text, vector.name)
            let rows = SyncViewerPayloads.mergedRows(records: records, now: vector.now)
            let expectations = try XCTUnwrap(expected["rows"]?.items, vector.name)
            XCTAssertEqual(rows.count, expectations.count, vector.name)
            // Compare scoped rows. Folding and the existing layout stale threshold are outside this merge.
            for (row, expected) in zip(rows, expectations) {
                try compare(row, to: expected, vector: vector)
            }
            if vector.name == "equal-unmarked-owner-scoping" {
                XCTAssertEqual(quota.accounts.count, 1)
                XCTAssertEqual(quota.accounts.first, rows.first)
            }
        }
    }

    private func compare(_ reading: SyncViewQuotaAccount, to expected: SyncJSON, vector: Vector) throws {
        let name = vector.name
        let clock = vector.clock
        XCTAssertEqual(reading.device, expected["owner"]?.text, name)
        XCTAssertEqual(reading.tool.rawValue, expected["reading"]?["provider"]?.text, name)
        XCTAssertEqual(reading.account, expected["reading"]?["account"]?.text, name)
        XCTAssertEqual(seconds(reading.fetchedAt), expected["reading"]?["fetched_at"]?.number, name)

        let buckets = try XCTUnwrap(expected["buckets"]?.items, name)
        XCTAssertEqual(reading.buckets.count, buckets.count, name)
        for (bucket, expected) in zip(reading.buckets, buckets) {
            XCTAssertEqual(bucket.id, expected["bucket"]?["id"]?.text, name)
            XCTAssertEqual(bucket.usedPercent.map { Int64(($0 * 10_000).rounded()) }, expected["bucket"]?["used_ppm"]?.number, name)
            compareAmount(bucket.money, to: expected["money"], vector: vector) {
                moneyWire($0)
            }
            let estimates = try XCTUnwrap(expected["estimates"]?.items, name)
            XCTAssertEqual(bucket.windowEstimates.count, estimates.count, name)
            for (actual, expected) in zip(bucket.windowEstimates, estimates) {
                XCTAssertEqual(actual.value.wire, expected["value"], name)
                XCTAssertEqual(actual.device, expected["owner"]?.text, name)
                XCTAssertEqual(actual.isCurrent(at: clock), expected["current"]?.boolean, name)
            }
            let estimate = bucket.chosenWindowEstimate(at: clock)
            XCTAssertEqual(estimate?.device, expected["chosen_estimate"]?["owner"]?.text, name)
            XCTAssertEqual(estimate?.value.wire, expected["chosen_estimate"]?["value"], name)
        }

        let wallets = try XCTUnwrap(expected["wallets"]?.items, name)
        XCTAssertEqual(reading.wallets.count, wallets.count, name)
        for (wallet, expected) in zip(reading.wallets, wallets) {
            XCTAssertEqual(wallet.walletClass.rawValue, expected["class"]?.text, name)
            XCTAssertEqual(wallet.unit, expected["unit"]?.text, name)
            compareAmount(wallet.balance, to: expected["balance"], vector: vector) {
                balanceWire($0, observedAt: wallet.balance?.observedAt, grantClock: vector.now)
            }
            compareAmount(wallet.spend, to: expected["spend"], vector: vector) { $0.wire }
        }
        let layout = SyncQuotaLayout.make(SyncViewQuota(accounts: [reading]), now: clock)
        let inventory = members(layout).first?.amounts.first?.resetCredits
        // The scoped merge preserves raw reach. The layout vectors below compare visible_clears.
        let reset = expected["reset_credits"]
        let raw = reset?["value"]
        let credits = raw?["credits"]?.items?.map { $0.setting("visible_clears", nil) }
        compareAmount(inventory, to: reset?.setting("value", raw?.setting("credits", credits.map(SyncJSON.array))),
                      vector: vector) {
            inventoryWire($0, observedAt: inventory?.observedAt)
        }
    }

    func testHidingVectorsInLayout() throws {
        let cases = try vectors().filter { $0.name.hasPrefix("hide-") }
        XCTAssertEqual(cases.count, 7)
        for vector in cases {
            let quota = SyncViewerPayloads.quotaSnapshot(try vector.records(), now: vector.now)
            let layout = SyncQuotaLayout.make(quota, now: vector.clock)
            let shown = (layout.primary + layout.misc + layout.notUpdatedRecently).flatMap(\.members)
            let expected = try XCTUnwrap(vector.json("expected")["rows"]?.items?.first, vector.name)
            XCTAssertEqual(!shown.isEmpty, expected["visible"]?.boolean, vector.name)
            let member = shown.first
            let buckets = try XCTUnwrap(expected["buckets"]?.items, vector.name)
            XCTAssertEqual(member?.rows.map(\.bucket.id) ?? [],
                           buckets.filter { $0["visible"]?.boolean == true }.compactMap { $0["bucket"]?["id"]?.text }, vector.name)
            for bucket in buckets {
                let row = member?.rows.first { SyncJSONKey($0.bucket.id) == bucket["bucket"]?["id"]?.text.map { SyncJSONKey($0) } }
                let moneyVisible = bucket["money"]?["visible"]?.boolean == true
                XCTAssertEqual(row?.money != nil, moneyVisible, vector.name)
                XCTAssertEqual(row?.bucket.money != nil, moneyVisible, vector.name)
                XCTAssertEqual(row?.windowEstimate?.value.wire,
                               bucket["chosen_estimate"]?["visible"]?.boolean == true ? bucket["chosen_estimate"]?["value"] : nil,
                               vector.name)
            }
            let expectedWallets = try XCTUnwrap(expected["wallets"]?.items, vector.name)
            let visibleWallets = expectedWallets.filter {
                $0["balance"]?["visible"]?.boolean == true || $0["spend"]?["visible"]?.boolean == true
            }
            XCTAssertEqual(member?.amounts.first?.wallets.map(\.walletClass.rawValue) ?? [],
                           visibleWallets.compactMap { $0["class"]?.text }, vector.name)
            let inventory = member?.amounts.first?.resetCredits
            XCTAssertEqual(inventory != nil, expected["reset_credits"]?["visible"]?.boolean == true, vector.name)
            if let inventory {
                let expectedCredits = try XCTUnwrap(expected["reset_credits"]?["value"]?["credits"]?.items, vector.name)
                XCTAssertEqual(inventory.value.credits?.map { $0.clears?.map(\.id) },
                               expectedCredits.map { ($0["visible_clears"] ?? $0["clears"])?.items?.compactMap(\.text) }, vector.name)
            }
            XCTAssertTrue(layout.notVisibleOnMac.flatMap(\.members).allSatisfy {
                $0.amounts.isEmpty && $0.rows.allSatisfy { $0.bucket.money == nil && $0.windowEstimate == nil }
            }, vector.name)
        }
    }

    func testDecodeVectorsThroughViewer() throws {
        let cases = try vectors().filter { $0.fields["operation"] as? String == "decode" }
        // Shares and shared-pool validation have separate coverage. Provider-list
        // repeats intentionally retain the viewer's existing normalization.
        let outsideScope = ["shares-", "pool-"]
        let omitted: Set<String> = ["absent-shares", "absent-shared_pool", "provider-lists-order-and-repeat"]
        let selected = cases.filter { vector in
            !omitted.contains(vector.name) && !outsideScope.contains { vector.name.hasPrefix($0) }
        }
        XCTAssertEqual(cases.count, 105)
        XCTAssertEqual(selected.count, 93)
        for vector in selected {
            if ["forbidden-fraction", "forbidden-integer"].contains(vector.name) {
                let reason = try XCTUnwrap(vector.json("expected")["removed"]?.items?.first?["reason"]?.text)
                XCTAssertThrowsError(try vector.json("records"), vector.name) {
                    XCTAssertEqual($0 as? SyncProtocolError, SyncProtocolError(reason))
                }
                continue
            }
            let records = SyncViewerPayloads.decodedQuotaRecords(try vector.records(), now: vector.now)
            let snapshot = try XCTUnwrap(vector.json("expected")["snapshot"], vector.name)
            if snapshot == .null {
                XCTAssertTrue(records.isEmpty, vector.name)
                continue
            }
            let actual = try XCTUnwrap(records.first, vector.name)
            XCTAssertEqual(actual.marked, snapshot["presentation"] != nil, vector.name)
            XCTAssertEqual(actual.published, snapshot["published_at"]?.number ?? 0, vector.name)
            for key in ["hidden_amounts", "hidden_buckets"] {
                XCTAssertEqual(actual.presentation?.wire?[key], snapshot["presentation"]?[key], vector.name)
            }
            let accounts = try XCTUnwrap(snapshot["accounts"]?.items, vector.name)
            XCTAssertEqual(actual.accounts.count, accounts.count, vector.name)
            for (account, wire) in zip(actual.accounts, accounts) {
                try compareDecoded(account, to: wire, vector: vector)
            }
        }
    }

    private func compareDecoded(_ account: SyncViewQuotaAccount, to wire: SyncJSON, vector: Vector) throws {
        let name = vector.name
        XCTAssertEqual(account.account, wire["account"]?.text, name)
        XCTAssertEqual(seconds(account.fetchedAt), wire["fetched_at"]?.number, name)
        let wallets = wire["credits"]?.items ?? []
        XCTAssertEqual(account.wallets.count, wallets.count, name)
        for (wallet, wire) in zip(account.wallets, wallets) {
            XCTAssertEqual(wallet.walletClass.rawValue, wire["class"]?.text, name)
            XCTAssertEqual(wallet.unit, wire["unit"]?.text, name)
            let fields: Set<SyncJSONKey> = ["observed_at", "total_micros", "topped_up_micros", "granted_micros", "grants"]
            let balance = wire["total_micros"] != nil || wire["grants"] != nil
                ? wire.dictionary.map { SyncJSON.object($0.filter { fields.contains($0.key) }) } : nil
            XCTAssertEqual(wallet.balance.map { balanceWire($0.value, observedAt: $0.observedAt) }, balance, name)
            XCTAssertEqual(wallet.spend?.value.wire, wire["spend"], name)
        }
        XCTAssertEqual(account.resetCredits.map { inventoryWire($0.value, observedAt: $0.observedAt) }, wire["reset_credits"], name)
        let buckets = try XCTUnwrap(wire["buckets"]?.items, name)
        XCTAssertEqual(account.buckets.count, buckets.count, name)
        for (bucket, wire) in zip(account.buckets, buckets) {
            XCTAssertEqual(bucket.id, wire["id"]?.text, name)
            XCTAssertEqual(bucket.resetAt.map(seconds), wire["reset_at"]?.number, name)
            XCTAssertEqual(bucket.windowSeconds, wire["window_seconds"]?.number.map(Int.init), name)
            XCTAssertEqual(bucket.usedPercent.map { Int64(($0 * 10_000).rounded()) }, wire["used_ppm"]?.number, name)
            XCTAssertEqual(bucket.money.map { moneyWire($0.value) }, wire["money"], name)
            XCTAssertEqual(bucket.windowEstimates.first?.value.wire, wire["window_estimate"], name)
        }
    }

    func testWithdrawingAmountsReplacesTheWholeReading() throws {
        let cases = try vectors().filter { $0.name == "withdraw-amounts" }
        XCTAssertEqual(cases.count, 1)
        let vector = try XCTUnwrap(cases.first)
        let owner = try XCTUnwrap(vector.records().keys.first)
        let expected = try vector.json("expected")
        let before = try XCTUnwrap(expected["before"]?["snapshot"])
        let after = try XCTUnwrap(expected["after"]?["snapshot"])
        let initial = SyncViewerPayloads.quotaSnapshot([owner: [before]], now: vector.now)
        let first = try XCTUnwrap(initial.accounts.first)
        XCTAssertFalse(first.wallets.isEmpty)
        XCTAssertNotNil(first.resetCredits)
        XCTAssertNotNil(first.buckets.first?.money)
        XCTAssertNotNil(first.buckets.first?.windowEstimates.first)
        let replacement = SyncViewerPayloads.quotaSnapshot([owner: [after]], now: vector.now)
        let account = try XCTUnwrap(replacement.accounts.first)
        XCTAssertEqual(account.id, first.id)
        XCTAssertTrue(account.wallets.isEmpty)
        XCTAssertNil(account.resetCredits)
        XCTAssertTrue(account.buckets.allSatisfy { $0.money == nil && $0.windowEstimates.isEmpty })
    }

    func testLosingInventoryKeepsRawBucketNamesAndDoesNotLendAnEquivalentEstimateID() throws {
        let vector = try XCTUnwrap(vectors().first { $0.name == "full" })
        let payload = try XCTUnwrap(vector.records().values.first?.first)
        let account = try XCTUnwrap(payload["accounts"]?.items?.first)
        let bucket = try XCTUnwrap(account["buckets"]?.items?.first)
        let inventory = try XCTUnwrap(account["reset_credits"])
        let credit = try XCTUnwrap(inventory["credits"]?.items?.first)
        let winningID = "Caf\u{00e9}"
        let losingID = "Cafe\u{0301}"
        let winningBucket = bucket.setting("id", .string(winningID)).setting("group_title", .string("Winner group"))
        let losingBucket = bucket.setting("id", .string(losingID)).setting("group_title", .string("weekly"))
            .setting("title", .string("Source window"))
        let winner = account.setting("buckets", .array([winningBucket])).setting("reset_credits", nil)
        let loser = account.setting("buckets", .array([losingBucket])).setting("fetched_at", .int(vector.now - 10))
            .setting("reset_credits", inventory.setting("credits", .array([credit.setting("clears", .array([.string(losingID)]))])))
        let records = [
            "device-a": [payload.setting("accounts", .array([winner])).setting("shared_pool", nil)],
            "device-b": [payload.setting("accounts", .array([loser])).setting("shared_pool", nil)]
        ]
        let quota = SyncViewerPayloads.quotaSnapshot(records, now: vector.now)
        let selected = try XCTUnwrap(quota.accounts.first)
        XCTAssertEqual(selected.device, "device-a")
        XCTAssertEqual(selected.buckets.first?.windowEstimates.map(\.device), ["device-a"])
        let reset = try XCTUnwrap(selected.resetCredits)
        XCTAssertEqual(reset.device, "device-b")
        let reach = try XCTUnwrap(reset.value.credits?.first?.clears?.first)
        XCTAssertEqual(SyncJSONKey(reach.id), SyncJSONKey(losingID))
        XCTAssertEqual(reach.title, "Source window")
        XCTAssertEqual(reach.groupTitle, "weekly")
        let hidden = quota.with(presentation: .init(hiddenBuckets: [.init(provider: "claude", target: .group("weekly"))]))
        let member = try XCTUnwrap(members(SyncQuotaLayout.make(hidden, now: vector.clock)).first)
        XCTAssertEqual(member.rows.map { SyncJSONKey($0.bucket.id) }, [SyncJSONKey(winningID)])
        XCTAssertEqual(member.amounts.first?.resetCredits?.value.credits?.first?.clears, [])
    }

    func testCachedQuotaReselectsWalletAndInventoryCandidates() throws {
        let vector = try XCTUnwrap(vectors().first { $0.name == "full" })
        let snapshot = try XCTUnwrap(vector.records().values.first?.first)
        let account = try XCTUnwrap(snapshot["accounts"]?.items?.first)
        let before = vector.now - 30 * 86_400
        func record(observed: Int64, period: Int64, used: Int64) -> SyncJSON {
            let spend = SyncJSON.object(["period": .string("month"), "period_start": .int(period),
                                         "observed_at": .int(observed), "used_micros": .int(used)])
            let wallet = SyncJSON.object(["class": .string("api"), "unit": .string("USD"),
                                          "observed_at": .int(observed), "total_micros": .int(used), "spend": spend])
            let inventory = SyncJSON.object(["observed_at": .int(observed), "available": .int(used)])
            let reading = account.setting("credits", .array([wallet])).setting("reset_credits", inventory)
            return snapshot.setting("accounts", .array([reading])).setting("shared_pool", nil)
        }
        let cached = SyncViewerPayloads.quotaSnapshot([
            "device-a": [record(observed: vector.now, period: vector.now - 31 * 86_400 + 10, used: 1)],
            "device-b": [record(observed: before + 100, period: before, used: 2)]
        ], now: vector.now)
        func projected(_ offset: TimeInterval) throws -> SyncViewAccountAmounts {
            try XCTUnwrap(members(SyncQuotaLayout.make(cached.with(presentation: nil),
                                                       now: vector.clock.addingTimeInterval(offset))).first?.amounts.first)
        }
        let initialMember = try XCTUnwrap(members(SyncQuotaLayout.make(cached, now: vector.clock)).first)
        XCTAssertEqual(initialMember.nextAmountChange(after: vector.clock), vector.clock.addingTimeInterval(10))
        XCTAssertEqual(try projected(0).wallets.first?.spend?.device, "device-a")
        XCTAssertEqual(try projected(10).wallets.first?.spend?.device, "device-b")
        XCTAssertEqual(try projected(10).wallets.first?.balance?.device, "device-a")

        // A newer observation can expire first when its carrying reading is older.
        let olderReading = record(observed: vector.now, period: before, used: 1)
        let olderAccount = try XCTUnwrap(olderReading["accounts"]?.items?.first)
        let aged = olderReading.setting("accounts", .array([olderAccount.setting("fetched_at", .int(before + 5))]))
        let fallbacks = SyncViewerPayloads.quotaSnapshot([
            "device-a": [aged], "device-b": [record(observed: before + 100, period: before, used: 2)]
        ], now: vector.now)
        func walletAndInventory(_ offset: TimeInterval) throws -> SyncViewAccountAmounts {
            try XCTUnwrap(members(SyncQuotaLayout.make(fallbacks, now: vector.clock.addingTimeInterval(offset)))
                .first?.amounts.first)
        }
        XCTAssertEqual(try walletAndInventory(5).wallets.first?.balance?.device, "device-a")
        XCTAssertEqual(try walletAndInventory(5).resetCredits?.device, "device-a")
        XCTAssertEqual(try walletAndInventory(6).wallets.first?.balance?.device, "device-b")
        XCTAssertEqual(try walletAndInventory(6).resetCredits?.value.available, 2)
    }

    func testInvalidLabelsRemoveBucketAndResetCreditReach() throws {
        let vector = try XCTUnwrap(vectors().first { $0.name == "full" })
        let record = try XCTUnwrap(vector.records().values.first?.first)
        let account = try XCTUnwrap(record["accounts"]?.items?.first)
        let bucket = try XCTUnwrap(account["buckets"]?.items?.first)
        for field in ["title", "short_label"] {
            let badBucket = bucket.setting(SyncJSONKey(field), .string("invalid@label"))
            let wire = account.setting("buckets", .array([badBucket])).setting("plan", .string("invalid@plan"))
            let snapshot = SyncViewerPayloads.quotaSnapshot([
                "device-a": [record.setting("accounts", .array([wire]))]
            ], now: vector.now)
            let reading = try XCTUnwrap(snapshot.accounts.first)
            XCTAssertNil(reading.plan)
            XCTAssertTrue(reading.buckets.isEmpty)
            XCTAssertNotNil(reading.resetCredits?.value.credits?.first)
            XCTAssertNil(reading.resetCredits?.value.credits?.first?.clears)
        }
    }

    private func members(_ layout: SyncQuotaLayout) -> [SyncQuotaLayout.Member] {
        SyncQuotaLayout.Section.allCases.flatMap { layout.companies(in: $0).flatMap(\.members) }
    }

    private func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    private func compareAmount<Value>(_ actual: SyncViewAmount<Value>?, to expected: SyncJSON?, vector: Vector,
                                      wire: (Value) -> SyncJSON) {
        XCTAssertEqual(actual?.device, expected?["owner"]?.text, vector.name)
        XCTAssertEqual(actual.map { wire($0.value) }, expected?["value"], vector.name)
        XCTAssertEqual(actual?.isCurrent(at: vector.clock), expected?["current"]?.boolean, vector.name)
    }

    private func moneyWire(_ value: SyncQuotaMoney) -> SyncJSON {
        .object(["unit": .string(value.unit), "limit_micros": .int(value.limitMicros),
                 "remaining_micros": .int(value.remainingMicros), "observed_at": .int(value.observedAt)])
    }

    private func balanceWire(_ balance: SyncViewBalance, observedAt: Date?, grantClock: Int64? = nil) -> SyncJSON {
        SyncJSON.object([:]).setting("observed_at", observedAt.map { .int(seconds($0)) })
            .setting("total_micros", balance.totalMicros.map(SyncJSON.int))
            .setting("topped_up_micros", balance.toppedUpMicros.map(SyncJSON.int))
            .setting("granted_micros", balance.grantedMicros.map(SyncJSON.int))
            .setting("grants", balance.grants.map { grants in .array(grants.map { grant in
                grantClock.map { grant.wire.setting("state", .string(grant.state(at: $0).rawValue)) } ?? grant.wire
            }) })
    }

    private func inventoryWire(_ inventory: SyncViewResetCredits, observedAt: Date?) -> SyncJSON {
        SyncJSON.object(["available": .int(inventory.available)])
            .setting("observed_at", observedAt.map { .int(seconds($0)) })
            .setting("credits", inventory.credits.map { credits in .array(credits.map {
                SyncJSON.object(["expires_at": .int(seconds($0.expiresAt))])
                    .setting("clears", $0.clears.map { .array($0.map { .string($0.id) }) })
            }) })
    }
}
