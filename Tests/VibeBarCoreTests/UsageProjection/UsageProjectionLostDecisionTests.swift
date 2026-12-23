@testable import VibeBarCore
import XCTest

/// Fixtures for the rulings on lost decisions and rejected writers (L1–L5)
/// and the three inputs N1–N3 where the calculator and the reference
/// reconciler disagreed. Every expected value is written by hand from
/// `docs/device-sync-usage-summary.md` § 9.2–9.3 and the rulings, not taken
/// from a run. `project` also runs every arrival-order variant and the
/// reference reconciler.
final class UsageProjectionLostDecisionTests: UsageProjectionTestCase {
    private let h = UPF.at("2026-12-20T12")
    private let h2 = UPF.at("2026-12-20T15")
    private let h3 = UPF.at("2026-12-20T18")

    private var legacyDevices: [In.Device] { [UPF.full(UPF.macA), UPF.full(UPF.macB)] }

    /// 100 tokens at 11:00 and 30 at 16:00 on 2026-12-20, both unpriced.
    private func legacyFacts() -> [In.LegacyFact] {
        [UPF.fact("before", t: UPF.at("2026-12-20T11"), input: 100), UPF.fact("after", t: UPF.at("2026-12-20T16"), input: 30)]
    }

    private func marker(_ hour: Int64, via: String = UPF.producer) -> In.Marker { .init(via: via, hour: hour) }

    private func copy(_ owner: String, t: Int64, tokens: Int64, id: String, position: Int64 = 0) -> In.Event {
        UPF.event(owner, id: id, t: t, tokens: tokens, cost: tokens * 10, position: position)
    }

    /// w1: 5 tokens at 10:00, before `h`, and 9 tokens at 12:01.
    private var w1Events: [String: [In.Event]] {
        [UPF.w1: [copy(UPF.w1, t: UPF.at("2026-12-20T10"), tokens: 5, id: "w-0"),
                  copy(UPF.w1, t: h + 60, tokens: 9, id: "w-1", position: 1)]]
    }

    private func linked(_ writers: [In.Device], events: [String: [In.Event]], handoffs: [In.HandoffRecord] = [],
                        reference: In.Reference = .empty) -> In {
        UPF.input(devices: legacyDevices + writers, writers: events, feeds: [UPF.feed(legacyFacts())],
                  subjects: [UPF.revision()], handoffs: handoffs, reference: reference)
    }

    private func referenceState(_ subject: String = UPF.subject, link: String, writers: [String] = [UPF.w1],
                                handoffs: [In.HandoffRecord] = []) -> UsageSummaryState {
        UsageSummaryState(subject: subject, revision: nil, handoffs: handoffs.map(\.digest), link: link, writers: writers,
                          requestDetail: link == "bound" ? "partial" : "none")
    }

    // MARK: N1 (L1)

