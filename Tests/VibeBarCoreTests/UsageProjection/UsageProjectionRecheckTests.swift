@testable import VibeBarCore
import XCTest

/// Fixtures for the five defects the stage-2 re-reviews agreed on, and the
/// rulings on them (R1–R5). Every expected value is written by hand from
/// `docs/device-sync-usage-summary.md` § 4.5 and § 9.2 and the rulings, not
/// taken from a run. `project` also runs every arrival-order variant and the
/// reference reconciler.
final class UsageProjectionRecheckTests: UsageProjectionTestCase {
    private let h10 = UPF.at("2026-12-20T10")
    private let h11 = UPF.at("2026-12-20T11")
    private let h = UPF.at("2026-12-20T12")
    private let h13 = UPF.at("2026-12-20T13")

    private var legacyDevices: [In.Device] { [UPF.full(UPF.macA), UPF.full(UPF.macB)] }

    private func copy(_ owner: String = UPF.w1, t: Int64, tokens: Int64, id: String, position: Int64 = 0) -> In.Event {
        UPF.event(owner, id: id, t: t, tokens: tokens, cost: tokens * 10, position: position)
    }

    private func state(_ subject: String, link: String, handoffs: [String] = []) -> UsageSummaryState {
        UsageSummaryState(subject: subject, revision: nil, handoffs: handoffs, link: link, writers: [UPF.w1],
                          requestDetail: link == "bound" ? "partial" : "none")
    }

    /// 50 unpriced tokens of `producer2`'s subject at 11:00 on 2026-12-20.
    private var producer2Fact: In.LegacyFact {
        In.legacyFact(UPF.factJSON(lid: In.legacyID(workspace: UPF.workspace, producer: UPF.producer2, eventKey: "p2"),
                                   t: h11, input: 50),
                      tool: "codex", hour: h11)!
    }

    // MARK: R1 — a null ledger is not accumulated

    /// macA has cost coverage and a 10-token row but no token coverage, so
    /// the group's `ledger_tokens` is null (§ 4.5) and macB's and macC's
    /// ledger rows (`Int64.max` and 1) are not accumulated: no overflow.
    /// Custom scope, so no device record of macB's is written.
    func testR1NullLedgerRowsAreNotAccumulated() {
        let costOnly = In.Full(costCoverage: true, tokenCoverage: false, costDays: [UPF.cost(tokens: 10, micros: 100)])
        func tokensOnly(_ tokens: Int64) -> In.Full {
            In.Full(costCoverage: false, tokenCoverage: true, tokenDays: [UPF.ledger(tokens: tokens)])
        }
        let devices = [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC)]
        let full = [UPF.macA: costOnly, UPF.macB: tokensOnly(.max), UPF.macC: tokensOnly(1)]
        let result = project(UPF.input(devices: devices, full: full, scope: .custom([UPF.macA, UPF.macB, UPF.macC])))
        XCTAssertEqual(result.group()?.tokens, 10)
        XCTAssertEqual(result.group()?.micros, 100)
        XCTAssertNil(result.group()?.ledgerTokens)

