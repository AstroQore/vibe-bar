import XCTest
@testable import VibeBarCore

final class DeviceSyncViewerTests: XCTestCase {
    private let now: Int64 = 1_800_000_000
    private let mac = "11111111-1111-4111-8111-111111111111"
    private let server = "22222222-2222-4222-8222-222222222222"

    private func account(_ tag: UInt8, fetched: Int64, ppm: Int64) -> SyncJSON {
        .object(["provider": .string("codex"), "account": .string(SyncCrypto.b64(Data(repeating: tag, count: 32))),
                 "fetched_at": .int(fetched), "plan": .string("Pro"), "buckets": .array([
                    .object(["id": .string("five_hour"), "title": .string("5 Hours"), "short_label": .string("5h"),
                             "group_title": .null, "used_ppm": .int(ppm), "reset_at": .int(now + 3_600),
                             "window_seconds": .int(18_000), "not_started": .bool(false)]),
                    .object(["id": .string("broken"), "title": .string("Broken"), "short_label": .string("B"),
                             "used_ppm": .int(2_000_000), "reset_at": .null, "window_seconds": .null,
                             "not_started": .bool(false)])
                 ])])
    }

    private func snapshot(_ accounts: [SyncJSON]) -> SyncJSON {
        .object(["kind": .string("quota_snapshot"), "schema": .int(1), "published_at": .int(now),
                 "accounts": .array(accounts)])
    }

    func testQuotaSelectsNewestObservationAndDropsInvalidBuckets() {
        let accounts = SyncViewerPayloads.quota([
            mac: [snapshot([account(1, fetched: now - 60, ppm: 250_000), account(2, fetched: now - 5, ppm: 10_000)])],
            server: [snapshot([account(1, fetched: now - 10, ppm: 400_000), account(3, fetched: now + 900, ppm: 1)])]
        ], now: now)
        XCTAssertEqual(accounts.count, 2)
        let shared = accounts.first { $0.account == SyncCrypto.b64(Data(repeating: 1, count: 32)) }
        XCTAssertEqual(shared?.device, server)
        XCTAssertEqual(shared?.buckets.map(\.id), ["five_hour"])
        XCTAssertEqual(shared?.buckets.first?.usedPercent, 40)
        XCTAssertEqual(shared?.buckets.first?.windowSeconds, 18_000)
        XCTAssertEqual(shared?.plan, "Pro")
    }

    func testQuotaTieKeepsLowerDeviceID() {
        let accounts = SyncViewerPayloads.quota([
            server: [snapshot([account(1, fetched: now - 10, ppm: 400_000)])],
            mac: [snapshot([account(1, fetched: now - 10, ppm: 250_000)])]
        ], now: now)
        XCTAssertEqual(accounts.map(\.device), [mac])
    }

    private func session(_ id: String, active: Int64, title: String?) -> SyncJSON {
        .object(["provider": .string("codex"), "session_id": .string(id), "title": title.map(SyncJSON.string) ?? .null,
                 "project": .string("~/work/example"), "created_at": .int(active - 100), "active_at": .int(active),
                 "messages": .int(12), "model": .string("example-model"), "tokens": .int(3_400),
                 "has_transcript": .bool(true)])
    }

    private func block(_ sessions: [SyncJSON]) -> SyncJSON {
        .object(["schema": .int(1), "kind": .string("session_block"), "id": .string("codex/20833/0/0"),
                 "harness": .string("codex"), "day": .int(20_833), "sessions": .array(sessions)])
    }

    func testSessionsKeepNewestCopyInRecentOrderAndDropExpired() {
        let rows = SyncViewerPayloads.sessions([
            mac: [block([session("a", active: now - 50, title: "Older copy"), session("b", active: now - 500, title: nil),
                         session("old", active: now - 100 * 86_400, title: "Expired")])],
            server: [block([session("a", active: now - 20, title: "Newer copy")])]
        ], now: now)
        XCTAssertEqual(rows.map(\.sessionID), ["a", "b"])
        XCTAssertEqual(rows.first?.title, "Newer copy")
        XCTAssertEqual(rows.first?.device, server)
        XCTAssertEqual(rows.first?.harness, "codex")
        XCTAssertEqual(rows.first?.tokens, 3_400)
        XCTAssertNil(rows.last?.title)
    }

