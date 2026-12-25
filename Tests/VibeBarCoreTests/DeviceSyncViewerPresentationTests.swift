import Foundation
import XCTest
@testable import VibeBarCore

/// The viewer's bounded reads, the optional quota presentation additions,
/// the layout a phone draws them with, and starting from disk alone.
final class DeviceSyncViewerPresentationTests: XCTestCase {
    private let now: Int64 = 1_800_000_000
    private let mac = "11111111-1111-4111-8111-111111111111"
    private let server = "22222222-2222-4222-8222-222222222222"

    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: A — usage days read only the day records

    private func cost(_ tool: String, _ day: String, tokens: Int64, micros: Int64) -> SyncJSON {
        .object(["schema": .int(1), "kind": .string("usage_cost_day"), "id": .string("cost/\(tool)/\(day)"),
                 "tool": .string(tool), "day": .string(day), "tokens": .int(tokens), "micros": .int(micros),
                 "early": .bool(false), "account": .null,
                 "models": .array([.array([.string("example-model"), .int(tokens), .int(micros)])])])
    }

    /// Writes rows straight into the visible phase, as a drained feed page
    /// leaves them. `payload` is stored as given, so a test can store bytes
    /// that would throw if anything tried to parse them.
    private func insertVisible(_ store: SyncStore, owner: String, payloads: [Data],
                               collection: String = SyncCollection.usage, bucket: Int64? = nil) async throws {
        let db = try await store.db()
        _ = try db.transaction {
            for payload in payloads {
                let key = SyncCrypto.sha(payload + Data(owner.utf8))
                try db.run("INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?,?,?)", [
                    .int(SyncStore.Phase.visible.rawValue), .text(collection), .text(owner),
                    .int(bucket ?? Int64(key.first ?? 0)), .bytes(key), .int(1), .int(1), .bytes(Data()), .bytes(Data()),
                    .bytes(payload), .int(0)
                ])
            }
        }
    }

