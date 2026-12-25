import CryptoKit
import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncQuotaVectorTests: XCTestCase {
    private let amountDecodes: Set<String> = [
        "full", "no-optionals", "absent-reset_credits", "absent-money",
        "observed-future-300", "observed-future-301",
        "reset-too-many-for-available", "reset-missing-bucket", "reset-no-clears-left",
        "reset-duplicate-clears", "reset-invalid-inventory",
        "money-exact", "money-one-step-over", "money-wide", "money-wide-over",
        "money-null-percentage", "money-null-reset",
        "hidden-buckets-bucket-before-group", "hidden-buckets-group-before-bucket",
        "hidden-buckets-duplicate", "hidden-buckets-overflow", "hidden-buckets-both-keys",
        "hidden-amount-unknown-class", "hidden-unknown-provider", "empty-lists-marker"
    ]

    private let walletDecodes: Set<String> = [
        "absent-credits", "grant-unknown-kind", "grant-bad-state-and-limit", "invalid-unit",
        "unknown-currency", "unknown-class", "duplicate-wallet", "wallet-limit", "balance-mismatch",
        "balance-part-exceeds", "negative-total", "grant-order", "grant-no-expiry-last",
        "empty-wallet", "spend-only-wrong-time", "optional-fields-isolated"
    ]

    private let recordDecodes: Set<String> = [
        "account-limit", "bucket-limit", "nullable-absent",
        "record-invalid-published_at", "record-missing-published", "published-out-of-domain"
    ]

    // Every untested kind has a stated scope boundary. Within decode, the
    // allowlist above is the projection covered here, plus the raw JSON
    // rejection cases. The other decoder cases are counted below by name.
    private let unsupportedKinds = [
        "merge": "Cross-device selection, folding, visibility and amount merging"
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
        let decodes = amountDecodes.union(recordDecodes).union(walletDecodes)
        for (name, vector) in cases.sorted(by: { $0.key < $1.key }) {
            let kind = try XCTUnwrap(vector["operation"] as? String, name)
            if unsupportedKinds[kind] != nil {
                omitted[kind, default: []].append(name)
                continue
            }
            if kind == "tag" {
                try compareTag(vector, name: name)
                covered[kind, default: 0] += 1
                continue
            }
            let records = try XCTUnwrap(vector["records"] as? [String: Any], name)
            if kind == "decode" && ["forbidden-fraction", "forbidden-integer"].contains(name) {
                let raw = try XCTUnwrap(records.values.first, name)
                XCTAssertThrowsError(try json(raw).encoded(), name)
                covered[kind, default: 0] += 1
                continue
            }
            if kind == "decode" && !decodes.contains(name) {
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
                if recordDecodes.contains(name) {
                    try compare(record.wire, expectedSnapshot, name: name)
                }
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
        XCTAssertEqual(visitedDecodes, decodes)
        XCTAssertEqual(covered, ["decode": 49, "fit_snapshot": 10, "fit_presentation": 1, "publication": 4, "tag": 9])
        XCTAssertEqual(omitted.mapValues(\.count), ["decode": 56, "merge": 58])
        XCTAssertEqual(covered.values.reduce(0, +) + omitted.values.flatMap { $0 }.count, cases.count)
        print("V2-QUOTA vectors covered: 73 (49 decode, 10 fit_snapshot, 1 fit_presentation, 4 publication, 9 tag)")
        print("V2-QUOTA decode scope exclusions (legacy/base fields, shares, pool and estimate validation):",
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

    func testRefitsCompleteStrippedCandidate() throws {
        let money: SyncJSON = .object(["unit": .string("USD"), "future": .string(String(repeating: "x", count: 200))])
        let bucket: SyncJSON = .object(["id": .string("weekly"), "shares": .array([.int(1)]), "money": money])
        let account: SyncJSON = .object(["provider": .string("claude"), "account": .string("test"),
                                         "buckets": .array([bucket])])
        let rebuilt: SyncJSON = .object(["accounts": .array([account]), "presentation": .object([:])])
        let stripped = SyncQuotaFitting.stripAmounts(rebuilt)
        let limit = try stripped.encoded().count
        let before = try SyncQuotaFitting.fit(rebuilt, limit: limit)
        let after = try SyncQuotaFitting.fit(stripped, limit: limit)
        XCTAssertEqual(before.stages, ["shares_and_estimates", "amounts_and_hiding"])
        XCTAssertNil(before.snapshot?["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
        XCTAssertEqual(after.snapshot, stripped)
        XCTAssertNotNil(after.snapshot?["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
    }

    func testFittingAndWithdrawalPreservePresentationMarkerState() throws {
        let now: Int64 = 1_800_000_000
        let tag = String(repeating: "A", count: 43)
        let money = try XCTUnwrap(SyncQuotaMoney(unit: "USD", limitMicros: 100, remainingMicros: 80, observedAt: now))
        let bucket = DeviceSyncQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: 20, money: money)
        let account = SyncQuota.Entry(tool: .claude, accountHash: tag, fetchedAt: now, plan: nil, buckets: [bucket],
                                      extras: .init(deviceLocal: true))
        let base = SyncQuota.Record(publishedAt: now, entries: [account]).wire
        XCTAssertEqual(base["presentation"], .object([:]), "the Mac adds its own marker")
        let markers: [SyncJSON?] = [nil, .null, .string("invalid"), .object([:])]
        for marker in markers {
            let input = base.setting("presentation", marker)
            let fitted = try SyncQuotaFitting.fit(input)
            try compare(try XCTUnwrap(fitted.snapshot), input, name: "full fit")
            let expected = SyncQuotaFitting.stripAmounts(input)
            let reduced = try SyncQuotaFitting.fit(input, limit: expected.encoded().count)
            XCTAssertEqual(reduced.stages, ["shares_and_estimates", "amounts_and_hiding"])
            try compare(try XCTUnwrap(reduced.snapshot), expected, name: "second cohort")
            let publication = try SyncQuotaFitting.publication(input, now: now, enabled: true)
            try compare(try XCTUnwrap(publication.before.snapshot), input, name: "before withdrawal")
            try compare(try XCTUnwrap(publication.after.snapshot), expected, name: "after withdrawal")
            for payload in [fitted.snapshot, reduced.snapshot, publication.after.snapshot] {
                let viewed = SyncViewerPayloads.quotaSnapshot(["writer": [try XCTUnwrap(payload)]], now: now)
                XCTAssertEqual(viewed.annotatingDevices, marker == .object([:]) ? ["writer"] : [])
            }
        }
    }

    func testWithdrawalPreservesHiddenListsAgainstReference() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "quota", withExtension: "json", subdirectory: "device-sync-v2"))
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(file["cases"] as? [String: [String: Any]])
        let vector = try XCTUnwrap(cases["withdraw-amounts"])
        let records = try XCTUnwrap(vector["records"] as? [String: Any])
        let raw = try json(XCTUnwrap(records.values.first))
        let presentation = try XCTUnwrap(raw["presentation"])
            .setting("hidden_buckets", .array([.object(["provider": .string("claude"), "bucket": .string("weekly")])]))
            .setting("hidden_amounts", .array([.object(["provider": .string("claude"), "class": .string("extra_usage")])]))
        let now = try XCTUnwrap(vector["now"] as? Int64)
        let result = try SyncQuotaFitting.publication(raw.setting("presentation", presentation), now: now, enabled: true)
        // quota.py publication_snapshots at 7ad59f5, hashed with wire.canonical.
        XCTAssertEqual(digest(try XCTUnwrap(result.before.snapshot).encoded()),
                       "a5e32710c82a5afe6e734f6f2e3ab273c779c9b3e04ec91590f4d09859cff596")
        XCTAssertEqual(digest(try XCTUnwrap(result.after.snapshot).encoded()),
                       "23d0ad7aaa5fe61404b3803ac81d921bbae7bd73db421f68ccbaa9279418e8bb")
        for side in [result.before, result.after] {
            XCTAssertEqual(side.stages, [])
            XCTAssertEqual(side.presentationRemoved, [])
        }
    }

    func testAmountRoundTripUsesReaderTimeAndExactBucketID() throws {
        let now: Int64 = 1_800_000_000
        let bucket: SyncJSON = .object(["id": .string(" weekly"), "title": .string("Weekly"),
            "short_label": .string("W"), "not_started": .bool(false), "used_ppm": .int(200_000),
            "money": .object(["unit": .string("USD"), "limit_micros": .int(100), "remaining_micros": .int(80),
                              "observed_at": .int(now - 60)])])
        let reset: SyncJSON = .object(["available": .int(1), "observed_at": .int(now - 60),
            "credits": .array([.object(["expires_at": .int(now + 600), "clears": .array([.string(" weekly")])])])])
        let account: SyncJSON = .object(["provider": .string("claude"), "account": .string(String(repeating: "A", count: 43)),
            "fetched_at": .int(now), "buckets": .array([bucket]), "reset_credits": reset])
        for stamp in [SyncJSON.int(now - 600), .int(now + 301), .null] {
            let payload: SyncJSON = .object(["schema": .int(1), "kind": .string("quota_snapshot"),
                "published_at": stamp, "accounts": .array([account]), "presentation": .object(["display_mode": .string("used")])])
            let decoded = try XCTUnwrap(SyncQuota.Record(payload, now: now))
            let encoded = try XCTUnwrap(decoded.wire["accounts"]?.items?.first)
            XCTAssertEqual(encoded["reset_credits"], reset)
            XCTAssertEqual(encoded["buckets"]?.items?.first?["id"], bucket["id"])
            XCTAssertEqual(encoded["buckets"]?.items?.first?["money"], bucket["money"])
        }
    }

    func testLabelsRejectAtSignInsideCombinedGrapheme() {
        let label = "a@\u{0301}b"
        XCTAssertNil(SyncQuotaWire.label(label, limit: 160))
        XCTAssertNil(SyncQuotaWire.safeLabel(label, limit: 160))
        XCTAssertEqual(SyncQuotaPresentation(hiddenBuckets: [.init(provider: "claude", target: .bucket(label))]).wire,
                       .object([:]))
    }

    private func compareTag(_ vector: [String: Any], name: String) throws {
        func hex(_ text: String) throws -> Data {
            let digits = Array(text)
            return try Data(stride(from: 0, to: digits.count, by: 2).map {
                try XCTUnwrap(UInt8(String(digits[$0...($0 + 1)]), radix: 16), name)
            })
        }
        let provider = try XCTUnwrap((vector["provider"] as? String).flatMap(ToolType.init(rawValue:)), name)
        let scalar = try hex(XCTUnwrap(vector["scalar_hex"] as? String, name))
        let kind = try XCTUnwrap(vector["kind"] as? String, name)
        let evidence = vector["evidence"] as? [String] ?? []
        let tag: String
        switch kind {
        case "provider-id":
            tag = SyncQuota.accountHash(tool: provider, fields: [.text(kind), .bytes(try hex(
                XCTUnwrap(vector["evidence_hex"] as? String, name)))], scalar: scalar)
        case "email":
            let local = DeviceSyncLocalQuota(identity: .init(id: "fixture", tool: provider, source: .oauthCLI),
                                            snapshot: nil, portableEmail: try XCTUnwrap(evidence.first, name))
            tag = SyncQuota.accountHash(local, scalar: scalar, device: "unused", protocolEmail: true)
        case "device-local":
            let local = DeviceSyncLocalQuota(identity: .init(id: evidence[1], tool: provider, source: .oauthCLI),
                                            snapshot: nil)
            tag = SyncQuota.accountHash(local, scalar: scalar, device: evidence[0])
        default:
            return XCTFail("Unknown tag kind: \(kind)")
        }
        XCTAssertEqual(tag, vector["expected"] as? String, name)
    }

    private func amountProjection(_ wire: SyncJSON) -> SyncJSON {
        let accounts = (wire["accounts"]?.items ?? []).map { account in
            SyncJSON.object(["buckets": .array((account["buckets"]?.items ?? []).map {
                SyncJSON.object([:]).setting("money", $0["money"])
            })]).setting("reset_credits", account["reset_credits"]).setting("credits", account["credits"])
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