        // The group scope also writes macB's own device record, whose ledger
        // is not null and holds `Int64.max`: that record fails, not the group.
        guard case let .failure(.amountOverflow(id)) = UsageProjection.run(UPF.input(devices: devices, full: full)) else {
            return XCTFail("expected amountOverflow in the group scope")
        }
        XCTAssertEqual(id, "day/d/\(UPF.macB)/codex/\(UPF.day)")
    }

    // MARK: R2 — the least offending record id

    /// One full device with a cost row past `SyncCostAuthority.limit`: both
    /// its device record and the group record are over the limit, and the
    /// failure names the least id in UTF-8 order, `day/d/...` before
    /// `day/g/-/...`.
    func testR2OverLimitNamesTheLeastOffendingRecord() {
        let full = In.Full(costCoverage: true, tokenCoverage: true,
                           costDays: [UPF.cost(tokens: SyncCostAuthority.limit + 1, micros: 0)])
        let result = UsageProjection.run(UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: full]))
        guard case let .failure(.amountOverflow(id)) = result else { return XCTFail("expected amountOverflow, got \(result)") }
        XCTAssertEqual(id, "day/d/\(UPF.macA)/codex/\(UPF.day)")
    }

    // MARK: R3 — a marker-less lost writer starts at its first countable event

    /// w1 is `confirm_again` for S and has no marker. Its only event on
    /// 2026-12-19 carries a `via` (not countable); its first countable event
    /// is on 2026-12-20, so S is partial from 2026-12-20. v1 unbounded: 130.
    func testR3MarkerlessLostWriterStartsAtItsFirstCountableEvent() {
        var forwarded = copy(t: UPF.at("2026-12-19T10"), tokens: 3, id: "w-via")
        forwarded.via = UPF.producer
        let events = [UPF.w1: [forwarded, copy(t: h10, tokens: 9, id: "w-1", position: 1)]]
        let facts = [UPF.fact("before", t: h11, input: 100), UPF.fact("after", t: UPF.at("2026-12-20T16"), input: 30)]
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], writers: events,
                                       feeds: [UPF.feed(facts)], subjects: [UPF.revision()],
                                       reference: In.Reference(states: [state(UPF.subject, link: "confirm_again")])))
        XCTAssertEqual(result.state(UPF.w1)?.link, "confirm_again")
        XCTAssertEqual(result.state(UPF.subject)?.link, "confirm_again")
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertNil(result.group(.codex, "2026-12-19"))
        XCTAssertEqual(result.group()?.tokens, 130)
        XCTAssertEqual(result.group()?.partial, true)
    }

    // MARK: R4 — L2 on the lost decision's own via

    /// w1 has no marker; its bind on `producer2` (S2) is unreadable, and both
    /// `producer` (smaller) and `producer2` hold a valid reject for it, at
    /// 10:00 and 12:00. L2: the lost decision belongs to `producer2`, so its
    /// reject decides — w1 counts from 12:00, so its 9 tokens at 11:00 do
    /// not count, and its handoffs are that reject. Group: 100 + 50.
    func testR4LostDecisionsOwnViaRejectDecides() {
        let low = UPF.handoff(writer: UPF.w1, hour: h10, binding: "reject")
        let high = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject", via: UPF.producer2)
        let gone = String(repeating: "Z", count: 43)
        let reference = In.Reference(states: [state(UPF.subject2, link: "bound", handoffs: [gone])])
        let result = project(UPF.input(
            devices: legacyDevices + [UPF.writer(UPF.w1)], writers: [UPF.w1: [copy(t: h11, tokens: 9, id: "w-1")]],
            feeds: [UPF.feed([UPF.fact("low", t: h11, input: 100)]),
                    UPF.feed([producer2Fact], subject: UPF.subject2, via: UPF.producer2)],
            subjects: [UPF.revision(), UPF.revision(producer: UPF.producer2)], handoffs: [low, high],
            reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w1)?.handoffs, [high.digest])
        XCTAssertEqual(result.state(UPF.subject2)?.writers, [UPF.w1])
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.group()?.tokens, 150)
        XCTAssertEqual(result.group()?.partial, false)
    }

    // MARK: R5 — L3 independent of legacy sharing

    /// A valid reject for w1 at 12:00, no marker, and S's sharing withdrawn:
    /// w1 is still `rejected` and counts only from 12:00 (9 of 9 + 9).
    func testR5RejectOutlivesWithdrawnSharing() {
        let root = UPF.revision()
        let withdraw = UPF.revision(revision: 2, previous: root.digest, sharing: false)
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let events = [UPF.w1: [copy(t: h11, tokens: 9, id: "w-0"), copy(t: h13, tokens: 9, id: "w-1", position: 1)]]
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], writers: events,
                                       subjects: [root, withdraw], handoffs: [reject]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w1)?.handoffs, [reject.digest])
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.group()?.tokens, 9)
    }

    /// Rejects on two vias nobody shares (no subject revision at all), no
    /// marker: the smallest via, `producer`, decides — from 12:00 (9), not
    /// `producer2`'s 10:00 (18).
    func testR5SmallestViaRejectDecidesWithoutSharing() {
        let first = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let second = UPF.handoff(writer: UPF.w1, hour: h10, binding: "reject", via: UPF.producer2)
        let events = [UPF.w1: [copy(t: h11, tokens: 9, id: "w-0"), copy(t: h13, tokens: 9, id: "w-1", position: 1)]]
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], writers: events,
                                       handoffs: [first, second]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w1)?.handoffs, [first.digest])
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.group()?.tokens, 9)
    }
}
