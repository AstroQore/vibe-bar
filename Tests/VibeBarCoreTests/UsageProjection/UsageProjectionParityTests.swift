import SQLite3
@testable import VibeBarCore
import VibeBarSyncKit
import XCTest

/// The calculator against today's SQL path, the decoders against the wire
/// rules, and the two failure results.
final class UsageProjectionParityTests: UsageProjectionTestCase {
    private func costPayload(_ tool: ToolType, _ day: String, account: String = "", tokens: Int64, micros: Int64,
                             models: [(String, Int64, Int64)] = []) -> SyncJSON {
        let id = SyncCostAuthority.identifier(tool: tool, day: day, account: account)
        return .object([
            "schema": .int(1), "kind": .string(SyncCostAuthority.kind), "id": .string(id), "tool": .string(tool.rawValue),
            "day": .string(day), "early": .bool(false), "tokens": .int(tokens), "micros": .int(micros),
            "models": .array(models.map { .array([.string($0.0), .int($0.1), .int($0.2)]) }),
            "account": account.isEmpty ? .null : .string(account)
        ])
    }

    /// For a group of full devices only, the group records equal
    /// `contribution().publishedTotal` on an in-memory index.
    func testParityWithAdjustedTable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let day = UPF.day
        let rows: [String: [SyncJSON]] = [
            UPF.macA: [costPayload(.codex, day, tokens: 100, micros: 1000, models: [("model-a", 100, 1000)]),
                       costPayload(.claude, day, tokens: 50, micros: 700, models: [("claude-x", 50, 700)]),
                       costPayload(.cursor, day, account: "acct-a", tokens: 500, micros: 6_000_000),
                       costPayload(.grok, day, account: "gx-ws1-Grok-Build", tokens: 1000, micros: 0,
                                   models: [("Grok Build", 1000, 0)])],
            UPF.macB: [costPayload(.codex, day, tokens: 100, micros: 1000, models: [("model-a", 100, 1000)]),
                       costPayload(.cursor, day, account: "acct-a", tokens: 550, micros: 5_000_000),
                       costPayload(.cursor, day, account: "acct-b", tokens: 250, micros: 3_000_000),
                       costPayload(.grok, day, tokens: 300, micros: 3000, models: [("grok-4", 300, 3000)])],
            UPF.macC: [costPayload(.cursor, day, tokens: 600, micros: 8_000_000)]
        ]
        var full: [String: In.Full] = [:]
        var position: UInt8 = 0
        for device in rows.keys.sorted() {
            try db.run("INSERT INTO usage_cost_coverage VALUES (?,X'AA')", [.text(device)])
            try db.run("INSERT INTO usage_token_coverage VALUES (?,X'AB')", [.text(device)])
            var costDays: [In.CostDay] = []
            for payload in rows[device] ?? [] {
                position += 1
                try SyncCostAuthority.index(payload, binding: [.text(device), .bytes(Data([position]))], db: db)
                costDays.append(try XCTUnwrap(In.costDay(payload)))
            }
            full[device] = In.Full(costCoverage: true, tokenCoverage: true, costDays: costDays)
        }
        let ledger = try XCTUnwrap(SyncTokenAuthority.record(.init(tool: .codex, day: day, tokens: 100), early: false).payload)
        for device in [UPF.macA, UPF.macB] {
            position += 1
            try SyncTokenAuthority.index(ledger, binding: [.text(device), .bytes(Data([position]))], db: db)
            full[device]?.tokenDays = [try XCTUnwrap(In.tokenDay(ledger))]
        }
        let t = UPF.at("2026-12-20T10")
        for (device, winner) in [(UPF.macA, 1), (UPF.macB, 0)] {
            try db.run("""
                INSERT INTO usage_remote_events (device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,day,
                    model,fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner,source_day,basis_cost)
                VALUES (?,X'01','hour',0,1,0,'req-1','codex','codex',?,?,'model-a',40,0,0,0,0,400,?,?,400)
                """, [.text(device), .int(t), .text(day), .int(Int64(winner)), .text(day)])
            full[device]?.events = [UPF.event(device, id: "req-1", t: t, tokens: 40, basis: 400, sourceDay: day, key: "01")]
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let scope = SyncUsageAttachment(url: url, localDevice: UPF.macA, devices: [UPF.macB, UPF.macC],
                                        published: true, authoritative: true)
        let contribution = try SyncCostAuthority.contribution(db, scope: scope, calendar: calendar, now: now)
        let published = try XCTUnwrap(contribution.publishedTotal)

        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC)], full: full))
        for tool in [ToolType.codex, .claude, .cursor, .grok] {
            let record = try XCTUnwrap(result.group(tool), tool.rawValue)
            XCTAssertEqual(Int64(published[tool]?.allTimeTokens ?? -1), record.tokens, tool.rawValue)
            XCTAssertEqual(published[tool]?.allTimeCostUSD ?? -1, Double(record.micros) / 1_000_000, accuracy: 1e-9,
                           tool.rawValue)
        }
        XCTAssertEqual(result.group(.codex)?.tokens, 160)
        XCTAssertEqual(result.group(.cursor)?.micros, 9_000_000)
        let date = Date(timeIntervalSince1970: Double(In.dayValue(day)!))
        XCTAssertEqual(contribution.publishedTokenDays?[.codex]?[date], result.group(.codex)?.ledgerTokens)
    }

    func testCursorCombineMatchesKernelRule() {
        let rows: [UsageProjectionContext.TableRow] = [
            .init(device: UPF.macA, tool: .cursor, day: UPF.day, account: "acct-a", tokens: 500, micros: 6_000_000,
                  models: [], capped: false),
            .init(device: UPF.macA, tool: .cursor, day: UPF.day, account: "acct-b", tokens: 250, micros: 3_000_000,
                  models: [], capped: false),
            .init(device: UPF.macA, tool: .cursor, day: UPF.day, account: "", tokens: 600, micros: 8_000_000,
                  models: [], capped: false),
            .init(device: UPF.macA, tool: .cursor, day: UPF.day, account: "gx-ws-Cursor", tokens: 40, micros: 0,
                  models: [], capped: false)
        ]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!
        func snapshot(_ account: String, _ tokens: Int, _ usd: Double) -> CostSnapshot {
            var builder = RemoteCostSnapshotBuilder(tool: .cursor, now: date, calendar: calendar)
            builder.add(occurredAt: date, model: nil, tokens: tokens, costUSD: usd, requestCount: 0, dailyOnly: true)
            var value = builder.snapshot(sourceCount: 1)
            value.cursorAccountDays = [account: value.dailyHistory]
            return value
        }
        let kernel = SyncCostAuthority.combine(tool: .cursor, snapshots: [
            snapshot("acct-a", 500, 6), snapshot("acct-b", 250, 3), snapshot("", 600, 8), snapshot("gx-ws-Cursor", 40, 0)
        ], now: date)
        let ours = UsageProjectionContext.combineCursor(rows)
        XCTAssertEqual(Int64(kernel.allTimeTokens), ours.tokens)
        XCTAssertEqual(kernel.allTimeCostUSD, Double(ours.micros) / 1_000_000, accuracy: 1e-9)
    }

    func testPricingMismatchFails() {
        var input = UPF.input(devices: [UPF.full(UPF.macA)])
        input.pricing.revision = "not-the-active-table"
        guard case .failure(.pricingMismatch) = UsageProjection.run(input) else { return XCTFail("expected mismatch") }
    }

    func testAmountOverflowFails() {
        let huge = SyncCostAuthority.limit
        let full = { In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(tokens: huge, micros: 0)]) }
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [UPF.macA: full(), UPF.macB: full()])
        guard case let .failure(.amountOverflow(id)) = UsageProjection.run(input) else { return XCTFail("expected overflow") }
        XCTAssertEqual(id, "day/g/-/codex/\(UPF.day)")
    }

    func testDecodersKeepWireRules() throws {
        let hour: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2026-12-20T10/0"),
            "harness": .string("codex"), "hour": .string("2026-12-20T10:00:00Z"), "parser": .int(3), "via": .null,
            "events": .array([
                .object(["id": .string("req-1"), "t": .int(UPF.at("2026-12-20T10:05")), "m": .string("gpt-5"),
                         "s": .null, "in": .int(10), "out": .int(5), "cr": .int(2), "cw": .int(1), "cw1h": .int(0),
                         "cost": .int(77), "source_day": .string("2026-12-20")]),
                .object(["t": .int(UPF.at("2026-12-20T10:06")), "m": .string("/bad"), "in": .int(1), "out": .int(0),
                         "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])
            ])
        ])
        let events = In.hourEvents(hour, owner: UPF.macA, recordKey: "k")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.reportedCost, 77)
        XCTAssertEqual(events.first?.basisCost, 77)
        XCTAssertEqual(events.first?.sourceDay, "2026-12-20")
        XCTAssertEqual(events.first?.tool, .codex)
        XCTAssertEqual(events.first?.parser, 3)

        let revision = UPF.revisionJSON(owner: UPF.macA)
        let decoded = try XCTUnwrap(In.subjectRevision(revision, owner: UPF.macA))
        XCTAssertEqual(decoded.subject, UPF.subject)
        XCTAssertEqual(decoded.digest, SyncCrypto.b64(try SyncCrypto.hash("vibebar/v2/usage-summary-subject", revision)))
        XCTAssertNil(In.subjectRevision(revision.setting("time_zone", .string("Not/AZone")), owner: UPF.macA))
        XCTAssertNil(In.subjectRevision(revision.setting("revision", .int(2)), owner: UPF.macA))

        let handoff = UPF.handoff(writer: UPF.w1, hour: UPF.at("2026-12-20T12"))
        XCTAssertEqual(handoff.start, handoff.hour)
        XCTAssertEqual(handoff.subject, UPF.subject)

        let fact = UPF.fact("x", t: UPF.at("2026-12-20T03:30"), input: 5)
        XCTAssertNil(In.legacyFact(UPF.factJSON(lid: fact.lid, t: fact.t, input: 1_000_000_001), tool: "codex",
                                   hour: UPF.at("2026-12-20T03")))
        XCTAssertNil(In.legacyFact(UPF.factJSON(lid: fact.lid, t: fact.t, input: 5), tool: "codex",
                                   hour: UPF.at("2026-12-20T04")))
        XCTAssertEqual(fact.hash, SyncCrypto.b64(try SyncCrypto.hash("vibebar/v2/legacy-usage-fact", fact.json)))
        XCTAssertEqual(In.factsDigest([fact]), SyncCrypto.b64(SyncCrypto.sha(SyncCrypto.fields([.text(fact.lid), .text(fact.hash)]))))

        let coverage: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_legacy_coverage"), "id": .string("v1cov/\(UPF.producer)"),
            "subject": .string(UPF.subject), "via": .string(UPF.producer), "state": .string("gap"),
            "first_sequence": .int(3), "snapshot_sequence": .int(9), "imported_through": .int(9),
            "forwarded_through": .string("2026-12-23T04:00:00Z"), "pending": .array([]), "first_t": .null, "last_t": .null,
            "fact_count": .int(0), "facts_digest": .string(String(repeating: "L", count: 43)),
            "excluded": .object(["out_of_bounds": .int(0)]),
            "gaps": .array([.object(["from": .null, "to": .int(100), "reason": .string("before_first_sequence")])]),
            "updated_at": .int(1)
        ])
        let parsed = try XCTUnwrap(In.coverage(coverage))
        XCTAssertEqual(parsed.gaps, [.init(from: nil, to: 100, reason: "before_first_sequence")])
        XCTAssertEqual(parsed.forwardedThrough, UPF.at("2026-12-23T04"))
        XCTAssertNil(In.coverage(coverage.setting("state", .string("sealed"))))

        let cost = costPayload(.codex, UPF.day, tokens: 10, micros: 20, models: [("a", 10, 20), ("/bad", 1, 1)])
        XCTAssertEqual(In.costDay(cost)?.models.map(\.name), ["a"])
    }

    func testEarlierMissingAndPayloadShape() throws {
        let fact = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)
        let coverage = UPF.coverage([fact], state: "gap", gaps: [.init(from: nil, to: UPF.at("2026-12-01T00"),
                                                                       reason: "before_first_sequence")])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA)], feeds: [UPF.feed([fact], coverage: coverage)],
                                       subjects: [UPF.revision()]))
        let state = try XCTUnwrap(result.state(UPF.subject))
        XCTAssertTrue(state.earlierMissing)
        XCTAssertNil(state.partialFrom)
        XCTAssertEqual(state.payload["kind"], .string("usage_summary_state"))
        XCTAssertEqual(state.payload["id"], .string("state/\(UPF.subject)"))
        let day = try XCTUnwrap(result.group())
        XCTAssertEqual(day.payload["id"], .string("day/g/-/codex/\(UPF.day)"))
        XCTAssertEqual(day.payload["subject"], .null)
        XCTAssertEqual(result.dayCount, result.days.count)
        XCTAssertEqual(result.stateCount, result.states.count)
        XCTAssertEqual(result.summaryDigest.utf8.count, 43)
    }
}