    /// The reference result held w1 as `confirm_again` for S (via
    /// `producer`), but w1's marker now names `producer2`, which nobody
    /// shares. L1: the marker decides, so w1 is `own` from its marker hour
    /// (9 tokens; the 5 before 12:00 do not count) and S is not held: v1
    /// unbounded, 100 + 30.
    func testN1LostDecisionYieldsToAMarkerOnAnotherVia() {
        let reference = In.Reference(states: [referenceState(link: "confirm_again")])
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h, via: UPF.producer2))], events: w1Events,
                                    reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "own")
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.device(UPF.w1)?.micros, 90)
        XCTAssertEqual(result.state(UPF.subject)?.link, "none")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [])
        XCTAssertNil(result.state(UPF.subject)?.partialFrom)
        XCTAssertEqual(result.group()?.tokens, 139)
        XCTAssertEqual(result.group()?.partial, false)
    }

    /// The same lost decision with the marker still on S's via holds w1.
    func testL1LostDecisionHoldsWhileTheMarkerNamesItsVia() {
        let reference = In.Reference(states: [referenceState(link: "confirm_again")])
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))], events: w1Events, reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "confirm_again")
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.state(UPF.subject)?.link, "confirm_again")
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.group()?.tokens, 130)
        XCTAssertEqual(result.group()?.partial, true)
    }

    // MARK: N2 (L2)

    /// Round 1: w1 bound by X at 12:00 (100 + 9). Round 2: w1 removed its
    /// marker, X is unreadable and a valid reject for w1 at 12:00 is
    /// present, with no conflict. L2: the readable reject wins over the lost
    /// bind, so w1 is `rejected` and counts as its own device from 12:00
    /// (9); v1 is unbounded (130).
    func testN2ReadableRejectWinsOverALostBind() {
        let bind = UPF.handoff(writer: UPF.w1, hour: h)
        let bound = project(linked([UPF.writer(UPF.w1, marker: marker(h))], events: w1Events, handoffs: [bind]))
        XCTAssertEqual(bound.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(bound.group()?.tokens, 109)
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let result = project(linked([UPF.writer(UPF.w1)], events: w1Events, handoffs: [reject],
                                    reference: UPF.published(bound)))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w1)?.handoffs, [reject.digest])
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.state(UPF.subject)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1])
        XCTAssertNil(result.state(UPF.subject)?.partialFrom)
        XCTAssertEqual(result.group()?.tokens, 139)
        XCTAssertEqual(result.group()?.partial, false)
    }

    /// The same with the marker kept: still `rejected` from 12:00.
    func testL2ReadableRejectWinsWithTheMarkerKept() {
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let gone = String(repeating: "Z", count: 43)
        let reference = In.Reference(states: [UsageSummaryState(subject: UPF.subject, revision: nil, handoffs: [gone],
                                                                link: "bound", writers: [UPF.w1], requestDetail: "partial")])
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))], events: w1Events, handoffs: [reject],
                                    reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.group()?.tokens, 139)
    }

    // MARK: N3 (L3, in conflict)

    /// The reference applied {r1: w1 reject at 12:00, r2: w2 bind at
    /// 15:00}; a new bind r3 from w3 at 18:00 puts the via in conflict. The
    /// kept set {r1, r2} is coherent with a bind (§ 9.3 (a)): v1 bounded at
    /// 15:00 (100), w2 bound from 15:00 (4), w3 held, and w1 — no marker —
    /// rejected, counted as its own device from r1's hour (6; the 7 at 11:59
    /// do not count). Partial from the earliest conflict hour.
    func testN3RejectedWriterWithoutMarkerInAConflict() {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let r2 = UPF.handoff(writer: UPF.w2, hour: h2)
        let r3 = UPF.handoff(writer: UPF.w3, hour: h3)
        let writers = [UPF.writer(UPF.w1), UPF.writer(UPF.w2, marker: marker(h2)), UPF.writer(UPF.w3, marker: marker(h3))]
        let events = [UPF.w1: [copy(UPF.w1, t: h - 60, tokens: 7, id: "w1-0"),
                               copy(UPF.w1, t: h + 60, tokens: 6, id: "w1-1", position: 1)],
                      UPF.w2: [copy(UPF.w2, t: h2 - 60, tokens: 5, id: "w2-0"),
                               copy(UPF.w2, t: h2 + 60, tokens: 4, id: "w2-1", position: 1)],
                      UPF.w3: [copy(UPF.w3, t: h3 + 60, tokens: 3, id: "w3-1")]]
        let reference = In.Reference(states: [referenceState(link: "bound", writers: [UPF.w2], handoffs: [r1, r2])])
        let result = project(linked(writers, events: events, handoffs: [r1, r2, r3], reference: reference))
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1, UPF.w2, UPF.w3])
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [r1.digest, r2.digest].sorted())
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w2)?.link, "bound")
        XCTAssertEqual(result.state(UPF.w3)?.link, "conflict")
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 6)
        XCTAssertNil(result.device(UPF.w3))
        XCTAssertEqual(result.group()?.tokens, 110)
        XCTAssertEqual(result.group()?.micros, 100)
        XCTAssertEqual(result.group()?.partial, true)
    }

    // MARK: L3 (no conflict, no marker)

    /// A valid reject for w1 at 12:00, no conflict, and w1 carries no
    /// marker: it is `rejected` and counts from the reject's hour (9, not
    /// 5 + 9); v1 unbounded (130).
    func testL3RejectedWriterWithoutMarkerCountsFromTheRejectHour() {
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let result = project(linked([UPF.writer(UPF.w1)], events: w1Events, handoffs: [reject]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w1)?.handoffs, [reject.digest])
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.state(UPF.subject)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1])
        XCTAssertEqual(result.group()?.tokens, 139)
        XCTAssertEqual(result.group()?.partial, false)
    }

    /// L3 with a marker whose hour differs from the reject's: the reject
    /// record's hour decides (12:00), not the marker's (10:00).
    func testL3RejectHourWinsOverTheMarkerHour() {
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(UPF.at("2026-12-20T10")))], events: w1Events,
                                    handoffs: [reject]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.group()?.tokens, 139)
    }

    // MARK: L4

    /// Revision 3 of S by macA names a revision 2 that exists only as a
    /// writer's copy (no full owner): S's parent is unknown, so S is an
    /// orphan and its sharing pauses (§ 4.6).
    func testL4ParentOnlyFromANonFullOwnerIsAnOrphan() {
        let root = UPF.revision()
        let renamed = UPF.revision(owner: UPF.w1, revision: 2, previous: root.digest, importer: UPF.macA, name: "Renamed")
        let child = UPF.revision(revision: 3, previous: renamed.digest, name: "Renamed", sharing: false)
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], feeds: [UPF.feed(legacyFacts())],
                                       subjects: [root, renamed, child]))
        XCTAssertEqual(result.state(UPF.subject)?.revision, .init(number: 1, digest: root.digest))
        XCTAssertEqual(result.state(UPF.subject)?.history, "withdrawn")
        XCTAssertEqual(result.state(UPF.subject)?.historyReason, "sharing_paused")
        XCTAssertNil(result.group())
    }

    /// The parent exists as a full Mac's copy, but not a valid one: a legacy
    /// rename by a Mac that is not the importer. Still an orphan.
    func testL4ParentOnlyAsAnInvalidFullCopyIsAnOrphan() {
        let root = UPF.revision()
        let renamed = UPF.revision(owner: UPF.macB, revision: 2, previous: root.digest, importer: UPF.macA, name: "Renamed")
        let child = UPF.revision(revision: 3, previous: renamed.digest, name: "Renamed", sharing: false)
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(legacyFacts())],
                                       subjects: [root, renamed, child]))
        XCTAssertEqual(result.state(UPF.subject)?.revision, .init(number: 1, digest: root.digest))
        XCTAssertEqual(result.state(UPF.subject)?.history, "withdrawn")
        XCTAssertEqual(result.state(UPF.subject)?.historyReason, "sharing_paused")
        XCTAssertNil(result.group())
    }

    /// Control: with a valid full copy of the parent the child is no orphan.
    func testL4ValidParentIsKnown() {
        let root = UPF.revision()
        let renamed = UPF.revision(revision: 2, previous: root.digest, name: "Renamed")
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(legacyFacts())],
                                       subjects: [root, renamed]))
        XCTAssertEqual(result.state(UPF.subject)?.revision, .init(number: 2, digest: renamed.digest))
        XCTAssertEqual(result.state(UPF.subject)?.history, "complete")
        XCTAssertEqual(result.group()?.tokens, 130)
    }

    // MARK: L5

    /// w1 is lost in two shared subjects. L5: the one with the smallest
    /// `via` (UTF-8 bytes) holds it, whatever order the subject ids take.
    func testL5LostInTwoSubjectsUsesTheSmallestVia() {
        // A producer pair whose subject ids sort the other way round, so the
        // smallest subject is not the smallest via.
        let low = UPF.producer
        let high = "1e000000-0000-4000-8000-000000000007"
        XCTAssertTrue(low.utf8.lexicographicallyPrecedes(high.utf8))
        let lowSubject = In.subjectID(workspace: UPF.workspace, producer: low)
        let highSubject = In.subjectID(workspace: UPF.workspace, producer: high)
        XCTAssertTrue(highSubject.utf8.lexicographicallyPrecedes(lowSubject.utf8),
                      "fixture needs the high via's subject to sort first")
        let lowFacts = [UPF.fact("low", t: UPF.at("2026-12-20T11"), input: 100)]
        let highFact = In.legacyFact(UPF.factJSON(lid: In.legacyID(workspace: UPF.workspace, producer: high, eventKey: "high"),
                                                  t: UPF.at("2026-12-20T11"), input: 50),
                                     tool: "codex", hour: UPF.at("2026-12-20T11"))!
        let reference = In.Reference(states: [referenceState(lowSubject, link: "confirm_again"),
                                              referenceState(highSubject, link: "confirm_again")])
        let result = project(UPF.input(
            devices: legacyDevices + [UPF.writer(UPF.w1)], writers: w1Events,
            feeds: [UPF.feed(lowFacts, subject: lowSubject, via: low), UPF.feed([highFact], subject: highSubject, via: high)],
            subjects: [UPF.revision(producer: low), UPF.revision(producer: high)], reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "confirm_again")
        XCTAssertEqual(result.state(lowSubject)?.link, "confirm_again")
        XCTAssertEqual(result.state(lowSubject)?.writers, [UPF.w1])
        // Without a marker the hold starts at w1's first event, 2026-12-20.
        XCTAssertEqual(result.state(lowSubject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.state(highSubject)?.link, "none")
        XCTAssertNil(result.state(highSubject)?.partialFrom)
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.group()?.tokens, 150)
    }

    // MARK: Found by the extended generator

    /// G1: N3 with w1's marker on `producer2`, which nobody shares. A writer
    /// taking part in a conflicted `via` is classified by the conflict
    /// whatever its marker says (§ 9.3); the kept set rejects w1, so it is
    /// `rejected` from r1's hour (L3), not `own`.
    func testG1RejectedConflictParticipantWithAMovedMarker() {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let r2 = UPF.handoff(writer: UPF.w2, hour: h2)
        let r3 = UPF.handoff(writer: UPF.w3, hour: h3)
        let writers = [UPF.writer(UPF.w1, marker: marker(h, via: UPF.producer2)), UPF.writer(UPF.w2, marker: marker(h2)),
                       UPF.writer(UPF.w3, marker: marker(h3))]
        let events = [UPF.w1: [copy(UPF.w1, t: h - 60, tokens: 7, id: "w1-0"),
                               copy(UPF.w1, t: h + 60, tokens: 6, id: "w1-1", position: 1)],
                      UPF.w2: [copy(UPF.w2, t: h2 + 60, tokens: 4, id: "w2-1")],
                      UPF.w3: [copy(UPF.w3, t: h3 + 60, tokens: 3, id: "w3-1")]]
        let reference = In.Reference(states: [referenceState(link: "bound", writers: [UPF.w2], handoffs: [r1, r2])])
        let result = project(linked(writers, events: events, handoffs: [r1, r2, r3], reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w1)?.handoffs, [r1.digest, r2.digest].sorted())
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 6)
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.group()?.tokens, 110)
    }

    /// G2: the applied reject for w1 is gone and w1's marker still names
    /// `producer`, where w2 holds a contract. L1: the lost decision holds w1
    /// as `confirm_again` (§ 9.2, lost decisions), not as the table's
    /// `conflict` row. v1 bounded at w2's 15:00 (100), w2 counted from
    /// 15:00 (4), w1 held, partial from w1's marker hour.
    func testG2LostDecisionAheadOfAnotherWritersContract() {
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let bind = UPF.handoff(writer: UPF.w2, hour: h2)
        let writers = [UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2))]
        let events = [UPF.w1: [copy(UPF.w1, t: h + 60, tokens: 9, id: "w1-1")],
                      UPF.w2: [copy(UPF.w2, t: h2 + 60, tokens: 4, id: "w2-1")]]
        let reference = In.Reference(states: [referenceState(link: "rejected", handoffs: [reject, bind])])
        let result = project(linked(writers, events: events, handoffs: [bind], reference: reference))
        XCTAssertEqual(result.state(UPF.w1)?.link, "confirm_again")
        XCTAssertEqual(result.state(UPF.w2)?.link, "bound")
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.state(UPF.subject)?.link, "confirm_again")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1])
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.group()?.tokens, 104)
        XCTAssertEqual(result.group()?.partial, true)
    }

    /// G3 (Q1): w1, bound, sent request "dup" twice; the copy at 13:00 on
    /// 2026-12-20 (position 1) outranks the one on 2026-12-21, which counts
    /// nowhere. History is unknown from 2026-12-20 on, but 2026-12-21 has no
    /// record, so none is written: no zero partial record.
    func testG3NoZeroPartialRecordForAnUncountedCopy() {
        let fact = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)
        let coverage = UPF.coverage([fact], state: "backfilling", forwarded: UPF.at("2026-12-20T00"))
        let events = [UPF.w1: [copy(UPF.w1, t: UPF.at("2026-12-21T13"), tokens: 9, id: "dup"),
                               copy(UPF.w1, t: UPF.at("2026-12-20T13"), tokens: 9, id: "dup", position: 1)]]
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1, marker: marker(h))], writers: events,
                                       feeds: [UPF.feed([fact], coverage: coverage)], subjects: [UPF.revision()],
                                       handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.group()?.tokens, 109)
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertEqual(result.device(UPF.subject)?.tokens, 109)
        XCTAssertNil(result.group(.codex, "2026-12-21"))
        XCTAssertNil(result.device(UPF.subject, .codex, "2026-12-21"))
    }
}
