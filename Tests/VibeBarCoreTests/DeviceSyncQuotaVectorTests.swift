import CryptoKit
import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncQuotaVectorTests: XCTestCase {
    private let amountDecodes: Set<String> = [
        "full", "no-optionals", "absent-reset_credits", "absent-money",
        "observed-future-300", "observed-future-301", "published-out-of-domain",
        "reset-too-many-for-available", "reset-missing-bucket", "reset-no-clears-left",
        "reset-duplicate-clears", "reset-invalid-inventory",
        "money-exact", "money-one-step-over", "money-wide", "money-wide-over",
        "money-null-percentage", "money-null-reset",
        "hidden-buckets-bucket-before-group", "hidden-buckets-group-before-bucket",
        "hidden-buckets-duplicate", "hidden-buckets-overflow", "hidden-buckets-both-keys",
        "hidden-amount-unknown-class", "hidden-unknown-provider", "empty-lists-marker"
    ]

    // Every untested kind has a stated scope boundary. Within decode, the
    // allowlist above is the projection covered here, plus the raw JSON
    // rejection cases. The other decoder cases are counted below by name.
    private let unsupportedKinds = [
        "merge": "Cross-device selection, folding, visibility and amount merging",
        "tag": "Account tag derivation; this change keeps the existing identity scheme"
    ]

    func testQuotaProtocolVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "quota", withExtension: "json", subdirectory: "device-sync-v2"))
        // Parse the wrapper independently: it deliberately contains numbers
        // forbidden in SyncJSON, for testing rejection of those payloads.
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(file["version"] as? Int, 1)
        let cases = try XCTUnwrap(file["cases"] as? [String: [String: Any]])
        var covered: [String: Int] = [:]
        var omitted: [String: [String]] = [:]
        var visitedDecodes: Set<String> = []
        for (name, vector) in cases.sorted(by: { $0.key < $1.key }) {
            let kind = try XCTUnwrap(vector["operation"] as? String, name)
            if unsupportedKinds[kind] != nil {
                omitted[kind, default: []].append(name)
                continue
            }
            let records = try XCTUnwrap(vector["records"] as? [String: Any], name)
            if kind == "decode" && ["forbidden-fraction", "forbidden-integer"].contains(name) {
                let raw = try XCTUnwrap(records.values.first, name)
                XCTAssertThrowsError(try json(raw).encoded(), name)
                covered[kind, default: 0] += 1
                continue
            }
            if kind == "decode" && !amountDecodes.contains(name) {
                omitted[kind, default: []].append(name)
                continue
            }
            let input = try json(XCTUnwrap(records.values.first, name))
            let expected = try json(XCTUnwrap(vector["expected"], name))
            let now = try XCTUnwrap(vector["now"] as? Int64, name)
            switch kind {
            case "decode":
                let record = try XCTUnwrap(SyncQuota.Record(input, now: now), name)
                let expectedSnapshot = try XCTUnwrap(expected["snapshot"], name)
                XCTAssertEqual(record.entries.count, expectedSnapshot["accounts"]?.items?.count, name)
                try compare(amountProjection(record.wire), amountProjection(expectedSnapshot), name: name)
                if name == "published-out-of-domain" { XCTAssertNil(record.presentation, name) }
                visitedDecodes.insert(name)
            case "fit_snapshot":
                let actual = try SyncQuotaFitting.fit(input)
                XCTAssertEqual(actual.stages, expected["stages"]?.items?.compactMap(\.text), name)
                XCTAssertEqual(actual.presentationRemoved, expected["presentation_removed"]?.items, name)
                let bytes = try actual.snapshot?.encoded()
                XCTAssertEqual(bytes.map { Int64($0.count) }, expected["canonical_bytes"]?.number, name)
                XCTAssertEqual(bytes.map(digest), expected["sha256"]?.text, name)
            case "fit_presentation":
                let actual = try SyncQuotaFitting.fitPresentation(XCTUnwrap(input["presentation"], name))
                try compare(actual.value, XCTUnwrap(expected["presentation"], name), name: name)
                XCTAssertEqual(actual.removed, expected["removed"]?.items, name)
            case "publication":
                let actual = try SyncQuotaFitting.publication(input, now: now, enabled: vector["enabled"] as? Bool ?? true)
                for (side, result) in [("before", actual.before), ("after", actual.after)] {
                    let reference = try XCTUnwrap(expected[side], name)
                    XCTAssertEqual(result.stages, reference["stages"]?.items?.compactMap(\.text), name)
                    XCTAssertEqual(result.presentationRemoved, reference["presentation_removed"]?.items, name)
                    try compare(result.snapshot ?? .null, XCTUnwrap(reference["snapshot"], name), name: "\(name):\(side)")
                }
            default:
                XCTFail("Unexpected V2-QUOTA vector kind \(kind): \(name)")
            }
            covered[kind, default: 0] += 1
        }
        XCTAssertEqual(visitedDecodes, amountDecodes)
        XCTAssertEqual(covered, ["decode": 28, "fit_snapshot": 10, "fit_presentation": 1, "publication": 4])
        XCTAssertEqual(omitted.mapValues(\.count), ["decode": 77, "merge": 58, "tag": 9])
        XCTAssertEqual(covered.values.reduce(0, +) + omitted.values.flatMap { $0 }.count, cases.count)
        print("V2-QUOTA vectors covered: 43 (28 decode, 10 fit_snapshot, 1 fit_presentation, 4 publication)")
        print("V2-QUOTA decode scope exclusions (legacy/base fields, shares, pool, wallet and estimate validation):",
              omitted["decode", default: []].joined(separator: ", "))
        for kind in unsupportedKinds.keys.sorted() {
            print("V2-QUOTA excluded \(kind) (\(unsupportedKinds[kind, default: ""])):",
                  omitted[kind, default: []].joined(separator: ", "))
        }
    }

    func testMonetaryUnitConversionAndFinalPPM() throws {
        let now: Int64 = 1_800_000_000
        XCTAssertNil(SyncQuotaMoney(unit: "USD", limit: 0.0000004, remaining: 0, observedAt: now))
        XCTAssertNil(SyncQuotaMoney(unit: "USD", limit: 10_000_000.0000001, remaining: 0, observedAt: now))
        XCTAssertNil(SyncQuotaMoney(unit: "USD", limit: 1, remaining: 1.0000001, observedAt: now))
        XCTAssertNil(SyncQuotaMoney(unit: "USD", limit: 1, remaining: -0.0000001, observedAt: now))
        XCTAssertNil(SyncQuotaMoney(unit: "USD", limit: .infinity, remaining: 0, observedAt: now))
        XCTAssertNil(SyncQuotaMoney(unit: "USD", limit: 1, remaining: .nan, observedAt: now))
        XCTAssertNil(SyncQuotaMoney(unit: "usd", limitMicros: 1, remainingMicros: 0, observedAt: now))
        let tie = try XCTUnwrap(SyncQuotaMoney(unit: "credits", limit: 0.0000025, remaining: 0.0000005, observedAt: now))
        XCTAssertEqual(tie.limitMicros, 3)
        XCTAssertEqual(tie.remainingMicros, 1)

        let money = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 1_000_000, remainingMicros: 800_000, observedAt: now))
        func bucketWire(_ percent: Double) -> SyncJSON? {
            let bucket = DeviceSyncQuotaBucket(id: "test", title: "Test", shortLabel: "T", usedPercent: percent, money: money)
            let entry = SyncQuota.Entry(tool: .claude, accountHash: String(repeating: "A", count: 43),
                                        fetchedAt: now, plan: nil, buckets: [bucket])
            return entry.wire(now: now)["buckets"]?.items?.first
        }
        XCTAssertEqual(bucketWire(20.50004)?["used_ppm"], .int(205_000))
        XCTAssertNotNil(bucketWire(20.50004)?["money"])
        XCTAssertEqual(bucketWire(20.50006)?["used_ppm"], .int(205_001))
        XCTAssertNil(bucketWire(20.50006)?["money"])
    }

    func testHiddenWriterUsesByteOrderAndExactDeduplication() throws {
        let labels = ["é", "e\u{301}", "z"]
        let entries = (labels + labels).map { SyncQuotaHiddenBucket(provider: "claude", target: .bucket($0)) }
        let wire = try XCTUnwrap(SyncQuotaPresentation(hiddenBuckets: entries).wire)
        let actual = wire["hidden_buckets"]?.items?.compactMap { $0["bucket"]?.text }.map { Array($0.utf8) }
        XCTAssertEqual(actual, ["e\u{301}", "z", "é"].map { Array($0.utf8) })
        let many = (0..<65).map { SyncQuotaHiddenBucket(provider: "claude", target: .group("group-\($0)")) }
        XCTAssertEqual(SyncQuotaPresentation(hiddenBuckets: many).wire?["hidden_buckets"]?.items?.count, 64)
        let amounts = (0..<33).map { SyncQuotaHiddenAmount(provider: "fixture-\($0)", amountClass: .extraUsage) }
        XCTAssertEqual(SyncQuotaPresentation(hiddenAmounts: amounts).wire?["hidden_amounts"]?.items?.count, 32)
        XCTAssertEqual(SyncQuotaPresentation(hiddenBuckets: [], hiddenAmounts: []).wire, .object([:]))
    }

    func testRebuildPreservesExtensionsAndRefitsCompleteStrippedCandidate() throws {
        let money: SyncJSON = .object(["unit": .string("USD"), "future": .string(String(repeating: "x", count: 200))])
        let bucket: SyncJSON = .object(["id": .string("weekly"), "shares": .array([.int(1)]), "money": money])
        let account: SyncJSON = .object(["provider": .string("claude"), "account": .string("test"),
                                         "buckets": .array([bucket])])
        let base: SyncJSON = .object(["accounts": .array([account]), "presentation": .object([:])])
        let previous = base.setting("future_record", .int(9)).setting("presentation", .object(["future_presentation": .int(8)]))
            .setting("accounts", .array([account.setting("future_account", .int(7)).setting("buckets", .array([
                bucket.setting("future_bucket", .string("e\u{301}"))
            ]))]))
        let rebuilt = SyncQuotaFitting.preservingExtensions(in: base, from: previous)
        XCTAssertEqual(rebuilt, previous)
        let oldAccount = try XCTUnwrap(previous["accounts"]?.items?.first)
        let newTag = base.setting("accounts", .array([account.setting("account", .string("another"))]))
        let retagged = SyncQuotaFitting.preservingExtensions(in: newTag, from: previous)
        XCTAssertNil(retagged["accounts"]?.items?.first?["future_account"])
        XCTAssertNotNil(oldAccount["future_account"])
        let stripped = SyncQuotaFitting.stripAmounts(rebuilt)
        let limit = try stripped.encoded().count
        let before = try SyncQuotaFitting.fit(rebuilt, limit: limit)
        let after = try SyncQuotaFitting.fit(stripped, limit: limit)
        XCTAssertEqual(before.stages, ["shares_and_estimates", "amounts_and_hiding"])
        XCTAssertNil(before.snapshot?["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
        XCTAssertEqual(after.snapshot, stripped)
        XCTAssertNotNil(after.snapshot?["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
    }

    private func amountProjection(_ wire: SyncJSON) -> SyncJSON {
        let accounts = (wire["accounts"]?.items ?? []).map { account in
            SyncJSON.object(["buckets": .array((account["buckets"]?.items ?? []).map {
                SyncJSON.object([:]).setting("money", $0["money"])
            })]).setting("reset_credits", account["reset_credits"])
        }
        let presentation = SyncJSON.object([:]).setting("hidden_buckets", wire["presentation"]?["hidden_buckets"])
            .setting("hidden_amounts", wire["presentation"]?["hidden_amounts"])
        return .object(["accounts": .array(accounts), "presentation": presentation])
    }

    private func json(_ raw: Any) throws -> SyncJSON {
        try SyncJSON.decode(JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]))
    }

    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func compare(_ actual: SyncJSON, _ expected: SyncJSON, name: String) throws {
        let bytes = try actual.encoded(), reference = try expected.encoded()
        XCTAssertEqual(bytes, reference, name)
        XCTAssertEqual(digest(bytes), digest(reference), name)
    }
}