    private func dayRecords(for device: Int) throws -> [SyncJSON] {
        var records: [SyncJSON] = []
        for offset in 0..<500 {
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(offset) * 86_400)
            let day = ISO8601DateFormatter.string(from: date, timeZone: TimeZone(identifier: "UTC")!,
                                                  formatOptions: [.withFullDate])
            records.append(cost(offset.isMultiple(of: 2) ? "codex" : "claude", day,
                                tokens: Int64(1_000 + offset + device), micros: Int64(10_000 * (offset + 1))))
            if offset.isMultiple(of: 3) {
                records.append(try XCTUnwrap(SyncTokenAuthority.record(
                    .init(tool: offset.isMultiple(of: 2) ? .codex : .claude, day: day, tokens: Int64(5_000 + offset)),
                    early: false).payload))
            }
        }
        return records
    }

    func testUsageDaysReadOnlyDayRecordsBesideLargeHourDetail() async throws {
        let root = try temporaryRoot()
        let store = SyncStore(directory: root.appendingPathComponent("phone", isDirectory: true))
        var expected: [String: [SyncJSON]] = [:]
        for (index, owner) in [mac, server].enumerated() {
            let days = try dayRecords(for: index)
            expected[owner] = days
            var payloads = try days.map { try $0.encoded() }
            // Request detail far over the day bound whose bytes even contain
            // the day kind. It is not JSON: parsing any of it would throw.
            let filler = Data(repeating: UInt8(ascii: "x"), count: 512 * 1_024)
            for part in 0..<12 {
                payloads.append(Data("{\"kind\":\"usage_cost_day\",\"part\":\(part),".utf8) + filler)
            }
            // Small detail of another kind, also not JSON: never selected.
            for part in 0..<40 { payloads.append(Data("{\"kind\":\"usage_hour\",\"broken\":\(part)".utf8)) }
            // Valid small detail that names the day kind only in a nested
            // object: selected by the byte test, dropped by the kind check.
            let nested = SyncJSON.object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/x/\(index)"),
                                          "events": .array([.object(["kind": .string("usage_cost_day")])])])
            payloads.append(try nested.encoded())
            try await insertVisible(store, owner: owner, payloads: payloads)
        }

        var pages = 0
        var totals = SyncViewerPayloads.UsageDayAccumulator()
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            let finished = try await SyncViewer.readPages(owners: [server, mac], kinds: SyncViewerPayloads.usageDayKinds,
                                                          pageSize: 64, fetch: { owner, after, limit in
                pages += 1
                return try await store.visiblePage(owner: owner, collection: SyncCollection.usage,
                                                   kinds: SyncViewerPayloads.usageDayKinds,
                                                   maximumPayloadBytes: SyncCollection.usageDayPayloadLimit,
                                                   after: after, limit: limit)
            }, consume: { totals.add($1, device: $0) })
            XCTAssertTrue(finished)
        }
        let days = totals.days()
        XCTAssertEqual(days, SyncViewerPayloads.usageDays(expected))
        XCTAssertEqual(days.count, 500)
        XCTAssertGreaterThan(pages, 2 * (667 / 64), "the read is paged")
        // Twelve megabytes of hour detail per device are skipped on their
        // length; the read costs what a thousand small rows cost.
        XCTAssertLessThan(elapsed, .seconds(3), "usage days took \(elapsed)")

        // The same bound protects a whole-collection read too: the old
        // unbounded read parses every payload and fails on the detail.
        do {
            _ = try await store.visible(owner: mac, collection: SyncCollection.usage)
            XCTFail("the unbounded read reached past the hour detail")
        } catch {
            XCTAssertTrue(error is SyncProtocolError, "\(error)")
        }
    }

    func testUsageDaysKeepPerDeviceTokens() {
        let ledger = SyncTokenAuthority.record(.init(tool: .codex, day: "2026-12-20", tokens: 900), early: false).payload!
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("codex", "2026-12-20", tokens: 100, micros: 2_000_000), ledger],
            server: [cost("codex", "2026-12-20", tokens: 50, micros: 1_000_000)]
        ])
        XCTAssertEqual(days.first?.tokensByDevice, [mac: 900, server: 50])
        XCTAssertEqual(days.first?.tokens, 950)
        XCTAssertEqual(days.first?.byDevice, [mac: 2_000_000, server: 1_000_000])
        let cursorLedger = SyncTokenAuthority.record(.init(tool: .cursor, day: "2026-12-20", tokens: 100), early: false).payload!
        let cursor = SyncViewerPayloads.usageDays([mac: [cost("cursor", "2026-12-20", tokens: 1_000, micros: 500), cursorLedger]])
        XCTAssertEqual(cursor.first?.tokensByDevice, [mac: 100])
        XCTAssertEqual(cursor.first?.tokens, 100)
    }

    // MARK: B2 — optional presentation additions on the wire

    private func bucket(_ id: String, _ title: String, short: String, group: String? = nil, ppm: Int64? = 250_000) -> SyncJSON {
        .object(["id": .string(id), "title": .string(title), "short_label": .string(short),
                 "group_title": group.map(SyncJSON.string) ?? .null, "used_ppm": ppm.map(SyncJSON.int) ?? .null,
                 "reset_at": .int(now + 3_600), "window_seconds": .null, "not_started": .bool(false)])
    }

    private func account(_ tool: String, tag: UInt8, fetched: Int64, plan: String? = nil, buckets: [SyncJSON],
                         extra: [SyncJSONKey: SyncJSON] = [:]) -> SyncJSON {
        var fields: [SyncJSONKey: SyncJSON] = [
            "provider": .string(tool), "account": .string(SyncCrypto.b64(Data(repeating: tag, count: 32))),
            "fetched_at": .int(fetched), "plan": plan.map(SyncJSON.string) ?? .null, "buckets": .array(buckets)
        ]
        fields.merge(extra) { _, new in new }
        return .object(fields)
    }

    private func snapshot(_ accounts: [SyncJSON], presentation: SyncJSON? = nil, published: Int64? = nil) -> SyncJSON {
        SyncJSON.object(["kind": .string("quota_snapshot"), "schema": .int(1), "published_at": .int(published ?? now),
                         "accounts": .array(accounts)]).setting("presentation", presentation)
    }

    func testQuotaCapKeepsNewestAccountsAndDeterministicTies() throws {
        let reading = DeviceSyncQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: 20)
        let recent = (0..<255).map { index in
            SyncQuota.Entry(tool: .claude, accountHash: SyncCrypto.b64(Data(repeating: UInt8(index), count: 32)),
                            fetchedAt: now, plan: nil, buckets: [reading])
        }
        let lowTag = SyncCrypto.b64(Data(repeating: 0, count: 32))
        let highTag = SyncCrypto.b64(Data(repeating: 1, count: 32))
        let firstTie = SyncQuota.Entry(tool: .claude, accountHash: lowTag, fetchedAt: now - 1, plan: nil, buckets: [reading])
        let ties = [
            firstTie,
            SyncQuota.Entry(tool: .claude, accountHash: highTag, fetchedAt: now - 1, plan: nil, buckets: [reading]),
            SyncQuota.Entry(tool: .codex, accountHash: lowTag, fetchedAt: now - 1, plan: nil, buckets: [reading])
        ]
        // Give the recent accounts a different namespace from the ties.
        let unique = recent.map { SyncQuota.Entry(tool: .gemini, accountHash: $0.accountHash,
                                                   fetchedAt: $0.fetchedAt, plan: nil, buckets: $0.buckets) } + ties
        let all = Dictionary(uniqueKeysWithValues: unique.reversed().map { ($0.key, $0) })
        let kept = SyncQuota.cappedPublicationEntries(all)
        XCTAssertEqual(kept.count, 256)
        XCTAssertEqual(kept[firstTie.key], firstTie)
        XCTAssertNil(kept[ties[1].key])
        XCTAssertNil(kept[ties[2].key])
        let fitted = try XCTUnwrap(SyncQuota.Record(publishedAt: now, entries: Array(kept.values)).fittedWire())
        XCTAssertEqual(fitted["accounts"]?.items?.count, 256)
    }

    func testSharedPoolValidatesAndDrawsExactUTF8BucketIDs() throws {
        let first = "caf\u{00e9}", second = "cafe\u{0301}"
        let tag: UInt8 = 1
        let hash = SyncCrypto.b64(Data(repeating: tag, count: 32))
        let decision = try XCTUnwrap(SyncQuotaSharedPool(name: nil,
            row: .init(tool: .claude, account: hash, bucket: second), members: []))
        let left = bucket(first, "First", short: "A")
        let right = bucket(second, "Second", short: "B")
        func wire(_ buckets: [SyncJSON]) -> SyncJSON {
            snapshot([account("claude", tag: tag, fetched: now, buckets: buckets)])
                .setting("shared_pool", decision.wire)
        }
        let missing = wire([left])
        XCTAssertNil(SyncQuota.Record(missing, now: now)?.sharedPool)
        XCTAssertTrue(SyncViewerPayloads.quotaSnapshot([mac: [missing]], now: now).sharedPools.isEmpty)
        let both = wire([left, right])
        XCTAssertNotNil(SyncQuota.Record(both, now: now)?.sharedPool)
        let viewed = SyncViewerPayloads.quotaSnapshot([mac: [both]], now: now)
        XCTAssertEqual(viewed.accounts.first?.buckets.map { SyncJSONKey($0.id) }, [SyncJSONKey(first), SyncJSONKey(second)])
        let layout = SyncQuotaLayout.make(viewed, now: Date(timeIntervalSince1970: Double(now)))
        XCTAssertEqual(layout.primary.first?.members.first?.rows.first?.bucket.title, "Second")
    }

    func testQuotaOverlayRetainsDistinctUTF8BucketIdentities() throws {
        let first = "caf\u{00e9}", second = "cafe\u{0301}"
        let left = bucket(first, "Remote first", short: "A", ppm: nil).setting("reset_at", .null)
        let right = bucket(second, "Remote second", short: "B", ppm: nil).setting("reset_at", .null)
        let record = try XCTUnwrap(SyncQuota.Record(snapshot([account("claude", tag: 1, fetched: now,
                                                                     buckets: [left, right])]), now: now))
        let entry = try XCTUnwrap(record.entries.first)
        let local = AccountQuota(accountId: "fixture", tool: .claude, buckets: [
            .init(id: first, title: "Local first", shortLabel: "A", usedPercent: 12),
            .init(id: second, title: "Local second", shortLabel: "B", usedPercent: 34)
        ])
        let result = entry.snapshot(source: .init(deviceID: mac, isRemote: true)).overlay(on: local, accountID: "fixture")
        XCTAssertEqual(result.buckets.map { SyncJSONKey($0.id) }, [SyncJSONKey(first), SyncJSONKey(second)])
        XCTAssertEqual(result.buckets.map(\.usedPercent), [12, 34])
    }

    func testMalformedAdditionsDropAloneAndKeepTheRecord() throws {
        let buckets = [bucket("five_hour", "5 Hours", short: "5h", group: nil)]
        let record = snapshot([
            account("claude", tag: 1, fetched: now - 60, buckets: buckets, extra: [
                "plan_label": .string("owner@example.com"), "state": .string("broken"),
                "last_attempt_at": .int(now + 3_600), "device_local": .string("yes")
            ]),
            account("codex", tag: 2, fetched: now - 30, buckets: buckets, extra: [
                "plan_label": .string("ChatGPT Pro"), "state": .string("needs_sign_in"),
                "last_attempt_at": .int(now - 10), "device_local": .bool(true)
            ])
        ], presentation: .object([
            "core_order": .array([.string("claude"), .int(4)]),
            "visible_core": .array([.string("claude"), .string("chatgptChat"), .string("futureCompany")]),
            "display_mode": .string("sideways"), "stale_after_seconds": .int(10),
            "misc_order": .string("zai")
        ]))
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [record]], now: now)
        XCTAssertEqual(quota.accounts.count, 2)
        let claude = try XCTUnwrap(quota.accounts.first { $0.tool == .claude })
        XCTAssertNil(claude.planLabel)
        XCTAssertNil(claude.state)
        XCTAssertNil(claude.lastAttemptAt)
        XCTAssertFalse(claude.isDeviceLocal)
        XCTAssertEqual(claude.buckets.map(\.id), ["five_hour"])
        let codex = try XCTUnwrap(quota.accounts.first { $0.tool == .codex })
        XCTAssertEqual(codex.planLabel, "ChatGPT Pro")
        XCTAssertEqual(codex.state, .needsSignIn)
        XCTAssertEqual(codex.lastAttemptAt, Date(timeIntervalSince1970: Double(now - 10)))
        XCTAssertTrue(codex.isDeviceLocal)
        // Only the valid list survives; ChatGPT Chat maps to its company,
        // and an unknown company is skipped without voiding the list.
        let presentation = try XCTUnwrap(quota.presentation)
        XCTAssertNil(presentation.coreOrder)
        XCTAssertEqual(presentation.visibleCore, [.claude, .codex])
        XCTAssertNil(presentation.miscOrder)
        XCTAssertNil(presentation.displayMode)
        XCTAssertNil(presentation.staleAfterSeconds)
        XCTAssertEqual(quota.presentationDevice, mac)
        XCTAssertEqual(quota.annotatingDevices, [mac])

        // An oversized presentation is ignored; the record is not.
        let huge = SyncJSON.object(["core_order": .array(Array(repeating: .string(String(repeating: "c", count: 64)), count: 60)),
                                    "padding": .string(String(repeating: "p", count: 9_000))])
        let oversized = SyncViewerPayloads.quotaSnapshot([mac: [snapshot([account("codex", tag: 2, fetched: now,
                                                                                   buckets: buckets)],
                                                                          presentation: huge)]], now: now)
        XCTAssertNil(oversized.presentation)
        XCTAssertEqual(oversized.accounts.count, 1)
    }

    func testPublisherRecordRoundTripsTheAdditionsWithoutChurn() throws {
        let attempt = Date(timeIntervalSince1970: Double(now - 42))
        let identity = AccountIdentity(id: "local-claude", tool: .claude, accountId: nil, source: .oauthCLI)
        let quota = AccountQuota(accountId: "local-claude", tool: .claude, buckets: [
            .init(id: "weekly_sonnet", title: "Weekly", shortLabel: "Sonnet wk", usedPercent: 12.5, groupTitle: "Sonnet")
        ], plan: "default_claude_max_20x", queriedAt: Date(timeIntervalSince1970: Double(now - 60)))
        let local = DeviceSyncLocalQuota(identity: identity, snapshot: quota, planLabel: "Claude Ultra 20x",
                                         state: .refreshFailed, lastAttemptAt: attempt)
        let entry = try XCTUnwrap(SyncQuota.entry(local, scalar: Data(repeating: 9, count: 32), device: mac, now: now))
        XCTAssertTrue(entry.extras.deviceLocal, "no provider id or email: the hash is per device")
        let presentation = SyncQuotaPresentation(coreOrder: [.claude, .chatgptChat, .gemini], visibleCore: [.claude],
                                                 miscOrder: [.zai, .codex], visibleMisc: [], displayMode: .used,
                                                 staleAfterSeconds: 900)
        XCTAssertEqual(presentation.coreOrder, [.claude, .codex, .gemini])
        XCTAssertEqual(presentation.miscOrder, [.zai])
        let record = SyncQuota.Record(publishedAt: now, entries: [entry], presentation: presentation)
        let wire = try XCTUnwrap(record.fittedWire())
        // The publisher reads its own record back equal, so an unchanged
        // account and arrangement do not republish.
        let decoded = try XCTUnwrap(SyncQuota.Record(wire, now: now))
        XCTAssertEqual(decoded.entries, record.entries)
        XCTAssertEqual(decoded.presentation, presentation)

        let viewed = SyncViewerPayloads.quotaSnapshot([mac: [wire]], now: now)
        let account = try XCTUnwrap(viewed.accounts.first)
        XCTAssertEqual(account.planLabel, "Claude Ultra 20x")
        XCTAssertEqual(account.displayPlan, "Claude Ultra 20x")
        XCTAssertEqual(account.state, .refreshFailed)
        XCTAssertEqual(account.lastAttemptAt, attempt)
        XCTAssertTrue(account.isDeviceLocal)
        XCTAssertEqual(viewed.presentation, presentation)

        // The documented shape alone stays readable by an older decoder.
        let minimal = record.wire.setting("presentation", nil).setting("accounts", .array(
            (record.wire["accounts"]?.items ?? []).map { $0.without(["plan_label", "state", "last_attempt_at", "device_local"]) }
        ))
        XCTAssertNil(minimal["presentation"])
        XCTAssertNil(minimal["accounts"]?.items?.first?["plan_label"])
        XCTAssertEqual(SyncViewerPayloads.quota([mac: [minimal]], now: now).first?.buckets.map(\.id), ["weekly_sonnet"])
    }

    func testNewerQuotaMarkerDoesNotOutrankAnotherMacsFullPresentation() {
        let reading = bucket("weekly", "Weekly", short: "wk")
        let older = snapshot([account("codex", tag: 1, fetched: now - 60, buckets: [reading])],
                             presentation: .object([
                                "core_order": .array([.string("claude"), .string("codex")]),
                                "visible_core": .array([.string("codex")]),
                                "display_mode": .string("used")
                             ]), published: now - 30)
        let marker = SyncQuota.Record(publishedAt: now, entries: []).wire
        let newer = marker.setting("accounts", .array([account("codex", tag: 1, fetched: now, buckets: [reading])]))
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [newer]], now: now)
        XCTAssertEqual(quota.accounts.first?.device, server)
        XCTAssertTrue(quota.annotatingDevices.contains(server))
        XCTAssertEqual(quota.presentationDevice, mac)
        XCTAssertEqual(quota.presentation?.coreOrder, [.claude, .codex])
        XCTAssertEqual(quota.presentation?.visibleCore, [.codex])
        XCTAssertEqual(quota.presentation?.displayMode, .used)
    }

    func testExplicitEmptyVisibilityWinsAndHidesOnlyItsSection() {
        let reading = bucket("weekly", "Weekly", short: "wk")
        let older = snapshot([account("codex", tag: 1, fetched: now - 60, buckets: [reading])],
                             presentation: .object(["display_mode": .string("used")]), published: now - 60)
        let fresh = [
            account("codex", tag: 1, fetched: now, buckets: [reading]),
            account("zai", tag: 2, fetched: now, buckets: [reading])
        ]
        let cases: [(String, ToolType, ToolType)] = [
            ("visible_core", .codex, .zai), ("visible_misc", .zai, .codex)
        ]
        for (field, hidden, shown) in cases {
            let presentation = SyncJSON.object([SyncJSONKey(field): .array([])])
            let newer = snapshot(fresh, presentation: presentation)
            let quota = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [newer]], now: now)
            XCTAssertEqual(quota.presentationDevice, server, field)
            XCTAssertEqual(quota.presentation?.wire, presentation, field)
            let layout = SyncQuotaLayout.make(quota, now: Date(timeIntervalSince1970: Double(now)))
            XCTAssertEqual(layout.notVisibleOnMac.flatMap(\.members).map { $0.account.tool }, [hidden], field)
            XCTAssertEqual((layout.primary + layout.misc).flatMap(\.members).map { $0.account.tool }, [shown], field)
        }
        let noChoices = SyncJSON.object(["core_order": .array([]), "hidden_providers": .array([])])
        XCTAssertNil(SyncQuotaPresentation(wire: noChoices))
        XCTAssertNil(SyncQuotaPresentation(wire: .object([:])))
    }

    func testThePresentationOfTheMostRecentlyPublishedSnapshotWins() {
        let buckets = [bucket("five_hour", "5 Hours", short: "5h")]
        let older = snapshot([account("codex", tag: 1, fetched: now - 600, buckets: buckets)],
                             presentation: .object(["core_order": .array([.string("gemini")])]), published: now)
        let newer = snapshot([account("claude", tag: 2, fetched: now - 5, buckets: buckets)],
                             presentation: .object(["core_order": .array([.string("claude")])]), published: now - 300)
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [newer]], now: now)
        XCTAssertEqual(quota.presentation?.coreOrder, [.gemini])
        XCTAssertEqual(quota.presentationDevice, mac)
        // Account time is independent of presentation rank.
        let ahead = snapshot([account("claude", tag: 2, fetched: now + 200, buckets: buckets)],
                             presentation: .object(["core_order": .array([.string("devin")])]), published: now + 1)
        let guarded = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [ahead]], now: now)
        XCTAssertEqual(guarded.presentation?.coreOrder, [.devin])
        XCTAssertEqual(guarded.accounts.first { $0.tool == .claude }?.fetchedAt,
                       Date(timeIntervalSince1970: TimeInterval(now + 200)))
    }

    func testSharedPoolsRankByObservationThenPublicationThenDevice() throws {
        func record(fetched: Int64, published: Int64) throws -> SyncJSON {
            let reading = account("codex", tag: 1, fetched: fetched,
                                  buckets: [bucket("weekly", "Weekly", short: "wk")])
            let tag = try XCTUnwrap(reading["account"]?.text)
            let pool = try XCTUnwrap(SyncQuotaSharedPool(name: nil,
                                                        row: .init(tool: .codex, account: tag, bucket: "weekly"),
                                                        members: []))
            return snapshot([reading], presentation: .object(["display_mode": .string("used")]), published: published)
                .setting("shared_pool", pool.wire)
        }
        let older = try record(fetched: now - 100, published: now)
        let fresher = try record(fetched: now - 10, published: now - 20)
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [fresher]], now: now)
        XCTAssertEqual(quota.presentationDevice, mac)
        XCTAssertEqual(quota.sharedPools.compactMap(\.publisher), [server, mac])
        let sameObservation = try record(fetched: now - 10, published: now - 30)
        XCTAssertEqual(SyncViewerPayloads.quotaSnapshot([mac: [sameObservation], server: [fresher]], now: now)
            .sharedPools.compactMap(\.publisher), [server, mac])
        XCTAssertEqual(SyncViewerPayloads.quotaSnapshot([mac: [fresher], server: [fresher]], now: now)
            .sharedPools.compactMap(\.publisher), [mac, server])
    }

    func testOlderMacsChatSnapshotCannotReenterThePhoneQuotaLayout() {
        let ids = ["image_gen", "deep_research", "gpt6_pro_weekly", "sol_pro_daily", "pro_daily", "pro_weekly"]
        let oldMac = snapshot([account("chatgptChat", tag: 1, fetched: now, buckets: ids.map { bucket($0, $0, short: $0) }),
                               account("codex", tag: 2, fetched: now - 100, buckets: [bucket("weekly", "Weekly", short: "wk")])],
                              presentation: .object(["core_order": .array([.string("gemini")])]))
        let other = snapshot([account("codex", tag: 2, fetched: now - 5, buckets: [bucket("weekly", "Weekly", short: "wk")])],
                             presentation: .object(["core_order": .array([.string("codex")])]), published: now + 1)
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [oldMac], server: [other]], now: now)
        XCTAssertEqual(quota.accounts.map(\.tool), [.codex])
        XCTAssertEqual(quota.accounts.first?.buckets.map(\.id), ["weekly"])
        XCTAssertEqual(quota.presentationDevice, server)
        let layout = SyncQuotaLayout.make(quota, now: Date(timeIntervalSince1970: Double(now)))
        XCTAssertEqual(layout.primary.flatMap(\.members).map { $0.account.tool }, [.codex])
    }

    // MARK: B2 — the layout a phone draws

    private func view(_ tool: ToolType, tag: UInt8, device: String? = nil, fetched: Int64? = nil, plan: String? = nil,
                      planLabel: String? = nil, state: SyncQuotaAccountState? = nil, deviceLocal: Bool = false,
                      buckets: [SyncViewQuotaBucket]) -> SyncViewQuotaAccount {
        SyncViewQuotaAccount(tool: tool, account: SyncCrypto.b64(Data(repeating: tag, count: 32)), plan: plan,
                             fetchedAt: Date(timeIntervalSince1970: Double(fetched ?? now - 60)), buckets: buckets,
                             device: device ?? mac, planLabel: planLabel, state: state, isDeviceLocal: deviceLocal)
    }

    private func row(_ id: String, _ title: String, short: String, group: String? = nil, used: Double? = 20,
                     reset: Int64? = nil) -> SyncViewQuotaBucket {
        SyncViewQuotaBucket(id: id, title: title, shortLabel: short, groupTitle: group, usedPercent: used,
                            resetAt: reset.map { Date(timeIntervalSince1970: Double($0)) })
    }

    private var claudeBuckets: [SyncViewQuotaBucket] {
        [row("weekly_sonnet", "Weekly", short: "Sonnet wk", group: "Sonnet"),
         row("five_hour", "5 Hours", short: "5h"),
         row("weekly_design", "Weekly", short: "Design wk", group: "Designs"),
         row("weekly", "Weekly", short: "All models"),
         row("duet_daily", "Daily", short: "Duet Daily", group: "Duet"),
         row("duet_weekly", "Weekly", short: "Duet Weekly", group: "Duet")]
    }

    func testLayoutMatchesTheMacsOrderGroupsAndTitles() throws {
        let clock = Date(timeIntervalSince1970: Double(now))
        let accounts = [
            view(.claude, tag: 1, planLabel: "Claude Ultra 20x", buckets: claudeBuckets),
            view(.chatgptChat, tag: 2, plan: "pro", buckets: [row("image_daily", "Daily", short: "Img", group: "Image Generation")]),
            view(.codex, tag: 3, plan: "pro", state: .needsSignIn, buckets: [
                row("five_hour", "5 Hours", short: "5h"), row("weekly", "Weekly", short: "wk"),
                row("gpt_5_3_codex_spark_five_hour", "5 Hours", short: "Spark 5h", group: "GPT-5.3 Codex Spark")
            ]),
            view(.antigravity, tag: 4, buckets: [row("gemini_weekly", "Weekly", short: "wk", group: "Gemini Models")]),
            view(.gemini, tag: 5, fetched: now - 7_200, buckets: [row("weekly", "Weekly", short: "wk")]),
            view(.cursor, tag: 6, buckets: [row("grok_bot_weekly", "Weekly", short: "Bot wk", group: "Grok Bot"),
                                            row("models", "Monthly", short: "Models")]),
            view(.devin, tag: 7, buckets: [row("daily", "Daily", short: "Day")]),
            // A misc provider read months ago, published by two Macs under
            // two per-device tags, both reporting the same reset.
            view(.zai, tag: 8, device: mac, fetched: now - 120 * 86_400, plan: "Pro", deviceLocal: true,
                 buckets: [row("five_hour", "5 Hours", short: "5h", reset: now - 99 * 86_400)]),
            view(.zai, tag: 9, device: server, fetched: now - 100 * 86_400, plan: "Pro", deviceLocal: true,
                 buckets: [row("five_hour", "5 Hours", short: "5h", reset: now - 99 * 86_400)]),
            view(.kimi, tag: 10, buckets: [row("weekly", "Weekly", short: "wk")]),
            view(.noQuotaHarness, tag: 11, buckets: [row("x", "X", short: "X")])
        ]
        let presentation = SyncQuotaPresentation(
            coreOrder: [.claude, .codex, .gemini, .grok], visibleCore: [.claude, .codex, .gemini, .grok],
            miscOrder: [.kimi, .zai], visibleMisc: [.kimi, .zai], displayMode: .used, staleAfterSeconds: 600)
        let layout = SyncQuotaLayout.make(accounts: accounts, presentation: presentation, presentationDevice: mac,
                                          now: clock)

        XCTAssertEqual(layout.primary.map(\.name), ["Anthropic", "OpenAI", "Google AI", "SpaceXSI"])
        XCTAssertEqual(layout.displayMode, .used)

        let claude = try XCTUnwrap(layout.primary.first?.members.first)
        XCTAssertEqual(claude.subProvider, "Claude")
        XCTAssertEqual(claude.plan, "Claude Ultra 20x")
        XCTAssertEqual(claude.headline.map(\.bucket.id), ["five_hour", "weekly"])
        XCTAssertEqual(claude.groups.map(\.title), ["Sonnet", "Designs", "Duet"])
        XCTAssertEqual(claude.groups.last?.rows.map(\.bucket.id), ["duet_daily", "duet_weekly"])
        let weekly = QuotaGroupLabelLocalizer.display("Weekly")
        let sonnet = try XCTUnwrap(claude.rows.first { $0.bucket.id == "weekly_sonnet" })
        XCTAssertEqual(sonnet.composedTitle, "Claude · Sonnet · \(weekly)")
        XCTAssertEqual(sonnet.shortTitle, "Claude Sonnet wk")
        XCTAssertEqual(sonnet.id, "claude/\(SyncCrypto.b64(Data(repeating: 1, count: 32)))/weekly_sonnet")
        XCTAssertEqual(claude.headline.last?.composedTitle, "Claude · \(weekly)")
        XCTAssertEqual(claude.rows.first { $0.bucket.id == "duet_daily" }?.composedTitle,
                       "Claude · Duet · \(QuotaGroupLabelLocalizer.display("Daily"))")
        XCTAssertEqual(sonnet.displayPercent(.remaining), 80)

        let openAI = layout.primary[1].members
        XCTAssertEqual(openAI.map(\.account.tool), [.codex])
        XCTAssertEqual(openAI.map(\.subProvider), ["ChatGPT"])
        XCTAssertEqual(openAI.map(\.sourceLabel), [nil])
        XCTAssertEqual(layout.primary[1].plan, "ChatGPT Pro 200")
        XCTAssertEqual(openAI.map(\.plan), [nil])
        XCTAssertNil(layout.primary.first?.plan, "only the OpenAI card promotes a badge")
        XCTAssertEqual(openAI.first?.freshness, .needsSignIn)
        let spark = try XCTUnwrap(openAI.first?.groups.first?.rows.first)
        XCTAssertEqual(spark.composedTitle, "ChatGPT · GPT-5.3 Codex Spark · \(QuotaGroupLabelLocalizer.display("5 Hours"))")

        let google = layout.primary[2].members
        XCTAssertEqual(google.map(\.account.tool), [.gemini, .antigravity])
        XCTAssertEqual(google.first?.freshness, .stale, "two hours old against a ten-minute bound")
        XCTAssertEqual(google.last?.freshness, .current)

        // Cursor's Grok Bot pool is its own row, its group title suppressed.
        let spaceX = layout.primary[3].members
        XCTAssertEqual(spaceX.map(\.subProvider), ["Grok Build", "Grok Bot"])
        XCTAssertEqual(spaceX.last?.groups, [])
        XCTAssertEqual(spaceX.last?.headline.first?.composedTitle, "Grok Bot · \(weekly)")

        XCTAssertEqual(layout.misc.map(\.representative), [.kimi])
        XCTAssertEqual(layout.notVisibleOnMac.map(\.name), ["Cognition"])
        let stale = try XCTUnwrap(layout.notUpdatedRecently.first?.members)
        XCTAssertEqual(stale.count, 1, "the second Mac's copy folds into the newest")
        XCTAssertEqual(stale.first?.account.device, server)
        XCTAssertEqual(stale.first?.collapsedCopies, 1)
        let everything = SyncQuotaLayout.Section.allCases.flatMap { layout.companies(in: $0) }.flatMap(\.members)
        XCTAssertFalse(everything.contains { $0.account.tool == .noQuotaHarness })
    }

    func testLayoutDefaultsWithoutAPresentationAndKeepsDistinctAccounts() {
        let clock = Date(timeIntervalSince1970: Double(now))
        let accounts = [
            view(.claude, tag: 1, buckets: [row("five_hour", "5 Hours", short: "5h")]),
            view(.codex, tag: 2, buckets: [row("five_hour", "5 Hours", short: "5h")]),
            view(.minimax, tag: 3, buckets: [row("five_hour", "5 Hours", short: "5h")]),
            // Two accounts one Mac holds stay two, even with one shape.
            view(.gemini, tag: 4, device: mac, plan: "Pro", buckets: [row("weekly", "Weekly", short: "wk")]),
            view(.gemini, tag: 5, device: mac, plan: "Pro", buckets: [row("weekly", "Weekly", short: "wk")]),
            // A flagging writer's unflagged account has a portable identity.
            view(.antigravity, tag: 6, device: mac, plan: "Pro", buckets: [row("weekly", "Weekly", short: "wk")]),
            view(.antigravity, tag: 7, device: server, plan: "Pro", buckets: [row("weekly", "Weekly", short: "wk")])
        ]
        let layout = SyncQuotaLayout.make(accounts: accounts, presentation: nil, now: clock)
        XCTAssertEqual(layout.primary.map(\.representative), [.codex, .claude, .gemini])
        XCTAssertEqual(layout.primary.last?.members.count, 4)
        XCTAssertEqual(layout.misc.map(\.representative), [.minimax])
        XCTAssertEqual(layout.displayMode, .remaining)
        XCTAssertNil(layout.primary.first?.members.first?.sourceLabel, "one OpenAI source needs no label")

        // Unflagged same-shaped accounts from two devices stay two.
        let legacy = SyncQuotaLayout.make(accounts: Array(accounts.suffix(2)), presentation: nil, now: clock)
        XCTAssertEqual(legacy.primary.first?.members.count, 2)
    }

    // MARK: C — starting from disk

    func testRestoreFromDiskHonoursTheSwitchAndAnEmptyStore() async throws {
        let root = try temporaryRoot()
        let directory = root.appendingPathComponent("phone", isDirectory: true)
        let off = DeviceSyncEngine(store: SyncStore(directory: directory),
                                   vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), disabled: { true })
        let disabled = try await off.restoreFromDisk()
        XCTAssertEqual(disabled, .notConfigured)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "a disabled engine opens nothing")

        let fresh = DeviceSyncEngine(store: SyncStore(directory: directory),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend))
        let state = try await fresh.restoreFromDisk()
        XCTAssertEqual(state, .notConfigured)
        let devices = await fresh.devices()
        XCTAssertEqual(devices, [])
        await fresh.stop()
    }

    /// C and D end to end: a viewer reads day totals and a presentation,
    /// renames itself, then comes back up from disk with the Relay gone.
    func testViewerRestoresFromDiskWithTheRelayDownAndRenamesThroughLoopbackRelay() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                     allowLoopback: true, attempts: 1)
        let phoneVault = DeviceSyncTestVault()
        let phoneDirectory = root.appendingPathComponent("phone", isDirectory: true)
        func phoneEngine(disabled: Bool = false) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(directory: phoneDirectory),
                             vault: SyncIdentityStore(backend: phoneVault.backend),
                             allowLoopback: true, attempts: 1, disabled: { disabled })
        }
        let phone = phoneEngine()
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        try await first.ensureCollections(["quota", "session", "transcript", "request"])
        let code = try await first.announcePairing()
        let check = try await phone.join(code: code, name: "Phone", role: .viewer)
        let phoneID = try await first.approvePairing(code: code, matchingCheck: check)
        try await phone.completeJoin()

        let hour = SyncJSON.object([
            "schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2026-12-08T03/0"),
            "harness": .string("codex"), "hour": .string("2026-12-08T03:00:00Z"), "parser": .int(1), "via": .null,
            "events": .array([.object(["id": .null, "t": .int(1_796_698_800), "m": .string("example"),
                "s": .string("example-session"), "in": .int(40), "out": .int(0), "cr": .int(0), "cw": .int(0),
                "cw1h": .int(0)])])])
        let day = cost("codex", "2026-12-08", tokens: 40, micros: 12_000)
        try await first.submit(collection: "usage", changes: [
            .init(identifier: "-/codex/2026-12-08T03/0", payload: hour),
            .init(identifier: "cost/codex/2026-12-08", payload: day)
        ])
        let identity = AccountIdentity(id: "local", tool: .claude, accountId: "stable-example", source: .oauthCLI)
        let reading = AccountQuota(accountId: "local", tool: .claude, buckets: [
            .init(id: "weekly_sonnet", title: "Weekly", shortLabel: "Sonnet wk", usedPercent: 30, groupTitle: "Sonnet")
        ], plan: "Ultra 20x", queriedAt: Date(timeIntervalSince1970: Double(now - 20)))
        try await DeviceSyncQuotaService(engine: first).publish(
            local: [.init(identity: identity, snapshot: reading, planLabel: "Claude Ultra 20x", state: .ok)],
            enabled: true, presentation: SyncQuotaPresentation(coreOrder: [.claude, .codex], displayMode: .used),
            now: Date(timeIntervalSince1970: Double(now)))
        try await phone.pull()

        let viewer = SyncViewer(engine: phone, wallSeconds: { [now] in now })
        let days = try await viewer.usageDays()
        XCTAssertEqual(days.map(\.id), ["codex/2026-12-08"])
        XCTAssertEqual(days.first?.tokensByDevice.values.first, 40)
        let quota = try await viewer.quotaSnapshot()
        XCTAssertEqual(quota.accounts.first?.planLabel, "Claude Ultra 20x")
        XCTAssertEqual(quota.presentation?.displayMode, .used)
        let layout = SyncQuotaLayout.make(quota, now: Date(timeIntervalSince1970: Double(now)))
        XCTAssertEqual(layout.primary.first?.members.first?.rows.first?.groupTitle, "Sonnet")

        // D: a viewer's heartbeat names it in the Mac's list, and a second
        // heartbeat with a new name replaces the first.
        try await viewer.announce(name: "Phone", appVersion: "1")
        try await first.pull()
        let named = await first.devices().first { $0.id == phoneID }?.name
        XCTAssertEqual(named, "Phone")
        try await viewer.announce(name: "Kitchen Phone", appVersion: "1")
        try await first.pull()
        let renamed = await first.devices().first { $0.id == phoneID }?.name
        XCTAssertEqual(renamed, "Kitchen Phone")

        // C: the next launch, with the Relay unreachable.
        await phone.stop()
        await first.stop()
        relay.kill()
        let off = phoneEngine(disabled: true)
        let switchedOff = try await off.restoreFromDisk()
        XCTAssertEqual(switchedOff, .notConfigured)
        let offDevices = await off.devices()
        XCTAssertEqual(offDevices, [], "the switch wins before anything is read")

        phoneVault.setLocked(true)
        let locked = phoneEngine()
        do {
            _ = try await locked.restoreFromDisk()
            XCTFail("a locked vault restored")
        } catch let error as SyncProtocolError {
            XCTAssertEqual(error.code, "keys_unavailable")
        }
        let lockedDevices = await locked.devices()
        XCTAssertEqual(lockedDevices, [], "nothing is read before the identity")
        await locked.stop()
        phoneVault.setLocked(false)

        let relaunched = phoneEngine()
        let offline = try await relaunched.restoreFromDisk()
        XCTAssertNotEqual(offline, .notConfigured)
        let listed = await relaunched.devices()
        XCTAssertTrue(listed.contains { !$0.isLocal })
        let stored = SyncViewer(engine: relaunched, wallSeconds: { [now] in now })
        let storedDays = try await stored.usageDays()
        XCTAssertEqual(storedDays, days)
        let storedQuota = try await stored.quotaSnapshot()
        XCTAssertEqual(storedQuota, quota)
        await relaunched.stop()
    }

    // MARK: Display folding

    func testSnapshotDedupRetainsBothReadersAndPreventsSameDeviceFold() {
        let weekly = [bucket("weekly", "Weekly", short: "wk")]
        let older = account("gemini", tag: 1, fetched: now - 90, plan: "Pro", buckets: weekly)
        let local = account("gemini", tag: 2, fetched: now - 50, plan: "Pro", buckets: weekly,
                            extra: ["device_local": .bool(true)])
        let newer = account("gemini", tag: 1, fetched: now - 20, plan: "Pro", buckets: weekly)
        let quota = SyncViewerPayloads.quotaSnapshot([
            mac: [snapshot([older, local], presentation: .object([:]))],
            server: [snapshot([newer], presentation: .object([:]))],
        ], now: now)
        let portableID = "gemini/" + hash(1)
        XCTAssertEqual(quota.accounts.first { $0.id == portableID }?.device, server)
        XCTAssertEqual(quota.readingDevicesByAccountID[portableID], [mac, server])
        XCTAssertEqual(SyncQuotaLayout.folded(quota).count, 2)
        XCTAssertEqual(SyncQuotaLayout.make(quota, now: Date(timeIntervalSince1970: Double(now))).primary.first?.members.count, 2)
    }

    func testTwoOlderMacsWithDifferentSamePlanAccountsStayTwo() {
        let weekly = [row("weekly", "Weekly", short: "wk", reset: now + 3_600)]
        // Writers too old to flag: neither account says device_local.
        let accounts = [view(.gemini, tag: 1, device: mac, plan: "Pro", buckets: weekly),
                        view(.gemini, tag: 2, device: server, fetched: now - 30, plan: "Pro", buckets: weekly)]
        XCTAssertEqual(SyncQuotaLayout.collapsed(accounts).map(\.copies), [0, 0])
        let layout = SyncQuotaLayout.make(accounts: accounts, presentation: nil, now: Date(timeIntervalSince1970: Double(now)))
        XCTAssertEqual(layout.primary.first?.members.count, 2)
    }

    func testOneDeviceWithTwoLookAlikesAndAnotherWithOneFoldsNothing() {
        let weekly = [row("weekly", "Weekly", short: "wk", reset: now + 3_600)]
        let accounts = [
            view(.zai, tag: 1, device: mac, fetched: now - 50, plan: "Pro", deviceLocal: true, buckets: weekly),
            view(.zai, tag: 2, device: mac, fetched: now - 20, plan: "Pro", deviceLocal: true, buckets: weekly),
            view(.zai, tag: 3, device: server, fetched: now - 10, plan: "Pro", deviceLocal: true, buckets: weekly)
        ]
        let folded = SyncQuotaLayout.collapsed(accounts)
        XCTAssertEqual(folded.map(\.account.id), accounts.map(\.id), "which of the two the server's copy is cannot be known")
        XCTAssertEqual(folded.map(\.copies), [0, 0, 0])
    }

    func testDeviceLocalLookAlikesFoldOnlyWhenTheirResetsAgree() {
        func pair(server serverReset: Int64?, flagged: Bool = true) -> [SyncViewQuotaAccount] {
            [view(.zai, tag: 1, device: mac, fetched: now - 50, plan: "Pro", deviceLocal: flagged,
                  buckets: [row("five_hour", "5 Hours", short: "5h", reset: now + 3_600), row("weekly", "Weekly", short: "wk")]),
             view(.zai, tag: 2, device: server, fetched: now - 10, plan: "Pro", deviceLocal: flagged,
                  buckets: [row("five_hour", "5 Hours", short: "5h", reset: serverReset), row("weekly", "Weekly", short: "wk")])]
        }
        XCTAssertEqual(SyncQuotaLayout.collapsed(pair(server: now + 3_600 + 7_200)).count, 2, "two hours apart")
        XCTAssertEqual(SyncQuotaLayout.collapsed(pair(server: nil)).count, 2, "one reset is not corroborated")
        XCTAssertEqual(SyncQuotaLayout.collapsed(pair(server: now + 3_600, flagged: false)).count, 2, "unflagged")
        let same = SyncQuotaLayout.collapsed(pair(server: now + 3_600 + 30))
        XCTAssertEqual(same.count, 1, "one subscription read by two Macs")
        XCTAssertEqual(same.first?.account.device, server)
        XCTAssertEqual(same.first?.copies, 1)
    }

    func testDeviceLocalLookAlikesWithNoResetTimesStayTwo() {
        // Two independent accounts on one plan, neither reporting a reset:
        // nothing corroborates that they are one subscription.
        let buckets = [row("five_hour", "5 Hours", short: "5h"), row("weekly", "Weekly", short: "wk")]
        let accounts = [view(.zai, tag: 1, device: mac, fetched: now - 50, plan: "Pro", deviceLocal: true, buckets: buckets),
                        view(.zai, tag: 2, device: server, fetched: now - 10, plan: "Pro", deviceLocal: true, buckets: buckets)]
        let folded = SyncQuotaLayout.collapsed(accounts)
        XCTAssertEqual(folded.map(\.account.id), accounts.map(\.id))
        XCTAssertEqual(folded.map(\.copies), [0, 0])
    }

    // MARK: Review — plan_label carries no path

    func testPlanLabelCarriesNoPathOrSecondLine() throws {
        for label in ["/Users/example/PrivateProject", "~/work", "~work", "C:\\Users\\example", "Pro\nMax", "Pro\u{2028}Max"] {
            XCTAssertNil(SyncQuotaAccountExtras(planLabel: label).planLabel, label)
        }
        XCTAssertEqual(SyncQuotaAccountExtras(planLabel: "Claude Ultra 20x").planLabel, "Claude Ultra 20x")

        let identity = AccountIdentity(id: "local-codex", tool: .codex, accountId: "example-account", source: .oauthCLI)
        let quota = AccountQuota(accountId: "local-codex", tool: .codex, buckets: [
            .init(id: "five_hour", title: "5 Hours", shortLabel: "5h", usedPercent: 10)
        ], plan: "pro", queriedAt: Date(timeIntervalSince1970: Double(now - 60)))
        for label in ["/Users/example/PrivateProject", "~/work"] {
            let local = DeviceSyncLocalQuota(identity: identity, snapshot: quota, planLabel: label, state: .ok)
            let entry = try XCTUnwrap(SyncQuota.entry(local, scalar: Data(repeating: 9, count: 32), device: mac, now: now))
            XCTAssertNil(entry.extras.planLabel, label)
            let wire = try XCTUnwrap(SyncQuota.Record(publishedAt: now, entries: [entry]).fittedWire())
            XCTAssertNil(wire["accounts"]?.items?.first?["plan_label"], label)
            let viewed = try XCTUnwrap(SyncViewerPayloads.quotaSnapshot([mac: [wire]], now: now).accounts.first)
            XCTAssertNil(viewed.planLabel)
            XCTAssertEqual(viewed.displayPlan, "ChatGPT Pro 200", "the viewer formats the plan instead")
        }
        // A reader drops one an older writer published.
        let record = snapshot([account("codex", tag: 2, fetched: now - 30, plan: "pro",
                                       buckets: [bucket("five_hour", "5 Hours", short: "5h")],
                                       extra: ["plan_label": .string("~/work")])])
        XCTAssertNil(SyncViewerPayloads.quotaSnapshot([mac: [record]], now: now).accounts.first?.planLabel)
    }

    // MARK: Review — paged reads are one version

    func testPagedReadsRescanWhenTheCollectionChangesUnderThem() async throws {
        var scans = 0
        func scan() async throws -> Int? { scans += 1; return scans }

        var marks = [1, 1]
        let stable = try await SyncViewer.consistent(mark: { () async throws -> Int? in marks.removeFirst() }, scan: scan)
        XCTAssertEqual(stable, 1)
        XCTAssertEqual(scans, 1)

        scans = 0
        marks = [1, 2, 2, 2]
        let changedOnce = try await SyncViewer.consistent(mark: { () async throws -> Int? in marks.removeFirst() }, scan: scan)
        XCTAssertEqual(changedOnce, 2, "the second, unchanged scan is returned")

        scans = 0
        var counter = 0
        let restless = try await SyncViewer.consistent(mark: { () async throws -> Int? in counter += 1; return counter },
                                                       scan: scan)
        XCTAssertEqual(restless, 3, "at most two rescans, then the last scan")
        XCTAssertEqual(scans, 3)

        scans = 0
        var calls = 0
        let switchedOff = try await SyncViewer.consistent(mark: { () async throws -> Int? in
            calls += 1
            return calls == 1 ? 1 : nil
        }, scan: scan)
        XCTAssertNil(switchedOff)
    }

    func testRequestAnswerIsFoundPastAPageOfLookAlikes() async throws {
        let root = try temporaryRoot()
        let store = SyncStore(directory: root.appendingPathComponent("phone", isDirectory: true))
        let nonce = "0a0b0c0d-0000-4000-8000-000000000001"
        let recipient = "33333333-3333-4333-8333-333333333333"
        func response(_ id: String, mentioning: String? = nil) -> SyncJSON {
            SyncJSON.object(["schema": .int(1), "kind": .string("transcript_response"), "nonce": .string(id),
                             "recipient": .string(recipient), "expires": .int(now + 300),
                             "status": .string("sharing_disabled")]).setting("note", mentioning.map(SyncJSON.string))
        }
        // Forty answers to other requests that merely contain the nonce's
        // bytes sort before the real one.
        try await insertVisible(store, owner: mac, payloads: try (0..<40).map {
            try response("other-\($0)", mentioning: nonce).encoded()
        }, collection: SyncCollection.request, bucket: 0)
        try await insertVisible(store, owner: mac, payloads: [try response(nonce).encoded()],
                               collection: SyncCollection.request, bucket: 200)
        func fetch(_ needle: String) -> (SyncStore.VisibleCursor?, Int) async throws -> SyncStore.VisiblePage? {
            { after, limit in
                XCTAssertLessThanOrEqual(limit, 16, "each page stays bounded")
                return try await store.visiblePage(owner: self.mac, collection: SyncCollection.request,
                                                   kinds: ["transcript_response"],
                                                   maximumPayloadBytes: SyncCollection.requestPayloadLimit,
                                                   after: after, limit: limit, containing: Data(needle.utf8))
            }
        }
        let found = try await SyncViewer.findAnswer(nonce: nonce, recipient: recipient, now: now, fetch: fetch(nonce))
        XCTAssertEqual(found, .some(.sharingDisabled))
        let missing = try await SyncViewer.findAnswer(nonce: "absent", recipient: recipient, now: now, fetch: fetch("absent"))
        XCTAssertEqual(missing, .some(nil))
        let off = try await SyncViewer.findAnswer(nonce: nonce, recipient: recipient, now: now, fetch: { _, _ in nil })
        XCTAssertNil(off)
    }

    // MARK: Quota wire fitting

    func testFittedWireShedsSharesAndPreservesAdditionsOrDeletes() throws {
        let identity = AccountIdentity(id: "local-claude", tool: .claude, accountId: nil, source: .oauthCLI)
        let quota = AccountQuota(accountId: "local-claude", tool: .claude, buckets: [
            .init(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: 40,
                  shares: [.init(label: "Claude Code", usedPercent: 25), .init(label: "Chats", usedPercent: 15)])
        ], plan: "max", queriedAt: Date(timeIntervalSince1970: Double(now - 60)))
        let local = DeviceSyncLocalQuota(identity: identity, snapshot: quota, planLabel: "Claude Max", state: .ok,
                                         lastAttemptAt: Date(timeIntervalSince1970: Double(now - 30)))
        let entry = try XCTUnwrap(SyncQuota.entry(local, scalar: Data(repeating: 9, count: 32), device: mac, now: now))
        XCTAssertNotNil(entry.buckets.first?.shares)
        let pool = try XCTUnwrap(SyncQuotaSharedPool(name: SyncQuotaSharedPool.xSubscriptionName,
                                                     row: .init(tool: .claude, account: entry.accountHash, bucket: "weekly"),
                                                     members: []))
        let record = SyncQuota.Record(publishedAt: now, entries: [entry],
                                      presentation: SyncQuotaPresentation(displayMode: .used), sharedPool: pool)
        let full = try record.wire.encoded().count
        let whole = try XCTUnwrap(record.fittedWire(limit: full))
        XCTAssertNotNil(whole["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])

        let bare = try XCTUnwrap(record.fittedWire(limit: full - 1))
        XCTAssertNil(bare["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
        XCTAssertEqual(bare["accounts"]?.items?.first?["plan_label"], .string("Claude Max"))
        XCTAssertEqual(bare["accounts"]?.items?.first?["device_local"], .bool(true))
        XCTAssertEqual(bare["presentation"]?["display_mode"], .string("used"))
        XCTAssertNotNil(bare["shared_pool"])
        XCTAssertNil(try record.fittedWire(limit: bare.encoded().count - 1))

        // Any presentation key marks a writer, independently of usable choices.
        let buckets = [bucket("five_hour", "5 Hours", short: "5h")]
        for value in [SyncJSON.null, .string("presentation"), .array([])] {
            let other = snapshot([account("codex", tag: 2, fetched: now - 30, buckets: buckets)], presentation: value)
            let quota = SyncViewerPayloads.quotaSnapshot([mac: [other]], now: now)
            XCTAssertEqual(quota.annotatingDevices, [mac], "\(value)")
            XCTAssertNil(quota.presentation, "\(value)")
        }
    }

    // MARK: Review — defaults, hidden providers, the OpenAI badge

    func testViewerDefaultsMatchTheMacsAndHiddenProvidersStayOffTheMac() throws {
        XCTAssertEqual(SyncQuotaPresentation().resolvedStaleAfterSeconds, 1_200)
        XCTAssertEqual(SyncQuotaPresentation.defaultStaleAfterSeconds, AppSettings.default.quotaStaleAfterSeconds)

        var settings = AppSettings.default
        XCTAssertEqual(settings.deviceSyncQuotaPresentation(registry: .empty).hiddenProviders, [.chatgptChat])
        settings.chatGPTChat.enabled = true
        let presentation = settings.deviceSyncQuotaPresentation(registry: .empty)
        XCTAssertEqual(presentation.hiddenProviders, [.chatgptChat])
        let decoded = try XCTUnwrap(SyncQuotaPresentation(wire: presentation.wire))
        XCTAssertEqual(decoded.hiddenProviders, [.chatgptChat])
        // Bounded like the other lists: an oversized list is dropped alone.
        let oversized = SyncQuotaPresentation(wire: .object([
            "display_mode": .string("used"),
            "hidden_providers": .array(Array(repeating: .string("chatgptChat"), count: 65))
        ]))
        XCTAssertNil(oversized?.hiddenProviders)
        XCTAssertEqual(oversized?.displayMode, .used)

        let clock = Date(timeIntervalSince1970: Double(now))
        let accounts = [
            view(.codex, tag: 1, plan: "pro", buckets: [row("five_hour", "5 Hours", short: "5h")]),
            view(.chatgptChat, tag: 2, plan: "plus", buckets: [row("image_daily", "Daily", short: "Img")])
        ]
        let layout = SyncQuotaLayout.make(accounts: accounts, presentation: SyncQuotaPresentation(
            visibleCore: [.codex], hiddenProviders: decoded.hiddenProviders), now: clock)
        XCTAssertEqual(layout.primary.first?.members.map(\.account.tool), [.codex])
        XCTAssertTrue(layout.notVisibleOnMac.isEmpty)

        let folded = SyncQuotaLayout.folded(accounts)
        let olderMac = SyncQuotaLayout.make(foldedAccounts: folded, presentation: nil, now: clock)
        XCTAssertEqual(olderMac.primary.first?.members.map(\.account.tool), [.codex])
        XCTAssertEqual(olderMac.primary.first?.plan, "ChatGPT Pro 200")
    }

    // MARK: Review — the Mac's shared pool, drawn once

    private func grokPool(reset: Int64, unified: Bool?, used: Double = 42, plan: String? = "SuperGrok") -> AccountQuota {
        AccountQuota(accountId: "local-grok", tool: .grok, buckets: [
            .init(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: used,
                  resetAt: Date(timeIntervalSince1970: Double(reset)))
        ], plan: plan, queriedAt: Date(timeIntervalSince1970: Double(now - 60)), xSubscription: unified)
    }

    private func cursorSeat(reset: Int64, legacy: Bool = false, used: Double = 42.5) -> AccountQuota {
        var buckets: [QuotaBucket] = [.init(id: "grok_bot_weekly", title: "Weekly", shortLabel: "Bot wk", usedPercent: used,
                                            resetAt: Date(timeIntervalSince1970: Double(reset)), groupTitle: "Grok Bot")]
        if legacy { buckets.append(.init(id: "models", title: "Monthly", shortLabel: "Models", usedPercent: 5)) }
        return AccountQuota(accountId: "local-cursor", tool: .cursor, buckets: buckets, plan: "pro",
                            queriedAt: Date(timeIntervalSince1970: Double(now - 60)))
    }

    func testTheSpaceXAIDecisionFollowsTheMacsCard() {
        let reset = now + 86_400
        typealias Pool = DeviceSyncQuotaSharedPool
        func decide(grok: AccountQuota, grokFailed: Bool = false, cursor: AccountQuota?, cursorFailed: Bool = false) -> Pool? {
            Pool.spaceXAI(grok: (id: "local-grok", quota: grok, refreshFailed: grokFailed),
                          cursor: cursor.map { (id: "local-cursor", quota: $0, refreshFailed: cursorFailed, configured: true) })
        }
        // The X Subscription proper: Grok's Weekly alone, Cursor not drawn.
        XCTAssertEqual(decide(grok: grokPool(reset: reset, unified: true), cursor: cursorSeat(reset: reset + 3_600)),
                       Pool(name: "X Subscription", row: .init(accountID: "local-grok", bucket: "weekly"),
                            members: [.init(accountID: "local-cursor")]))
        // The legacy pairing: the same, with Cursor's finer percentage.
        XCTAssertEqual(decide(grok: grokPool(reset: reset, unified: false), cursor: cursorSeat(reset: reset + 10)),
                       Pool(name: "X Subscription", row: .init(accountID: "local-grok", bucket: "weekly"),
                            percentFrom: .init(accountID: "local-cursor", bucket: "grok_bot_weekly"),
                            members: [.init(accountID: "local-cursor")]))
        // Cursor's refresh failed: no pool row, but Grok already draws the
        // pool, so Cursor's Grok Bot row is not drawn.
        XCTAssertEqual(decide(grok: grokPool(reset: reset, unified: false), cursor: cursorSeat(reset: reset + 10),
                              cursorFailed: true),
                       Pool(name: nil, row: .init(accountID: "local-grok", bucket: "weekly"),
                            members: [.init(accountID: "local-cursor", bucket: "grok_bot_weekly")]))
        // Two pools that do not reset together, a legacy Cursor plan, or a
        // failing Grok: every row is its own.
        XCTAssertNil(decide(grok: grokPool(reset: reset, unified: false), cursor: cursorSeat(reset: reset + 7_200)))
        XCTAssertNil(decide(grok: grokPool(reset: reset, unified: false), cursor: cursorSeat(reset: reset, legacy: true)))
        XCTAssertNil(decide(grok: grokPool(reset: reset, unified: false), grokFailed: true, cursor: cursorSeat(reset: reset),
                            cursorFailed: true))
        XCTAssertNil(Pool.spaceXAI(grok: nil, cursor: nil))
    }

    func testAViewerDrawsTheMacsSharedPoolOnce() throws {
        let reset = now + 86_400
        let scalar = Data(repeating: 9, count: 32)
        let grokIdentity = AccountIdentity(id: "local-grok", tool: .grok, accountId: "example-grok", source: .oauthCLI)
        let cursorIdentity = AccountIdentity(id: "local-cursor", tool: .cursor, accountId: nil, source: .oauthCLI)
        let local = [
            // No badge of its own: the account the pool's percentage comes
            // from lends its badge, as the Mac's card does.
            DeviceSyncLocalQuota(identity: grokIdentity, snapshot: grokPool(reset: reset, unified: false, plan: nil)),
            DeviceSyncLocalQuota(identity: cursorIdentity, snapshot: cursorSeat(reset: reset + 10), planLabel: "Cursor Pro")
        ]
        var entries: [SyncQuota.Key: SyncQuota.Entry] = [:]
        for account in local {
            let entry = try XCTUnwrap(SyncQuota.entry(account, scalar: scalar, device: mac, now: now))
            entries[entry.key] = entry
        }
        let decision = try XCTUnwrap(DeviceSyncQuotaSharedPool.spaceXAI(
            grok: (id: "local-grok", quota: grokPool(reset: reset, unified: false), refreshFailed: false),
            cursor: (id: "local-cursor", quota: cursorSeat(reset: reset + 10), refreshFailed: false, configured: true)))
        let pool = try XCTUnwrap(SyncQuota.sharedPool(decision, local: local, entries: entries, scalar: scalar, device: mac))
        XCTAssertEqual(pool.row.tool, .grok)
        XCTAssertEqual(pool.members.map(\.tool), [.cursor])
        let record = SyncQuota.Record(publishedAt: now, entries: Array(entries.values), sharedPool: pool)
        let wire = try XCTUnwrap(record.fittedWire())
        XCTAssertEqual(SyncQuota.Record(wire, now: now)?.sharedPool, pool, "the writer reads its decision back")

        let quota = SyncViewerPayloads.quotaSnapshot([mac: [wire]], now: now)
        XCTAssertEqual(quota.sharedPools, [pool.published(by: mac)])
        let layout = SyncQuotaLayout.make(quota, now: Date(timeIntervalSince1970: Double(now)))
        let spaceX = try XCTUnwrap(layout.primary.first { $0.representative == .grok })
        XCTAssertEqual(spaceX.members.count, 1, "one pool, not Grok, Cursor and Grok Bot")
        let member = try XCTUnwrap(spaceX.members.first)
        XCTAssertEqual(member.subProvider, "X Subscription")
        XCTAssertEqual(member.rows.map(\.bucket.id), ["weekly"])
        XCTAssertEqual(member.rows.first?.bucket.usedPercent, 42.5, "Cursor's finer reading of the same pool")
        XCTAssertEqual(member.plan, "Cursor Pro")
        XCTAssertEqual(member.rows.first?.composedTitle, "X Subscription · \(QuotaGroupLabelLocalizer.display("Weekly"))")

        // Without the decision the viewer draws every row, as before.
        let plain = SyncQuotaLayout.make(accounts: quota.accounts, presentation: nil, now: Date(timeIntervalSince1970: Double(now)))
        XCTAssertEqual(plain.primary.first { $0.representative == .grok }?.members.count, 2)

        // A hint naming an account its record does not carry, or a name
        // outside the vocabulary, is ignored whole.
        let accounts = Dictionary(uniqueKeysWithValues: quota.accounts.map { ($0.id, Set($0.buckets.map(\.id))) })
        var foreign = pool.wire
        foreign = foreign.setting("members", .array([.object([
            "provider": .string("cursor"), "account": .string(SyncCrypto.b64(Data(repeating: 7, count: 32)))
        ])]))
        XCTAssertNil(SyncQuotaSharedPool(wire: foreign, accounts: accounts))
        XCTAssertNil(SyncQuotaSharedPool(wire: pool.wire.setting("name", .string("/Users/example")), accounts: accounts))
        XCTAssertNotNil(SyncQuotaSharedPool(wire: pool.wire, accounts: accounts))
    }

    // MARK: Review — shared-pool hints touch only their own record's readings

    private func hash(_ tag: UInt8) -> String { SyncCrypto.b64(Data(repeating: tag, count: 32)) }

    func testASharedPoolHintNamingABucketItsRecordLacksIsIgnoredWhole() throws {
        let grok = SyncQuotaSharedPool.Row(tool: .grok, account: hash(4), bucket: "weekly")
        let accounts: [String: Set<String>] = [grok.accountID: ["weekly"], "cursor/" + hash(5): ["grok_bot_weekly"]]
        let good = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: grok,
                                                     members: [.init(tool: .cursor, account: hash(5), bucket: "grok_bot_weekly")]))
        XCTAssertEqual(SyncQuotaSharedPool(wire: good.wire, accounts: accounts), good)
        // A member bucket the Cursor account does not carry.
        let badMember = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: grok,
                                                          members: [.init(tool: .cursor, account: hash(5), bucket: "models")]))
        XCTAssertNil(SyncQuotaSharedPool(wire: badMember.wire, accounts: accounts))
        // A representative row the Grok account does not carry.
        let badRow = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: .init(tool: .grok, account: hash(4), bucket: "monthly"),
                                                       members: [.init(tool: .cursor, account: hash(5))]))
        XCTAssertNil(SyncQuotaSharedPool(wire: badRow.wire, accounts: accounts))
        // A percentage source the Cursor account does not carry.
        let badSource = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: grok,
                                                          percentFrom: .init(tool: .cursor, account: hash(5), bucket: "models"),
                                                          members: [.init(tool: .cursor, account: hash(5))]))
        XCTAssertNil(SyncQuotaSharedPool(wire: badSource.wire, accounts: accounts))

        // End to end: the record's Cursor carries no `models`, so the hint is dropped.
        let record = snapshot([
            account("grok", tag: 4, fetched: now - 60, buckets: [bucket("weekly", "Weekly", short: "wk", ppm: 400_000)]),
            account("cursor", tag: 5, fetched: now - 60, buckets: [bucket("grok_bot_weekly", "Weekly", short: "Bot wk",
                                                                          group: "Grok Bot")])
        ]).setting("shared_pool", badMember.wire)
        XCTAssertEqual(SyncViewerPayloads.quotaSnapshot([mac: [record]], now: now).sharedPools, [])
    }

    func testAnOlderMacsSharedPoolHintNeverHidesOrRePercentsAnotherMacsNewerReading() throws {
        let clock = Date(timeIntervalSince1970: Double(now))
        let pool = try XCTUnwrap(SyncQuotaSharedPool(
            name: SyncQuotaSharedPool.xSubscriptionName, row: .init(tool: .grok, account: hash(4), bucket: "weekly"),
            percentFrom: .init(tool: .cursor, account: hash(5), bucket: "grok_bot_weekly"),
            members: [.init(tool: .cursor, account: hash(5))]))
        func macRecord(cursorFetched: Int64) -> SyncJSON {
            snapshot([
                account("grok", tag: 4, fetched: now - 60, buckets: [bucket("weekly", "Weekly", short: "wk", ppm: 400_000)]),
                account("cursor", tag: 5, fetched: cursorFetched,
                        buckets: [bucket("grok_bot_weekly", "Weekly", short: "Bot wk", group: "Grok Bot", ppm: 425_000)])
            ]).setting("shared_pool", pool.wire)
        }
        // The same portable Cursor account, read by the server with its own `models` row.
        func serverRecord(cursorFetched: Int64) -> SyncJSON {
            snapshot([account("cursor", tag: 5, fetched: cursorFetched, buckets: [
                bucket("grok_bot_weekly", "Weekly", short: "Bot wk", group: "Grok Bot", ppm: 425_000),
                bucket("models", "Monthly", short: "Models", ppm: 50_000)
            ])])
        }

        // The server's Cursor reading is newer: the Mac's hint is skipped whole.
        let newer = SyncViewerPayloads.quotaSnapshot([mac: [macRecord(cursorFetched: now - 60)],
                                                      server: [serverRecord(cursorFetched: now - 10)]], now: now)
        XCTAssertEqual(newer.sharedPools.map(\.publisher), [mac])
        let layout = SyncQuotaLayout.make(newer, now: clock)
        let spaceX = try XCTUnwrap(layout.primary.first { $0.representative == .grok })
        let rows = spaceX.members.flatMap(\.rows)
        XCTAssertTrue(rows.contains { $0.tool == .cursor && $0.bucket.id == "models" }, "the server's Cursor stays drawn")
        let grokRow = try XCTUnwrap(rows.first { $0.tool == .grok })
        XCTAssertEqual(grokRow.bucket.usedPercent, 40, "not re-percented from the server's reading")
        XCTAssertFalse(spaceX.members.contains { $0.subProvider == SyncQuotaSharedPool.xSubscriptionName })

        // The Mac's own Cursor reading is the newest: its hint applies.
        let own = SyncViewerPayloads.quotaSnapshot([mac: [macRecord(cursorFetched: now - 5)],
                                                    server: [serverRecord(cursorFetched: now - 10)]], now: now)
        let pooled = try XCTUnwrap(SyncQuotaLayout.make(own, now: clock).primary.first { $0.representative == .grok })
        XCTAssertEqual(pooled.members.count, 1)
        XCTAssertEqual(pooled.members.first?.subProvider, SyncQuotaSharedPool.xSubscriptionName)
        XCTAssertEqual(pooled.members.first?.rows.first?.bucket.usedPercent, 42.5)
    }

    func testTwoMacsHintsOnOnePortableGrokRowBothHideTheirOwnCursor() throws {
        let clock = Date(timeIntervalSince1970: Double(now))
        let grok = SyncQuotaSharedPool.Row(tool: .grok, account: hash(4), bucket: "weekly")
        // Each Mac's Cursor carries its own tag; Grok's is portable.
        let macPool = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: grok,
                                                        members: [.init(tool: .cursor, account: hash(6), bucket: "grok_bot_weekly")]))
        let serverPool = try XCTUnwrap(SyncQuotaSharedPool(name: nil, row: grok,
                                                           members: [.init(tool: .cursor, account: hash(7), bucket: "grok_bot_weekly")]))
        func record(cursor tag: UInt8, fetched: Int64, pool: SyncQuotaSharedPool?) -> SyncJSON {
            snapshot([
                account("grok", tag: 4, fetched: fetched, buckets: [bucket("weekly", "Weekly", short: "wk", ppm: 400_000)]),
                account("cursor", tag: tag, fetched: fetched, buckets: [
                    bucket("grok_bot_weekly", "Weekly", short: "Bot wk", group: "Grok Bot", ppm: 400_000),
                    bucket("models", "Monthly", short: "Models", ppm: 50_000)
                ])
            ]).setting("shared_pool", pool?.wire)
        }
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [record(cursor: 6, fetched: now - 60, pool: macPool)],
                                                      server: [record(cursor: 7, fetched: now - 10, pool: serverPool)]], now: now)
        XCTAssertEqual(quota.sharedPools.count, 2)
        let spaceX = try XCTUnwrap(SyncQuotaLayout.make(quota, now: clock).primary.first { $0.representative == .grok })
        let rows = spaceX.members.flatMap(\.rows)
        XCTAssertEqual(rows.filter { $0.bucket.id == "grok_bot_weekly" }.count, 0, "neither Mac's Grok Bot row is drawn")
        XCTAssertEqual(rows.filter { $0.tool == .grok }.count, 1, "Grok's pool row once, from the newer reading")
        XCTAssertEqual(rows.filter { $0.bucket.id == "models" }.count, 2, "each Cursor's own rows stay")

        // The device whose Grok reading is chosen published no hint: the
        // other Mac's hint may not trim it, and is skipped.
        let unpaired = SyncViewerPayloads.quotaSnapshot([mac: [record(cursor: 6, fetched: now - 60, pool: macPool)],
                                                         server: [record(cursor: 7, fetched: now - 10, pool: nil)]], now: now)
        let plain = try XCTUnwrap(SyncQuotaLayout.make(unpaired, now: clock).primary.first { $0.representative == .grok })
        XCTAssertEqual(plain.members.flatMap(\.rows).filter { $0.bucket.id == "grok_bot_weekly" }.count, 2)
    }

    func testFoldedDeviceLocalCursorCopiesComposeWithEachMacsPoolHint() throws {
        let clock = Date(timeIntervalSince1970: Double(now))
        let grok = SyncQuotaSharedPool.Row(tool: .grok, account: hash(4), bucket: "weekly")
        // The same Cursor subscription, read on each Mac under its own
        // device-local tag; Grok's tag is portable.
        func hint(cursor tag: UInt8) throws -> SyncQuotaSharedPool {
            try XCTUnwrap(SyncQuotaSharedPool(name: SyncQuotaSharedPool.xSubscriptionName, row: grok,
                                              members: [.init(tool: .cursor, account: hash(tag), bucket: "grok_bot_weekly")]))
        }
        func record(cursor tag: UInt8, grokFetched: Int64, cursorFetched: Int64, pool: SyncQuotaSharedPool?) -> SyncJSON {
            snapshot([
                account("grok", tag: 4, fetched: grokFetched, buckets: [bucket("weekly", "Weekly", short: "wk", ppm: 400_000)]),
                account("cursor", tag: tag, fetched: cursorFetched, plan: "pro", buckets: [
                    bucket("grok_bot_weekly", "Weekly", short: "Bot wk", group: "Grok Bot", ppm: 400_000),
                    bucket("models", "Monthly", short: "Models", ppm: 50_000)
                ], extra: ["device_local": .bool(true)])
            ]).setting("shared_pool", pool?.wire)
        }

        // Both Macs publish a hint; the server's readings are newer.
        let both = SyncViewerPayloads.quotaSnapshot([
            mac: [record(cursor: 6, grokFetched: now - 60, cursorFetched: now - 60, pool: try hint(cursor: 6))],
            server: [record(cursor: 7, grokFetched: now - 10, cursorFetched: now - 10, pool: try hint(cursor: 7))]
        ], now: now)
        XCTAssertEqual(both.sharedPools.count, 2)
        let spaceX = try XCTUnwrap(SyncQuotaLayout.make(both, now: clock).primary.first { $0.representative == .grok })
        let rows = spaceX.members.flatMap(\.rows)
        XCTAssertEqual(spaceX.members.filter { $0.subProvider == SyncQuotaSharedPool.xSubscriptionName }.count, 1,
                       "Grok's pool drawn once")
        XCTAssertEqual(rows.filter { $0.tool == .grok }.count, 1)
        XCTAssertEqual(rows.filter { $0.bucket.id == "grok_bot_weekly" }.count, 0, "no stray Grok Bot row")
        let cursorRows = rows.filter { $0.tool == .cursor }
        XCTAssertEqual(cursorRows.map(\.bucket.id), ["models"], "one Cursor")
        XCTAssertEqual(spaceX.members.first { $0.account.tool == .cursor }?.collapsedCopies, 1)
        XCTAssertEqual(spaceX.members.first { $0.account.tool == .cursor }?.account.device, server)

        // Both publish a hint, but the Mac's Grok reading and the server's
        // Cursor copy are the newer: the Mac draws the pool on its own Grok
        // reading, and the server's hint hides its own surviving Cursor row.
        let crossed = SyncViewerPayloads.quotaSnapshot([
            mac: [record(cursor: 6, grokFetched: now - 5, cursorFetched: now - 60, pool: try hint(cursor: 6))],
            server: [record(cursor: 7, grokFetched: now - 30, cursorFetched: now - 10, pool: try hint(cursor: 7))]
        ], now: now)
        let mixed = try XCTUnwrap(SyncQuotaLayout.make(crossed, now: clock).primary.first { $0.representative == .grok })
        let mixedRows = mixed.members.flatMap(\.rows)
        XCTAssertEqual(mixed.members.filter { $0.subProvider == SyncQuotaSharedPool.xSubscriptionName }.count, 1)
        XCTAssertEqual(mixed.members.first { $0.subProvider == SyncQuotaSharedPool.xSubscriptionName }?.account.device, mac)
        XCTAssertEqual(mixedRows.filter { $0.bucket.id == "grok_bot_weekly" }.count, 0, "no stray Grok Bot row")
        XCTAssertEqual(mixedRows.filter { $0.tool == .cursor }.map(\.bucket.id), ["models"], "one Cursor")
        XCTAssertEqual(mixed.members.first { $0.account.tool == .cursor }?.account.device, server)

        // The newer Cursor copy comes from the server, which published no
        // hint; the Mac's hint (whose Grok reading is chosen) may not trim
        // or re-percent the server's reading, so it is skipped and the
        // copies still fold into one Cursor.
        let unpaired = SyncViewerPayloads.quotaSnapshot([
            mac: [record(cursor: 6, grokFetched: now - 5, cursorFetched: now - 60, pool: try hint(cursor: 6))],
            server: [record(cursor: 7, grokFetched: now - 30, cursorFetched: now - 10, pool: nil)]
        ], now: now)
        let plain = try XCTUnwrap(SyncQuotaLayout.make(unpaired, now: clock).primary.first { $0.representative == .grok })
        let plainRows = plain.members.flatMap(\.rows)
        XCTAssertFalse(plain.members.contains { $0.subProvider == SyncQuotaSharedPool.xSubscriptionName })
        XCTAssertEqual(plainRows.filter { $0.tool == .grok }.count, 1)
        XCTAssertEqual(plainRows.filter { $0.tool == .grok }.first?.bucket.usedPercent, 40)
        XCTAssertEqual(plainRows.filter { $0.bucket.id == "models" }.count, 1, "one Cursor")
        XCTAssertEqual(plainRows.filter { $0.bucket.id == "grok_bot_weekly" }.count, 1, "the server's reading stays whole")
        XCTAssertTrue(plainRows.filter { $0.tool == .cursor }.allSatisfy { $0.id.hasPrefix("cursor/" + min(hash(6), hash(7))) })
    }

    // MARK: Review — the quota publisher commits only what a viewer can read

    func testQuotaPublisherCommitsOnlyWhatAViewerCanRead() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("mac").path),
                                      vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                      allowLoopback: true, attempts: 1)
        let draft = try await engine.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await engine.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        try await engine.ensureCollections(["quota"])
        func published() async throws -> SyncJSON {
            let rows = try await engine.publishedRecords(collection: "quota")
            return try XCTUnwrap(rows.first)
        }
        func at(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }
        let presentation = SyncQuotaPresentation(displayMode: .used, hiddenProviders: [.chatgptChat],
            hiddenBuckets: [.init(provider: "claude", target: .bucket("weekly"))],
            hiddenAmounts: [.init(provider: "claude", amountClass: .resetCredits)])

        // last_attempt_at alone is not a change.
        let identity = AccountIdentity(id: "local", tool: .claude, accountId: "stable-example", source: .oauthCLI)
        func failing(used: Double, attempt: Int64) -> DeviceSyncLocalQuota {
            .init(identity: identity, snapshot: AccountQuota(accountId: "local", tool: .claude, buckets: [
                .init(id: "weekly", title: "Weekly", shortLabel: "wk", usedPercent: used)
            ], plan: "max", queriedAt: at(now - 600)), planLabel: "Claude Max", state: .refreshFailed, lastAttemptAt: at(attempt))
        }
        let chatIdentity = AccountIdentity(id: "legacy-chat", tool: .chatgptChat, source: .webCookie)
        let retired = DeviceSyncLocalQuota(identity: chatIdentity, snapshot: .init(
            accountId: chatIdentity.id, tool: .chatgptChat,
            buckets: ["image_gen", "deep_research", "gpt6_pro_weekly", "sol_pro_daily", "pro_daily", "pro_weekly"].map {
                QuotaBucket(id: $0, title: $0, shortLabel: $0, usedPercent: 20)
            }, queriedAt: at(now - 1)))
        let service = DeviceSyncQuotaService(engine: engine)
        try await service.publish(local: [failing(used: 10, attempt: now - 5), retired], enabled: true,
                                  presentation: presentation, now: at(now))
        let first = try await published()
        XCTAssertEqual(first["accounts"]?.items?.compactMap { $0["provider"]?.text }, ["claude"])
        XCTAssertEqual(first["presentation"]?["hidden_providers"], .array([.string("chatgptChat")]))
        XCTAssertEqual(first["presentation"]?["hidden_buckets"],
                       .array([.object(["provider": .string("claude"), "bucket": .string("weekly")])]))
        XCTAssertEqual(first["presentation"]?["hidden_amounts"],
                       .array([.object(["provider": .string("claude"), "class": .string("reset_credits")])]))
        XCTAssertEqual(first["accounts"]?.items?.first?["last_attempt_at"], .int(now - 5))
        try await service.publish(local: [failing(used: 10, attempt: now + 115)], enabled: true, presentation: presentation,
                                  now: at(now + 120))
        let second = try await published()
        XCTAssertEqual(second["published_at"], .int(now), "a second failed attempt alone commits nothing")
        XCTAssertEqual(second["accounts"]?.items?.first?["last_attempt_at"], .int(now - 5))
        try await service.publish(local: [failing(used: 30, attempt: now + 235)], enabled: true, presentation: presentation,
                                  now: at(now + 240))
        let third = try await published()
        XCTAssertEqual(third["published_at"], .int(now + 240))
        XCTAssertEqual(third["accounts"]?.items?.first?["last_attempt_at"], .int(now + 235), "written beside a real change")

        // Shares are the only available reduction on this publishing path.
        // Their absence in the acknowledged record is the baseline both
        // within this process and after a restart.
        func accounts(_ count: Int, shares: Bool) -> [DeviceSyncLocalQuota] {
            (0..<count).map { index in
                let id = "local-\(index)"
                let buckets = (0..<20).map { slot in
                    QuotaBucket(id: "bucket_\(slot)", title: "Weekly \(slot)", shortLabel: "wk\(slot)", usedPercent: 20,
                                shares: shares ? [.init(label: "Claude Code", usedPercent: 20)] : nil)
                }
                return .init(identity: AccountIdentity(id: id, tool: .claude, accountId: "example-\(index)", source: .oauthCLI),
                             snapshot: AccountQuota(accountId: id, tool: .claude, buckets: buckets, plan: "max", queriedAt: at(now)),
                             planLabel: "Claude Max", state: .ok, lastAttemptAt: at(now))
            }
        }
        let big = accounts(90, shares: true)
        try await service.publish(local: big, enabled: true, presentation: presentation, now: at(now + 360))
        let shed = try await published()
        XCTAssertEqual(shed["published_at"], .int(now + 360))
        XCTAssertEqual(shed["presentation"]?["display_mode"], .string("used"))
        XCTAssertEqual(shed["accounts"]?.items?.first?["plan_label"], .string("Claude Max"))
        XCTAssertNil(shed["accounts"]?.items?.first?["buckets"]?.items?.first?["shares"])
        try await service.publish(local: big, enabled: true, presentation: presentation, now: at(now + 480))
        let sameProcess = try await published()
        XCTAssertEqual(sameProcess, shed)
        let restarted = DeviceSyncQuotaService(engine: engine)
        try await restarted.publish(local: big, enabled: true, presentation: presentation, now: at(now + 600))
        let afterRestart = try await published()
        XCTAssertEqual(afterRestart, shed)

        let oversized = accounts(160, shares: false)
        try await restarted.publish(local: oversized, enabled: true, presentation: presentation, now: at(now + 720))
        let membership = await engine.membership()
        let owner = try XCTUnwrap(membership?.device)
        let records = try await engine.store.writerRecords(collection: "quota", owner: owner)
        let tombstone = try XCTUnwrap(records.first)
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(tombstone.deleted, "a candidate still over the limit withdraws the acknowledged record")

        let afterDeletion = DeviceSyncQuotaService(engine: engine)
        try await afterDeletion.publish(local: oversized, enabled: true, presentation: presentation, now: at(now + 840))
        let unchanged = try await engine.store.writerRecords(collection: "quota", owner: owner)
        XCTAssertEqual(unchanged.first?.number, tombstone.number, "a restart must not replace the same tombstone")
        let oldAccount = try XCTUnwrap(first["accounts"]?.items?.first)
        let oldBucket = try XCTUnwrap(oldAccount["buckets"]?.items?.first)
        let extended = first.setting("future_record", .int(1))
            .setting("accounts", .array([oldAccount.setting("future_account_amount", .int(2))
                .setting("buckets", .array([oldBucket.setting("future_bucket_amount", .int(3))]))]))
        try await engine.submit(collection: "quota", changes: [.init(identifier: "quota", payload: extended)])
        let rebuilding = DeviceSyncQuotaService(engine: engine)
        try await rebuilding.publish(local: [failing(used: 45, attempt: now + 955)], enabled: true,
                                     presentation: presentation, now: at(now + 960))
        let rebuilt = try await published()
        let rebuiltAccount = try XCTUnwrap(rebuilt["accounts"]?.items?.first)
        XCTAssertEqual(rebuiltAccount["account"], oldAccount["account"])
        XCTAssertEqual(rebuiltAccount["buckets"]?.items?.first?["id"], oldBucket["id"])
        XCTAssertNil(rebuilt["future_record"])
        XCTAssertNil(rebuiltAccount["future_account_amount"])
        XCTAssertNil(rebuiltAccount["buckets"]?.items?.first?["future_bucket_amount"])
        await engine.stop()
    }

    // MARK: Review — restoring from disk sets no freshness baseline

    func testRestoreFromDiskLeavesTheFreshnessBaselineToTheFirstSynchronization() async throws {
        let root = try temporaryRoot()
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let first = DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent("first").path),
                                     vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend),
                                     allowLoopback: true, attempts: 1)
        let phoneVault = DeviceSyncTestVault()
        let phoneDirectory = root.appendingPathComponent("phone", isDirectory: true)
        func phoneEngine(_ directory: URL) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(directory: directory), vault: SyncIdentityStore(backend: phoneVault.backend),
                             allowLoopback: true, attempts: 1)
        }
        let phone = phoneEngine(phoneDirectory)
        let draft = try await first.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await phone.join(code: code, name: "Phone", role: .viewer)
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await phone.completeJoin()
        let membership = await first.membership()
        let macID = try XCTUnwrap(membership?.device)
        func heartbeat(_ name: String, at: Int64 = Int64(Date().timeIntervalSince1970)) async throws {
            try await first.sendHeartbeat(.object([
                "name": .string(name), "platform": .string("macos"), "app_version": .string("1"),
                "time_zone": .string("UTC"), "sleep": .bool(false), "sources": .object([:]), "at": .int(at)
            ]))
        }
        try await heartbeat("Mac")
        try await phone.pull()
        await phone.stop()

        // A backlog published while the phone was offline.
        try await heartbeat("Mac again", at: 1)

        // The same disk, twice: one launch reads it before starting, the
        // other only starts.
        let plainDirectory = root.appendingPathComponent("phone-plain", isDirectory: true)
        try FileManager.default.copyItem(at: phoneDirectory, to: plainDirectory)

        let restored = phoneEngine(phoneDirectory)
        _ = try await restored.restoreFromDisk()
        let offline = await restored.devices().first { $0.id == macID }?.state
        XCTAssertEqual(offline, .unknown, "the cached heartbeat has not been observed online")
        _ = try await restored.start(automaticPull: false)
        let afterRestore = await restored.devices().first { $0.id == macID }
        await restored.stop()

        let plain = phoneEngine(plainDirectory)
        _ = try await plain.start(automaticPull: false)
        let afterStart = await plain.devices().first { $0.id == macID }
        await plain.stop()
        await first.stop()

        XCTAssertEqual(afterRestore?.name, "Mac again", "the backlog arrived")
        XCTAssertEqual(afterRestore?.state, afterStart?.state)
        XCTAssertEqual(afterRestore?.state, .stale, "the newly fetched heartbeat is already old")
    }
}
