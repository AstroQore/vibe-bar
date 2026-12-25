import XCTest
@testable import VibeBarCore

/// A bucket's product split travels in the synced quota record so a phone can
/// draw the Mac's segmented bar — in a closed vocabulary, bounded, and
/// without ever invalidating the bucket that carries it.
final class DeviceSyncQuotaSharesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var time: Int64 { Int64(now.timeIntervalSince1970) }
    private let scalar = Data(repeating: 7, count: 32)
    private let peer = "11111111-1111-4111-8111-111111111111"

    private func local(_ tool: ToolType, buckets: [QuotaBucket]) -> DeviceSyncLocalQuota {
        .init(identity: .init(id: "local-\(tool.rawValue)", tool: tool, accountId: "synthetic-portable-account",
                              source: .oauthCLI),
              snapshot: .init(accountId: "local-\(tool.rawValue)", tool: tool, buckets: buckets, queriedAt: now))
    }

    private func codexWeekly() -> QuotaBucket {
        QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 25.3,
                    resetAt: now.addingTimeInterval(86_400), rawWindowSeconds: 604_800,
                    shares: [
                        QuotaBucketShare(label: CodexUsageGrouping.surface("desktop_app"), usedPercent: 24),
                        QuotaBucketShare(label: CodexUsageGrouping.surface("work_web"), usedPercent: 1),
                        QuotaBucketShare(label: CodexUsageGrouping.surface("exec"), usedPercent: 0.3)
                    ])
    }

    /// What `DeviceSyncQuotaService.publish` sends for these accounts.
    private func published(_ accounts: [DeviceSyncLocalQuota]) throws -> (wire: SyncJSON, bytes: Data) {
        let entries = try accounts.map { try XCTUnwrap(SyncQuota.entry($0, scalar: scalar, device: peer, now: time)) }
        let wire = try XCTUnwrap(SyncQuota.Record(publishedAt: time, entries: entries).fittedWire())
        return (wire, try wire.encoded())
    }

    /// The Mac's read of a record another device published, through the bytes.
    private func macBuckets(_ bytes: Data) throws -> [DeviceSyncQuotaBucket] {
        let wire = try SyncJSON.decode(bytes)
        return try XCTUnwrap(SyncQuota.Record(wire, now: time)?.entries.first).buckets
    }

    private func viewerBuckets(_ bytes: Data) throws -> [SyncViewQuotaBucket] {
        let wire = try SyncJSON.decode(bytes)
        return try XCTUnwrap(SyncViewerPayloads.quota([peer: [wire]], now: time).first).buckets
    }

    /// The first bucket's wire with `shares` replaced (nil removes the key).
    private func replacingShares(in wire: SyncJSON, with shares: SyncJSON?) throws -> Data {
        let accounts = try XCTUnwrap(wire["accounts"]?.items)
        var account = accounts[0]
        var buckets = try XCTUnwrap(account["buckets"]?.items)
        buckets[0] = buckets[0].setting("shares", shares)
        account = account.setting("buckets", .array(buckets))
        return try wire.setting("accounts", .array([account] + accounts.dropFirst())).encoded()
    }

    // MARK: round trip

    func testCodexWeeklySharesRoundTripFromPublisherToMacAndViewer() throws {
        let (_, bytes) = try published([local(.codex, buckets: [codexWeekly()])])
        let expected = [QuotaBucketShare(label: "Desktop app", usedPercent: 24),
                        QuotaBucketShare(label: "ChatGPT Work", usedPercent: 1),
                        QuotaBucketShare(label: "Exec", usedPercent: 0.3)]
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(#""shares":[{"label":"Desktop app","used_ppm":240000}"#),
                      "Points of the window in ppm, the bucket's own unit")

        let mac = try XCTUnwrap(macBuckets(bytes).first)
        XCTAssertEqual(mac.usedPercent, 25.3)
        XCTAssertEqual(mac.shares, expected)

        let entry = try XCTUnwrap(SyncQuota.Record(SyncJSON.decode(bytes), now: time)?.entries.first)
        let drawn = try XCTUnwrap(entry.snapshot(source: .init(deviceID: peer, isRemote: true))
            .overlay(on: nil, accountID: "mac-account").buckets.first)
        XCTAssertEqual(drawn.shares, expected, "A Mac without its own reading draws the peer's split")

        let viewer = try XCTUnwrap(viewerBuckets(bytes).first)
        XCTAssertEqual(viewer.shares, mac.shares, "The phone exposes exactly what the Mac decodes")
        XCTAssertEqual(viewer.quotaBucket.shares, drawn.shares)
        XCTAssertEqual(viewer.shareBreakdown, QuotaShareBreakdown(shares: try XCTUnwrap(drawn.shares)))
        XCTAssertEqual(viewer.shareBreakdown?.rows.map(\.label), ["Desktop app", "ChatGPT Work", "Exec"])
        XCTAssertEqual(viewer.shareBreakdown?.rows.map(\.points), [24, 1, 0])
    }

    func testPublishedEntryEqualsTheDecodedEntry() throws {
        let account = local(.codex, buckets: [codexWeekly()])
        let entry = try XCTUnwrap(SyncQuota.entry(account, scalar: scalar, device: peer, now: time))
        let bytes = try SyncQuota.Record(publishedAt: time, entries: [entry]).wire.encoded()
        XCTAssertEqual(try SyncQuota.Record(SyncJSON.decode(bytes), now: time)?.entries, [entry],
                       "Otherwise the publisher would see a change on every tick")
    }

    // MARK: privacy

    func testFreeTextLabelIsPublishedAsOtherAndNeverReachesTheWire() throws {
        let weekly = QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 6, shares: [
            QuotaBucketShare(label: "Claude Code", usedPercent: 3),
            QuotaBucketShare(label: "Example Org Secret Project", usedPercent: 1.5),
            QuotaBucketShare(label: "Another Free Text Product", usedPercent: 1),
            QuotaBucketShare(label: "other", usedPercent: 0.5)
        ])
        let (_, bytes) = try published([local(.claude, buckets: [weekly])])
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(text.contains("Example Org"))
        XCTAssertFalse(text.contains("Secret Project"))
        XCTAssertFalse(text.contains("Free Text"))
        XCTAssertEqual(try XCTUnwrap(macBuckets(bytes).first).shares, [
            QuotaBucketShare(label: "Claude Code", usedPercent: 3),
            QuotaBucketShare(label: "Other", usedPercent: 3)
        ], "Every unlisted label is summed into one Other entry")
    }

    func testGrokPassThroughProductNameIsFoldedIntoOther() throws {
        let shares = [QuotaBucketShare(label: GrokQuotaAdapter.productLabel("GrokChat"), usedPercent: 2),
                      QuotaBucketShare(label: GrokQuotaAdapter.productLabel("GrokTelepathy"), usedPercent: 1),
                      QuotaBucketShare(label: "Build", usedPercent: 1)]
        XCTAssertEqual(SyncQuotaShares.publishable(shares, bucketPPM: 40_000), [
            QuotaBucketShare(label: "Chat", usedPercent: 2),
            QuotaBucketShare(label: "Other", usedPercent: 1),
            QuotaBucketShare(label: "Grok Build", usedPercent: 1)
        ], "A legacy label is published under today's name")
    }

    func testReaderFoldsAnUnlistedLabelIntoOther() throws {
        let (wire, _) = try published([local(.codex, buckets: [codexWeekly()])])
        let bytes = try replacingShares(in: wire, with: .array([
            .object(["label": .string("Desktop app"), "used_ppm": .int(200_000)]),
            .object(["label": .string("Brand New Surface"), "used_ppm": .int(30_000)]),
            .object(["label": .string("Other"), "used_ppm": .int(20_000)]),
            .object(["label": .string("Some Project Name"), "used_ppm": .int(3_000), "extra": .bool(true)])
        ]))
        let expected = [QuotaBucketShare(label: "Desktop app", usedPercent: 20),
                        QuotaBucketShare(label: "Other", usedPercent: 5.3)]
        XCTAssertEqual(try XCTUnwrap(macBuckets(bytes).first).shares, expected)
        XCTAssertEqual(try XCTUnwrap(viewerBuckets(bytes).first).shares, expected)
    }

    func testVocabularyCoversEveryLabelTheAppProduces() {
        var produced = Set(CodexUsageGrouping.surfaceLabels.values)
        produced.formUnion([CodexUsageGrouping.other, CodexUsageGrouping.unknown])
        produced.formUnion(SharedPoolSummary.displayOrder)
        produced.formUnion(SharedPoolSummary.legacyLabels.values)
        produced.formUnion((0...64).compactMap { GrokQuotaAdapter.productLabel(code: $0) })
        produced.formUnion(["GrokBuild", "GrokChat", "GrokImagine", "GrokVoice", "GrokAPI", "GrokBot", "Bugbot"]
            .map(GrokQuotaAdapter.productLabel))
        produced.formUnion(QuotaProductHarnessTable.entries.map(\.product))
        produced.formUnion(["Chats", "Cowork"])  // claude.ai's usage-by-product rows
        for label in produced {
            XCTAssertEqual(QuotaShareVocabulary.syncLabel(label), label, "\(label) is published as itself")
        }
        for legacy in SharedPoolSummary.legacyLabels.keys {
            XCTAssertNotNil(QuotaShareVocabulary.syncLabel(legacy))
        }
        for label in QuotaShareVocabulary.syncLabels {
            XCTAssertEqual(SyncQuotaWire.safeLabel(label, limit: SyncQuotaShares.labelLimit), label)
        }
        XCTAssertEqual(Set(QuotaShareVocabulary.syncLabels), produced,
                       "Nothing on the list that the app cannot itself produce")
    }

    // MARK: malformed shares

    func testMalformedSharesDropOnlyTheShares() throws {
        let (wire, _) = try published([local(.codex, buckets: [codexWeekly()])])
        let reference = try XCTUnwrap(macBuckets(replacingShares(in: wire, with: nil)).first)
        func entry(_ label: SyncJSON, _ ppm: SyncJSON) -> SyncJSON { .object(["label": label, "used_ppm": ppm]) }
        let cases: [String: SyncJSON] = [
            "too many": .array((0..<17).map { _ in entry(.string("CLI"), .int(1_000)) }),
            "negative": .array([entry(.string("CLI"), .int(-1))]),
            "above a million": .array([entry(.string("CLI"), .int(1_000_001))]),
            "sum above the bucket": .array([entry(.string("CLI"), .int(253_000)), entry(.string("Exec"), .int(20_001))]),
            "not an array": .string("CLI"),
            "object instead of array": .object(["label": .string("CLI"), "used_ppm": .int(1)]),
            "entry not an object": .array([.string("CLI")]),
            "label not a string": .array([entry(.int(3), .int(1_000))]),
            "missing label": .array([.object(["used_ppm": .int(1_000)])]),
            "ppm not an integer": .array([entry(.string("CLI"), .string("1000"))]),
            "ppm null": .array([entry(.string("CLI"), .null)]),
            "oversized label": .array([entry(.string(String(repeating: "a", count: 49)), .int(1_000))]),
            "empty label": .array([entry(.string(""), .int(1_000))]),
            "mailbox label": .array([entry(.string("someone@example.com"), .int(1_000))]),
            "control character": .array([entry(.string("CLI\u{7}"), .int(1_000))]),
            "empty array": .array([])
        ]
        for (name, shares) in cases {
            let bytes = try replacingShares(in: wire, with: shares)
            let mac = try XCTUnwrap(macBuckets(bytes).first, name)
            XCTAssertNil(mac.shares, name)
            XCTAssertEqual(mac, reference, "\(name): the bucket itself is kept unchanged")
            let viewer = try XCTUnwrap(viewerBuckets(bytes).first, name)
            XCTAssertNil(viewer.shares, name)
            XCTAssertEqual(viewer.usedPercent, 25.3, name)
        }
        // At the tolerance exactly is still a split of this reading.
        let edge = try replacingShares(in: wire, with: .array([entry(.string("CLI"), .int(253_000 + 20_000))]))
        XCTAssertEqual(try XCTUnwrap(macBuckets(edge).first).shares?.count, 1)
    }

    func testSharesOnABucketWithoutAPercentageAreIgnored() throws {
        let (wire, _) = try published([local(.codex, buckets: [codexWeekly()])])
        let accounts = try XCTUnwrap(wire["accounts"]?.items)
        var buckets = try XCTUnwrap(accounts[0]["buckets"]?.items)
        buckets[0] = buckets[0].setting("used_ppm", .null)
        let bytes = try wire.setting("accounts", .array([accounts[0].setting("buckets", .array(buckets))])).encoded()
        let mac = try XCTUnwrap(macBuckets(bytes).first)
        XCTAssertNil(mac.usedPercent)
        XCTAssertNil(mac.shares)
        XCTAssertNil(try XCTUnwrap(viewerBuckets(bytes).first).shares)

        var incomplete = codexWeekly()
        incomplete.quantity = QuotaQuantity(coverageComplete: false)
        let (_, omitted) = try published([local(.codex, buckets: [incomplete])])
        XCTAssertFalse(String(decoding: omitted, as: UTF8.self).contains("shares"),
                       "The key is omitted when the bucket has no percentage")
    }

    // MARK: compatibility

    func testRecordWithoutTheFieldDecodesExactlyAsBefore() throws {
        var plain = codexWeekly()
        plain.shares = nil
        let (_, bytes) = try published([local(.codex, buckets: [plain])])
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("shares"))
        let mac = try XCTUnwrap(macBuckets(bytes).first)
        XCTAssertEqual(mac, DeviceSyncQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 25.3,
                                                  resetAt: now.addingTimeInterval(86_400), windowSeconds: 604_800))
        XCTAssertNil(try XCTUnwrap(viewerBuckets(bytes).first).shares)
    }

    func testTheExtraKeyLeavesEveryOtherBucketFieldAsAnOlderReaderSeesIt() throws {
        let (wire, withShares) = try published([local(.codex, buckets: [codexWeekly()])])
        let withoutShares = try replacingShares(in: wire, with: nil)
        let (a, b) = (try XCTUnwrap(macBuckets(withShares).first), try XCTUnwrap(macBuckets(withoutShares).first))
        XCTAssertNotNil(a.shares)
        XCTAssertEqual(a.withoutShares, b, "Every field an older reader decodes is unchanged by the key")
        let (v, w) = (try XCTUnwrap(viewerBuckets(withShares).first), try XCTUnwrap(viewerBuckets(withoutShares).first))
        XCTAssertEqual([v.id, v.title, v.shortLabel], [w.id, w.title, w.shortLabel])
        XCTAssertEqual(v.usedPercent, w.usedPercent)
        XCTAssertEqual(v.resetAt, w.resetAt)
        XCTAssertEqual(v.windowSeconds, w.windowSeconds)
        XCTAssertEqual(v.notStarted, w.notStarted)
        XCTAssertEqual(v.hasRollingReset, w.hasRollingReset)
    }

    // MARK: overlay

    func testOverlayKeepsSharesWithThePercentageTheyBelongTo() throws {
        let reset = now.addingTimeInterval(86_400)
        let localShares = [QuotaBucketShare(label: "Desktop app", usedPercent: 10)]
        let remoteShares = [QuotaBucketShare(label: "CLI", usedPercent: 20)]
        let mine = AccountQuota(accountId: "acct", tool: .codex, buckets: [
            QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 10, resetAt: reset,
                        rawWindowSeconds: 604_800, shares: localShares)
        ], queriedAt: now.addingTimeInterval(-600))
        func snapshot(_ percent: Double?, _ shares: [QuotaBucketShare]?, remote: Bool = true) -> DeviceSyncQuotaSnapshot {
            .init(accountHash: "hash", tool: .codex, plan: nil, buckets: [
                .init(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: percent, resetAt: reset,
                      windowSeconds: 604_800, shares: shares)
            ], fetchedAt: now, source: .init(deviceID: peer, isRemote: remote))
        }

        let newer = try XCTUnwrap(snapshot(20, remoteShares).overlay(on: mine, accountID: "acct").buckets.first)
        XCTAssertEqual(newer.usedPercent, 20)
        XCTAssertEqual(newer.shares, remoteShares, "The peer's percentage brings the peer's split")

        let bare = try XCTUnwrap(snapshot(20, nil).overlay(on: mine, accountID: "acct").buckets.first)
        XCTAssertNil(bare.shares, "This Mac's split never decorates another reading's percentage")

        let kept = try XCTUnwrap(snapshot(nil, remoteShares).overlay(on: mine, accountID: "acct").buckets.first)
        XCTAssertEqual(kept.usedPercent, 10, "Same cycle, no remote percentage: this Mac's measurement stays")
        XCTAssertEqual(kept.shares, localShares, "…with this Mac's split, never the peer's")

        let own = try XCTUnwrap(snapshot(10, remoteShares, remote: false).overlay(on: mine, accountID: "acct").buckets.first)
        XCTAssertEqual(own.shares, localShares, "This Mac's own observation keeps its unfolded local split")
    }

    // MARK: size

    func testMaximumSharesOnTheMaximumNumberOfBucketsFitTheRecord() throws {
        let labels = Array(QuotaShareVocabulary.syncLabels.prefix(SyncQuotaShares.maximumEntries))
        func long(_ prefix: String, _ index: Int, _ bytes: Int) -> String {
            let head = "\(prefix)\(index)-"
            return head + String(repeating: "x", count: bytes - head.utf8.count)
        }
        let buckets = (0..<SyncQuota.maximumBuckets).map { index in
            QuotaBucket(id: long("bucket", index, 160), title: long("title", index, 160),
                        shortLabel: long("s", index, 80), usedPercent: 99.9999,
                        resetAt: now.addingTimeInterval(86_400), rawWindowSeconds: 604_800,
                        groupTitle: long("group", index, 160),
                        shares: labels.map { QuotaBucketShare(label: $0, usedPercent: 6.2499) })
        }
        let entry = try XCTUnwrap(SyncQuota.entry(local(.codex, buckets: buckets), scalar: scalar, device: peer, now: time))
        XCTAssertEqual(entry.buckets.count, SyncQuota.maximumBuckets)
        XCTAssertTrue(entry.buckets.allSatisfy { $0.shares?.count == SyncQuotaShares.maximumEntries })
        let record = SyncQuota.Record(publishedAt: time, entries: [entry])
        let wire = try XCTUnwrap(record.fittedWire())
        XCTAssertEqual(wire, record.wire, "One account at the bucket maximum keeps every share")
        XCTAssertLessThanOrEqual(try wire.encoded().count, SyncQuota.limit)
        XCTAssertEqual(SyncQuota.Record(wire, now: time)?.entries, [entry])
    }

    func testSharesAreDroppedBeforeTheRecordIsRefused() throws {
        let labels = Array(QuotaShareVocabulary.syncLabels.prefix(SyncQuotaShares.maximumEntries))
        let buckets = (0..<SyncQuota.maximumBuckets).map { index in
            QuotaBucket(id: "bucket-\(index)", title: "Weekly", shortLabel: "Weekly", usedPercent: 99,
                        shares: labels.map { QuotaBucketShare(label: $0, usedPercent: 6) })
        }
        let entries = try (0..<5).map { index -> SyncQuota.Entry in
            let account = DeviceSyncLocalQuota(
                identity: .init(id: "local-\(index)", tool: .codex, accountId: "synthetic-portable-\(index)", source: .oauthCLI),
                snapshot: .init(accountId: "local-\(index)", tool: .codex, buckets: buckets, queriedAt: now))
            return try XCTUnwrap(SyncQuota.entry(account, scalar: scalar, device: peer, now: time))
        }
        let record = SyncQuota.Record(publishedAt: time, entries: entries)
        XCTAssertGreaterThan(try record.wire.encoded().count, SyncQuota.limit, "precondition: too big with shares")
        let wire = try XCTUnwrap(record.fittedWire())
        let unshared = record.wire["accounts"]?.items?.map { account in
            account.setting("buckets", account["buckets"]?.items.map { .array($0.map { $0.setting("shares", nil) }) })
        }
        XCTAssertEqual(wire, record.wire.setting("accounts", unshared.map(SyncJSON.array)))
        XCTAssertLessThanOrEqual(try wire.encoded().count, SyncQuota.limit)
        let decoded = try XCTUnwrap(SyncQuota.Record(wire, now: time))
        XCTAssertEqual(decoded.entries.count, 5)
        XCTAssertTrue(decoded.entries.allSatisfy { $0.buckets.count == SyncQuota.maximumBuckets && $0.buckets.allSatisfy { $0.shares == nil } })
    }
}
