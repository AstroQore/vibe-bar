@testable import VibeBarCore
import XCTest

/// Fixtures for the pull request's review comments. Every expected value is
/// written by hand from `docs/device-sync-usage-summary.md` (§ 4.5, § 4.9,
/// § 6 steps 5–11 and § 8.7), not taken from a run. `project` also runs every
/// arrival-order variant and the reference reconciler.
final class UsageProjectionPullReviewTests: UsageProjectionTestCase {
    private let h11 = UPF.at("2026-12-20T11")

    /// Two amounts whose sum leaves `Int64`.
    private func overflowing(_ event: In.Event) -> In.Event {
        var event = event
        event.freshInput = .max
        event.output = 1
        return event
    }

    private func overflowID(_ input: In, file: StaticString = #filePath, line: UInt = #line) -> String? {
        guard case let .failure(.amountOverflow(id)) = UsageProjection.run(input) else {
            XCTFail("expected amountOverflow", file: file, line: line)
            return nil
        }
        return id
    }

    // MARK: 1 — an overflow outside a custom selection

    /// macA alone is selected (100 tokens, 1000 micros). `excluded` holds an
    /// overflow that belongs to another subject: the selection's record does
    /// not contain it, so § 4.5 has no overflowing record and the selection
    /// is 100 and 1000. The same input fails when the subject is selected
    /// too, and in the group scope, where it names that subject's record.
    private func assertOnlyFailsWhenSelected(_ subject: String, _ excluded: (In.Scope) -> In,
                                             file: StaticString = #filePath, line: UInt = #line) {
        guard case .success = UsageProjection.run(excluded(.custom([UPF.macA]))) else {
            return XCTFail("the excluded subject failed the selection", file: file, line: line)
        }
        let result = project(excluded(.custom([UPF.macA])), file: file, line: line)
        XCTAssertEqual(result.days.count, 1, file: file, line: line)
        XCTAssertEqual(result.group()?.tokens, 100, file: file, line: line)
        XCTAssertEqual(result.group()?.ledgerTokens, 100, file: file, line: line)
        XCTAssertEqual(result.group()?.micros, 1000, file: file, line: line)
        XCTAssertNotNil(overflowID(excluded(.custom([UPF.macA, subject])), file: file, line: line))
        XCTAssertEqual(overflowID(excluded(.group), file: file, line: line), "day/d/\(subject)/codex/\(UPF.day)",
                       file: file, line: line)
    }