    func testTranscriptDecodesCoverageAndRejectsOversizedText() throws {
        func payload(_ text: String, coverage: SyncJSON?) -> SyncJSON {
            SyncJSON.object(["schema": .int(1), "kind": .string("transcript"), "provider": .string("codex"),
                             "session_id": .string("a"), "active_at": .int(now - 5), "excerpt": .bool(coverage != nil),
                             "messages": .array([
                                .object(["role": .string("user"), "text": .string(text), "at": .int(now - 9)]),
                                .object(["role": .string("assistant"), "text": .string("<b>reply</b>"), "at": .null])
                             ])]).setting("coverage", coverage)
        }
        let coverage = SyncJSON.object(["mode": .string("headAndTail"), "head": .int(1), "tail": .int(1), "omitted": .int(7)])
        let body = try XCTUnwrap(SyncViewerPayloads.transcript(payload("hello", coverage: coverage), device: mac, now: now))
        XCTAssertEqual(body.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(body.messages.last?.text, "<b>reply</b>")
        XCTAssertEqual(body.headCount, 1)
        XCTAssertEqual(body.omittedCount, 7)
        XCTAssertTrue(body.isExcerpt)
        XCTAssertNil(SyncViewerPayloads.transcript(payload(String(repeating: "x", count: 9_000), coverage: nil),
                                                   device: mac, now: now))
        let huge = SyncJSON.object(["mode": .string("headAndTail"), "head": .int(.max), "tail": .int(.max),
                                    "omitted": .int(1)])
        XCTAssertNil(SyncViewerPayloads.transcript(payload("hello", coverage: huge), device: mac, now: now))
    }

    func testTranscriptRequestMatchesTheServiceWireFormAndReadsItsAnswer() throws {
        let nonce = "33333333-3333-4333-8333-333333333333"
        let request = SyncViewerPayloads.transcriptRequest(nonce: nonce, target: mac, provider: "codex",
                                                           sessionID: "a", now: now)
        XCTAssertEqual(request.identifier, "request/\(nonce)")
        let parsed = try XCTUnwrap(SyncTranscript.Request(try XCTUnwrap(request.payload), now: now))
        XCTAssertEqual(parsed.device, mac)
        XCTAssertEqual(parsed.key.id, "a")
        let answer = SyncTranscript.Response(request: parsed, recipient: server, status: .sharingDisabled).wire
        XCTAssertEqual(SyncViewerPayloads.transcriptResponse([answer], nonce: nonce, recipient: server, now: now),
                       .sharingDisabled)
        XCTAssertNil(SyncViewerPayloads.transcriptResponse([answer], nonce: nonce, recipient: mac, now: now))
    }

    private func cost(_ tool: String, _ day: String, tokens: Int64, micros: Int64, account: String? = nil) -> SyncJSON {
        let id = "cost/\(tool)/\(day)" + (account.map { "/" + $0 } ?? "")
        return .object(["schema": .int(1), "kind": .string("usage_cost_day"), "id": .string(id), "tool": .string(tool),
                        "day": .string(day), "tokens": .int(tokens), "micros": .int(micros), "early": .bool(false),
                        "account": account.map(SyncJSON.string) ?? .null,
                        "models": .array([.array([.string("example-model"), .int(tokens), .int(micros)])])])
    }

    func testUsageDaysAddDevicesAndCountASharedAccountOnce() {
        let tokens = SyncTokenAuthority.record(.init(tool: .codex, day: "2026-12-20", tokens: 900), early: false).payload!
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("codex", "2026-12-20", tokens: 100, micros: 2_000_000), tokens,
                  cost("cursor", "2026-12-20", tokens: 10, micros: 500_000, account: "acct-one")],
            server: [cost("codex", "2026-12-20", tokens: 50, micros: 1_000_000),
                     cost("cursor", "2026-12-20", tokens: 30, micros: 700_000, account: "acct-one"),
                     cost("codex", "2026-12-21", tokens: 5, micros: 10_000)]
        ])
        XCTAssertEqual(days.map(\.id), ["codex/2026-12-21", "cursor/2026-12-20", "codex/2026-12-20"])
        let codex = days.last
        XCTAssertEqual(codex?.micros, 3_000_000)
        XCTAssertEqual(codex?.tokens, 950)
        XCTAssertEqual(codex?.byDevice, [mac: 2_000_000, server: 1_000_000])
        XCTAssertEqual(codex?.models.first?.micros, 3_000_000)
        let cursor = days.first { $0.tool == .cursor }
        XCTAssertEqual(cursor?.micros, 700_000)
        XCTAssertEqual(cursor?.byDevice, [server: 700_000])
    }

    func testUsageDaysCountAccountlessCursorCopiesOnce() {
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("cursor", "2026-12-20", tokens: 40, micros: 900_000)],
            server: [cost("cursor", "2026-12-20", tokens: 40, micros: 900_000),
                     cost("cursor", "2026-12-21", tokens: 7, micros: 100_000)]
        ])
        XCTAssertEqual(days.map(\.id), ["cursor/2026-12-21", "cursor/2026-12-20"])
        XCTAssertEqual(days.last?.micros, 900_000)
        XCTAssertEqual(days.last?.tokens, 40)
        XCTAssertEqual(days.last?.byDevice, [min(mac, server): 900_000])
    }

    func testUsageDaysKeepDashboardTokensTheLedgerDoesNotCover() {
        let logged = SyncTokenAuthority.record(.init(tool: .grok, day: "2026-12-20", tokens: 100), early: false).payload!
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("grok", "2026-12-20", tokens: 1_000, micros: 0, account: "gx-one"), logged]
        ])
        XCTAssertEqual(days.first?.tokens, 1_000)
        XCTAssertEqual(days.first?.micros, 0)
    }

    func testUsageDaysAddLocalGrokRowsBesideUnpricedAccountRows() {
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("grok", "2026-12-20", tokens: 100, micros: 300_000),
                  cost("grok", "2026-12-20", tokens: 5_000, micros: 0, account: "gx-one")],
            server: [cost("grok", "2026-12-20", tokens: 200, micros: 600_000)]
        ])
        XCTAssertEqual(days.first?.micros, 900_000)
        XCTAssertEqual(days.first?.tokens, 5_000)
        XCTAssertEqual(days.first?.byDevice, [mac: 300_000, server: 600_000])
        let cloudOnly = SyncViewerPayloads.usageDays([
            mac: [cost("grok", "2026-12-21", tokens: 70, micros: 0, account: "gx-one")]
        ])
        XCTAssertEqual(cloudOnly.first?.models.map(\.name), ["example-model"])
    }

    func testUsageDaysBreakEqualCostCursorTiesByTokens() {
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("cursor", "2026-12-20", tokens: 100, micros: 500, account: "acct-one")],
            server: [cost("cursor", "2026-12-20", tokens: 1_000, micros: 500)]
        ])
        XCTAssertEqual(days.first?.tokens, 1_000)
        XCTAssertEqual(days.first?.micros, 500)
    }

    func testUsageDaysKeepCloudRowsApartFromCursorAccounts() {
        let days = SyncViewerPayloads.usageDays([
            mac: [cost("cursor", "2026-12-20", tokens: 100, micros: 500, account: "acct-one"),
                  cost("cursor", "2026-12-20", tokens: 100, micros: 0, account: "gx-one")]
        ])
        XCTAssertEqual(days.first?.tokens, 100)
        XCTAssertEqual(days.first?.micros, 500)
    }

    func testUsageDaysPreferTheCursorLedgerDayOverItsSnapshotCount() {
        let logged = SyncTokenAuthority.record(.init(tool: .cursor, day: "2026-12-20", tokens: 100), early: false).payload!
        let days = SyncViewerPayloads.usageDays([mac: [cost("cursor", "2026-12-20", tokens: 1_000, micros: 500), logged]])
        XCTAssertEqual(days.first?.tokens, 100)
        XCTAssertEqual(days.first?.micros, 500)
        let mixed = SyncViewerPayloads.usageDays([
            mac: [cost("cursor", "2026-12-20", tokens: 100, micros: 500, account: "acct-one"), logged],
            server: [cost("cursor", "2026-12-20", tokens: 900, micros: 700, account: "acct-two")]
        ])
        XCTAssertEqual(mixed.first?.tokens, 1_000)
    }

    func testUsageDaysKeepModelNamesThePublisherAccepts() {
        let name = String(repeating: "m", count: 256)
        var record = cost("codex", "2026-12-20", tokens: 10, micros: 1_000)
        guard case .object(var fields) = record else { return XCTFail("record shape") }
        fields["models"] = .array([.array([.string(name), .int(10), .int(1_000)])])
        record = .object(fields)
        XCTAssertEqual(SyncViewerPayloads.usageDays([mac: [record]]).first?.models.map(\.name), [name])
    }

    func testUsageDaysReadWhatTheCostPublisherWrites() throws {
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var builder = RemoteCostSnapshotBuilder(tool: .codex, now: date, calendar: calendar)
        builder.add(occurredAt: date, model: "example-model", tokens: 1_200, costUSD: 0.75, requestCount: 1,
                    dailyOnly: false)
        let source = DeviceSyncLocalCost(revision: 1, snapshots: [.codex: builder.snapshot(sourceCount: 1)])
        let published = SyncCostAuthority.records(source, calendar: calendar, now: date).compactMap(\.payload)
        let days = SyncViewerPayloads.usageDays([mac: published])
        XCTAssertEqual(days.map(\.id), ["codex/2026-01-01"])
        XCTAssertEqual(days.first?.micros, 750_000)
        XCTAssertEqual(days.first?.tokens, 1_200)
        XCTAssertEqual(days.first?.models, [.init(name: "example-model", tokens: 1_200, micros: 750_000)])
    }

    func testUsageDaysSaturateInsteadOfTrappingOnHugeTotals() {
        let limit = SyncCostAuthority.limit
        var records: [String: [SyncJSON]] = [:]
        for index in 0..<1_000_000 where index % 1_000 == 0 {
            let device = String(format: "%08d-0000-4000-8000-000000000000", index)
            records[device] = [cost("codex", "2026-12-20", tokens: limit, micros: limit)]
        }
        let days = SyncViewerPayloads.usageDays(records)
        XCTAssertEqual(days.first?.micros, limit * 1_000)
        XCTAssertEqual(days.first?.models.first?.micros, limit * 1_000)
    }

    func testViewerRoleIsASourceEntryWithReadGrants() throws {
        XCTAssertEqual(SyncJoinRole.viewer.deviceKind, .source)
        XCTAssertEqual(SyncJoinRole.viewerGrants["quota"], .read)
        XCTAssertEqual(SyncJoinRole.viewerGrants["usage"], .read)
        XCTAssertNil(SyncJoinRole.viewerGrants[SyncCollection.library])
        let join = try SyncIdentity().points.merging(.object([
            "name": .string("Phone"), "kind": .string("viewer"),
            "token": .string(SyncCrypto.b64(Data(repeating: 7, count: 32)))
        ]))
        XCTAssertNoThrow(try SyncPairing.validate(join, slot: .join))
        XCTAssertThrowsError(try SyncPairing.validate(join.setting("kind", .string("admin")), slot: .join))
    }
}
