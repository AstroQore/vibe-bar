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
    private func insertVisible(_ store: SyncStore, owner: String, payloads: [Data]) async throws {
        let db = try await store.db()
        _ = try db.transaction {
            for payload in payloads {
                let key = SyncCrypto.sha(payload + Data(owner.utf8))
                try db.run("INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?,?,?)", [
                    .int(SyncStore.Phase.visible.rawValue), .text(SyncCollection.usage), .text(owner),
                    .int(Int64(key.first ?? 0)), .bytes(key), .int(1), .int(1), .bytes(Data()), .bytes(Data()),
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
        let minimal = record.wire(includingAdditions: false)
        XCTAssertNil(minimal["presentation"])
        XCTAssertNil(minimal["accounts"]?.items?.first?["plan_label"])
        XCTAssertEqual(SyncViewerPayloads.quota([mac: [minimal]], now: now).first?.buckets.map(\.id), ["weekly_sonnet"])
    }

    func testThePresentationOfTheMostRecentlyFetchedSnapshotWins() {
        let buckets = [bucket("five_hour", "5 Hours", short: "5h")]
        let older = snapshot([account("codex", tag: 1, fetched: now - 600, buckets: buckets)],
                             presentation: .object(["core_order": .array([.string("gemini")])]), published: now)
        let newer = snapshot([account("claude", tag: 2, fetched: now - 5, buckets: buckets)],
                             presentation: .object(["core_order": .array([.string("claude")])]), published: now - 300)
        let quota = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [newer]], now: now)
        XCTAssertEqual(quota.presentation?.coreOrder, [.claude])
        XCTAssertEqual(quota.presentationDevice, server)
        // A reading dated after now does not make its snapshot the newest.
        let ahead = snapshot([account("claude", tag: 2, fetched: now + 200, buckets: buckets)],
                             presentation: .object(["core_order": .array([.string("devin")])]))
        let guarded = SyncViewerPayloads.quotaSnapshot([mac: [older], server: [ahead]], now: now)
        XCTAssertEqual(guarded.presentation?.coreOrder, [.gemini])
    }

    // MARK: B2 — the layout a phone draws

    private func view(_ tool: ToolType, tag: UInt8, device: String? = nil, fetched: Int64? = nil, plan: String? = nil,
                      planLabel: String? = nil, state: SyncQuotaAccountState? = nil, deviceLocal: Bool = false,
                      buckets: [SyncViewQuotaBucket]) -> SyncViewQuotaAccount {
        SyncViewQuotaAccount(tool: tool, account: SyncCrypto.b64(Data(repeating: tag, count: 32)), plan: plan,
                             fetchedAt: Date(timeIntervalSince1970: Double(fetched ?? now - 60)), buckets: buckets,
                             device: device ?? mac, planLabel: planLabel, state: state, isDeviceLocal: deviceLocal)
    }

    private func row(_ id: String, _ title: String, short: String, group: String? = nil, used: Double? = 20) -> SyncViewQuotaBucket {
        SyncViewQuotaBucket(id: id, title: title, shortLabel: short, groupTitle: group, usedPercent: used)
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
            // two per-device tags.
            view(.zai, tag: 8, device: mac, fetched: now - 120 * 86_400, plan: "Pro", deviceLocal: true,
                 buckets: [row("five_hour", "5 Hours", short: "5h")]),
            view(.zai, tag: 9, device: server, fetched: now - 100 * 86_400, plan: "Pro", deviceLocal: true,
                 buckets: [row("five_hour", "5 Hours", short: "5h")]),
            view(.kimi, tag: 10, buckets: [row("weekly", "Weekly", short: "wk")]),
            view(.noQuotaHarness, tag: 11, buckets: [row("x", "X", short: "X")])
        ]
        let presentation = SyncQuotaPresentation(
            coreOrder: [.claude, .codex, .gemini, .grok], visibleCore: [.claude, .codex, .gemini, .grok],
            miscOrder: [.kimi, .zai], visibleMisc: [.kimi, .zai], displayMode: .used, staleAfterSeconds: 600)
        let layout = SyncQuotaLayout.make(accounts: accounts, presentation: presentation, presentationDevice: mac,
                                          annotatingDevices: [mac, server], now: clock)

        XCTAssertEqual(layout.primary.map(\.name), ["Anthropic", "OpenAI", "Google AI", "SpaceXAI"])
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
        XCTAssertEqual(openAI.map(\.account.tool), [.codex, .chatgptChat])
        XCTAssertEqual(openAI.map(\.subProvider), ["ChatGPT", "ChatGPT"])
        XCTAssertEqual(openAI.map(\.sourceLabel), ["Codex", "chatgpt.com"])
        XCTAssertEqual(openAI.first?.plan, "ChatGPT Pro 200")
        XCTAssertEqual(openAI.first?.freshness, .needsSignIn)
        let spark = try XCTUnwrap(openAI.first?.groups.first?.rows.first)
        XCTAssertEqual(spark.composedTitle, "ChatGPT · GPT-5.3 Codex Spark · \(QuotaGroupLabelLocalizer.display("5 Hours"))")

        let google = layout.primary[2].members
        XCTAssertEqual(google.map(\.account.tool), [.gemini, .antigravity])
        XCTAssertEqual(google.first?.freshness, .stale, "two hours old against a ten-minute bound")
        XCTAssertEqual(google.last?.freshness, .current)

        // Cursor's Grok Bot pool is its own row, its group title suppressed.
        let spaceX = layout.primary[3].members
        XCTAssertEqual(spaceX.map(\.subProvider), ["Cursor", "Grok Bot"])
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
        let layout = SyncQuotaLayout.make(accounts: accounts, presentation: nil, annotatingDevices: [mac, server], now: clock)
        XCTAssertEqual(layout.primary.map(\.representative), [.codex, .claude, .gemini])
        XCTAssertEqual(layout.primary.last?.members.count, 4)
        XCTAssertEqual(layout.misc.map(\.representative), [.minimax])
        XCTAssertEqual(layout.displayMode, .remaining)
        XCTAssertNil(layout.primary.first?.members.first?.sourceLabel, "one OpenAI source needs no label")

        // An older writer cannot flag: same-shaped accounts from two of
        // them are taken for one account's copies.
        let legacy = SyncQuotaLayout.make(accounts: Array(accounts.suffix(2)), presentation: nil, now: clock)
        XCTAssertEqual(legacy.primary.first?.members.count, 1)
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
}