    func testOverflowOfAnExcludedFullDeviceDoesNotFailTheSelection() {
        let event = overflowing(UPF.event(UPF.macB, id: "b-1", t: h11, tokens: 0, sourceDay: UPF.day))
        assertOnlyFailsWhenSelected(UPF.macB) { scope in
            UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                      full: [UPF.macA: UPF.covered(), UPF.macB: UPF.covered(events: [event])], scope: scope)
        }
    }

    func testOverflowOfAnExcludedWriterDoesNotFailTheSelection() {
        let event = overflowing(UPF.event(UPF.w1, id: "w-1", t: h11, tokens: 0))
        assertOnlyFailsWhenSelected(UPF.w1) { scope in
            UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: UPF.covered()],
                      writers: [UPF.w1: [event]], scope: scope)
        }
    }

    func testOverflowOfAnExcludedLegacySubjectDoesNotFailTheSelection() {
        var fact = UPF.fact("huge", t: h11)
        fact.input = .max
        fact.output = 1
        assertOnlyFailsWhenSelected(UPF.subject) { scope in
            UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [UPF.macA: UPF.covered()],
                      feeds: [UPF.feed([fact])], subjects: [UPF.revision()], scope: scope)
        }
    }

    // MARK: 2 — the Cursor dashboard remainder

    /// § 6 step 7: writers and legacy subjects publish no account-wide tools,
    /// so no writer or legacy tokens can overlap a Cursor dashboard row. The
    /// wire contract refuses such a record from any device, and a legacy part
    /// has no Cursor tool.
    func testNoWriterOrLegacyRecordCarriesCursorUsage() {
        func hour(_ harness: String) -> SyncJSON {
            .object([
                "schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/\(harness)/2026-12-20T11/0"),
                "harness": .string(harness), "hour": .string("2026-12-20T11:00:00Z"), "parser": .int(1), "via": .null,
                "events": .array([.object([
                    "id": .null, "t": .int(h11), "m": .string("model-a"), "s": .string("session"), "in": .int(300),
                    "out": .int(0), "cr": .int(0), "cw": .int(0), "cw1h": .int(0)
                ])])
            ])
        }
        XCTAssertNoThrow(try SyncUsage.validatePayload(hour("grokBuild")))
        let accountWide = Harness.allCases.filter { $0.ledgerTool == .cursor }.map(\.rawValue)
        XCTAssertEqual(Set(accountWide), ["cursor", "grokBot"])
        for harness in accountWide {
            XCTAssertThrowsError(try SyncUsage.validatePayload(hour(harness)), harness) {
                XCTAssertEqual(($0 as? SyncProtocolError)?.code, "account_wide_usage")
            }
        }
        XCTAssertFalse(In.legacyTools.contains("cursor"))
    }

    /// A Cursor dashboard row of 1000 beside the same Mac's 300 Cursor tokens:
    /// the Mac's own rows are what covers it, so the remainder is 700 and the
    /// day is 1000 on both axes. A writer's 50 Codex tokens stay out of it.
    func testCursorDashboardRowIsCoveredByFullDeviceRows() {
        let full = In.Full(costCoverage: true, tokenCoverage: true,
                           costDays: [UPF.cost(tool: .cursor, tokens: 300, micros: 3000, account: "acct-a"),
                                      UPF.cost(tool: .cursor, tokens: 1000, micros: 0, models: [("Cursor", 1000, 0)],
                                               account: "gx-ws1-Cursor")],
                           tokenDays: [UPF.ledger(tool: .cursor, tokens: 300)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: full],
                                       writers: [UPF.w1: [UPF.event(UPF.w1, id: "w-1", t: h11, tokens: 50, cost: 500)]]))
        XCTAssertEqual(result.group(.cursor)?.tokens, 1000)
        XCTAssertEqual(result.group(.cursor)?.ledgerTokens, 1000)
        XCTAssertEqual(result.group(.cursor)?.micros, 3000)
        XCTAssertEqual(result.group()?.tokens, 50)
    }

    // MARK: 3 — coverage ranges

    private let lastInstant = SyncJSON.limit

    private func coverageJSON(gaps: [SyncJSON] = [], pending: [SyncJSON] = [], firstT: SyncJSON = .null,
                              lastT: SyncJSON = .null) -> SyncJSON {
        .object([
            "schema": .int(1), "kind": .string("usage_legacy_coverage"), "id": .string("v1cov/\(UPF.producer)"),
            "subject": .string(UPF.subject), "via": .string(UPF.producer), "state": .string("gap"),
            "first_sequence": .int(1), "snapshot_sequence": .int(1), "imported_through": .int(1),
            "forwarded_through": .string("2026-12-23T04:00:00Z"), "pending": .array(pending), "first_t": firstT,
            "last_t": lastT, "fact_count": .int(firstT == .null && lastT == .null ? 0 : 1), "facts_digest": .string(In.factsDigest([])),
            "excluded": .object(["out_of_bounds": .int(0)]), "gaps": .array(gaps), "updated_at": .int(1)
        ])
    }

    /// § 4.9: `from` and `to` are Unix seconds, inclusive and exclusive, so a
    /// range with both ends is `from < to`, inside the timestamp domain of
    /// the canonical JSON integer domain.
    func testCoverageDecoderRejectsImpossibleRanges() {
        func range(_ from: Int64?, _ to: Int64?, _ reason: String? = nil) -> SyncJSON {
            var fields: [SyncJSONKey: SyncJSON] = ["from": from.map(SyncJSON.int) ?? .null, "to": to.map(SyncJSON.int) ?? .null]
            if let reason { fields["reason"] = .string(reason) }
            return .object(fields)
        }
        let first = "before_first_sequence"
        for good in [range(0, 1, "v1_stuck"), range(0, lastInstant, "v1_stuck"), range(-1, 100, "v1_stuck"),
                     range(-1, nil, "v1_stuck"), range(5, nil, "storage_limit"),
                     range(nil, 100, first), range(nil, nil, first)] {
            XCTAssertNotNil(In.coverage(coverageJSON(gaps: [good])), "\(good)")
        }
        for bad in [range(0, .min, "v1_stuck"), range(100, 100, "v1_stuck"), range(200, 100, "out_of_bounds"),
                    range(0, lastInstant + 1, "v1_stuck"),
                    range(.max, nil, "storage_limit"), range(nil, .min, first), range(nil, .max, first)] {
            XCTAssertNil(In.coverage(coverageJSON(gaps: [bad])), "\(bad)")
        }
        XCTAssertNotNil(In.coverage(coverageJSON(pending: [range(0, 3600)])))
        XCTAssertNotNil(In.coverage(coverageJSON(pending: [range(-3600, 3600)])))
        for bad in [ range(0, lastInstant + 1), range(.min, .max)] {
            XCTAssertNil(In.coverage(coverageJSON(pending: [bad])), "\(bad)")
        }
        XCTAssertNotNil(In.coverage(coverageJSON(firstT: .int(0), lastT: .int(lastInstant))))
        XCTAssertNil(In.coverage(coverageJSON(firstT: .int(lastInstant + 1))))
        XCTAssertNil(In.coverage(coverageJSON(lastT: .int(.max))))
    }

    /// One 100-token fact on 2026-12-20 under a `gap` coverage with `gaps`.
    private func withGap(_ from: Int64, _ to: Int64?, zone: String = "UTC",
                         line: UInt = #line) -> (state: UsageSummaryState?, partial: Bool?) {
        let facts = [UPF.fact("a", t: h11, input: 100)]
        let coverage = UPF.coverage(facts, state: "gap", gaps: [In.Gap(from: from, to: to, reason: "v1_stuck")])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                                       feeds: [UPF.feed(facts, coverage: coverage)], subjects: [UPF.revision(zone: zone)]),
                             line: line)
        // The fact's day is 2026-12-21 in a zone far enough east.
        let group = result.days.first { $0.subject == nil }
        XCTAssertEqual(group?.tokens, 100, line: line)
        return (result.state(UPF.subject), group?.partial)
    }

    /// Ranges built as values skip the decoder. A range `[from, to)` marks
    /// the valid day labels it touches (1970-01-01 through 9999-12-30), and
    /// one with `to <= from` holds no instant, so it touches none.
    func testRangesBuiltAsValuesNeverTrap() {
        for (from, to) in [(0, Int64.min), (.min, .min), (.max, .max), (.max, .min), (h11, h11), (.max, nil),
                           (.max - 1, .max), (.min, .min + 1)] as [(Int64, Int64?)] {
            let empty = withGap(from, to)
            XCTAssertEqual(empty.state?.gaps, [], "\(from) \(String(describing: to))")
            XCTAssertNil(empty.state?.partialFrom, "\(from) \(String(describing: to))")
            XCTAssertEqual(empty.partial, false, "\(from) \(String(describing: to))")
        }
        let early = withGap(.min, UPF.at("2026-12-20T00"))
        XCTAssertEqual(early.state?.gaps, [.init(first: "1970-01-01", last: "2026-12-19")])
        XCTAssertEqual(early.partial, false)
        let open = withGap(.min, nil)
        XCTAssertEqual(open.state?.partialFrom, "1970-01-01")
        XCTAssertEqual(open.state?.gaps, [])
        XCTAssertEqual(open.partial, true)
        let late = withGap(253_402_128_000, .max)
        XCTAssertEqual(late.state?.gaps, [.init(first: "9999-12-30", last: "9999-12-30")])
        XCTAssertEqual(late.partial, false)
    }

    /// The first and last instants of the domain, in zones whose local day
    /// there is not a valid label: `[0, 86400)` in Los Angeles is 1969-12-31
    /// 16:00 to 1970-01-01 16:00, and the domain's last second in Kiritimati
    /// is already 9999-12-31.
    func testRangeAtTheEdgeOfTheDomainMarksValidLabelsOnly() {
        XCTAssertEqual(withGap(0, 86_400, zone: "America/Los_Angeles").state?.gaps,
                       [.init(first: "1970-01-01", last: "1970-01-01")])
        XCTAssertEqual(withGap(lastInstant - 1, lastInstant, zone: "Pacific/Kiritimati").state?.gaps, [])
    }

    /// East of UTC a bound past the domain clamps into year 10000, a label
    /// one character longer that must still order after every valid one.
    func testBoundPastTheDomainEastOfUTCStillOrdersLast() {
        let zone = "Pacific/Kiritimati"
        XCTAssertEqual(withGap(253_402_128_000, .max, zone: zone).state?.gaps,
                       [.init(first: "9999-12-30", last: "9999-12-30")])
        XCTAssertEqual(withGap(.max - 1, .max, zone: zone).state?.gaps, [])
        let open = withGap(.max, nil, zone: zone)
        XCTAssertNil(open.state?.partialFrom)
        XCTAssertEqual(open.state?.gaps, [])
    }

    /// The open range of an importing coverage starts at `forwarded_through`,
    /// a value here too.
    func testOpenRangeFromAnyForwardedThroughNeverTraps() {
        let facts = [UPF.fact("a", t: h11, input: 100)]
        for (forwarded, from) in [(Int64.min, "1970-01-01"), (.max, nil)] as [(Int64, String?)] {
            let coverage = UPF.coverage(facts, state: "backfilling", forwarded: forwarded)
            let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                                           feeds: [UPF.feed(facts, coverage: coverage)], subjects: [UPF.revision()]))
            XCTAssertEqual(result.state(UPF.subject)?.partialFrom, from)
            XCTAssertEqual(result.group()?.partial, from != nil)
        }
    }
}
