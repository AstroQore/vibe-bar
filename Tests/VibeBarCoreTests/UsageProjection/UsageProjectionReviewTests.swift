@testable import VibeBarCore
import XCTest

/// Fixtures for the stage-2 review findings C1–C13 and the rulings on
/// partial days (Q1) and a legacy state's zone (Q2). Every expected value is
/// written by hand from `docs/device-sync-usage-summary.md` and the rulings,
/// not taken from a run. `project` also runs every arrival-order variant and
/// the reference reconciler.
final class UsageProjectionReviewTests: UsageProjectionTestCase {
    private let t10 = UPF.at("2026-12-20T10")
    private let h = UPF.at("2026-12-20T12")
    private let h2 = UPF.at("2026-12-20T15")
    private let h3 = UPF.at("2026-12-20T18")
    private let frozenDay = "2025-11-20"
    private let fact20 = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)

    private var legacyDevices: [In.Device] { [UPF.full(UPF.macA), UPF.full(UPF.macB)] }

    /// 100 tokens at 11:00 and 30 at 16:00 on 2026-12-20, both unpriced.
    private func legacyFacts() -> [In.LegacyFact] {
        [UPF.fact("before", t: UPF.at("2026-12-20T11"), input: 100), UPF.fact("after", t: UPF.at("2026-12-20T16"), input: 30)]
    }

    private func linked(_ writers: [In.Device], events: [String: [In.Event]] = [:], handoffs: [In.HandoffRecord] = [],
                        subjects: [In.SubjectRevision]? = nil, reference: In.Reference = .empty,
                        facts: [In.LegacyFact]? = nil) -> In {
        UPF.input(devices: legacyDevices + writers, writers: events, feeds: [UPF.feed(facts ?? legacyFacts())],
                  subjects: subjects ?? [UPF.revision()], handoffs: handoffs, reference: reference)
    }

    private func marker(_ hour: Int64, via: String = UPF.producer) -> In.Marker { .init(via: via, hour: hour) }

    private func applied(_ records: [In.HandoffRecord], writers: [String] = [UPF.w1]) -> In.Reference {
        In.Reference(states: [UsageSummaryState(subject: UPF.subject, revision: nil, handoffs: records.map(\.digest),
                                                link: "bound", writers: writers, requestDetail: "partial")])
    }

    private func writerCopy(_ owner: String = UPF.w1, t: Int64? = nil, tokens: Int64 = 40, id: String? = "req-1",
                            tool: ToolType = .codex, harness: String = "codex", cost: Int64? = 400,
                            model: String = "model-a", position: Int64 = 0) -> In.Event {
        UPF.event(owner, id: id, t: t ?? t10, tokens: tokens, cost: cost, position: position, model: model, tool: tool,
                  harness: harness)
    }

    private func frozenLegacy(_ facts: [In.LegacyFact], subjects: [In.SubjectRevision]? = nil,
                              reference: In.Reference = .empty) -> In {
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: 50, micros: 500)],
                           tokenDays: [UPF.ledger(frozenDay, tokens: 50)])
        return UPF.input(devices: legacyDevices, full: [UPF.macA: full], feeds: [UPF.feed(facts)],
                         subjects: subjects ?? [UPF.revision()], reference: reference)
    }

    // MARK: C1

    /// The active price table moves between the legacy facts' pricing and the
    /// writer events' pricing. One run must never mix two tables: it fails
    /// with `pricingMismatch` instead of publishing 1 USD + 2 USD.
    func testC1PriceTableMovingDuringARunFails() {
        let base = PricingHardcoded.fallback
        func table(rate: Double, version: Int) -> PricingDataSet {
            var codex = base.providers.codex.models
            codex["rate-test"] = .init(input: rate, output: rate, cacheRead: nil)
            return PricingDataSet(schemaVersion: base.schemaVersion, updatedAt: "rate-test", calculationVersion: version,
                                  providers: .init(codex: .init(displayName: base.providers.codex.displayName, models: codex),
                                                   claude: base.providers.claude, gemini: base.providers.gemini,
                                                   grok: base.providers.grok, antigravity: base.providers.antigravity,
                                                   muse: base.providers.muse, mistral: base.providers.mistral,
                                                   cognition: base.providers.cognition))
        }
        defer {
            PricingResolver.testOverride = nil
            UsageProjection.afterLegacyPricingForTesting = nil
        }
        PricingResolver.testOverride = table(rate: 1e-6, version: base.calculationVersion)
        let fact = UPF.fact("priced", t: UPF.at("2026-12-20T03"), model: "rate-test", input: 1_000_000)
        let event = UPF.event(UPF.w1, id: "w-1", t: UPF.at("2026-12-20T04"), tokens: 1_000_000, model: "rate-test")
        let input = UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], writers: [UPF.w1: [event]],
                              feeds: [UPF.feed([fact])], subjects: [UPF.revision()])
        guard case let .success(steady) = UsageProjection.run(input) else { return XCTFail("steady run failed") }
        // 1,000,000 tokens at 1 USD per million, twice.
        XCTAssertEqual(steady.group()?.micros, 2_000_000)
        UsageProjection.afterLegacyPricingForTesting = {
            PricingResolver.testOverride = table(rate: 2e-6, version: base.calculationVersion + 1)
        }
        let moved = UsageProjection.run(input)
        guard case .failure(.pricingMismatch) = moved else {
            let micros = (try? moved.get())?.group()?.micros
            return XCTFail("expected pricingMismatch, got a result with group micros \(String(describing: micros))")
        }
    }

    // MARK: C2

    /// A full device whose only Grok cost row is the xAI dashboard (`gx-*`)
    /// has none of its own requests in the cost baseline, so its copy is no
    /// cost candidate (§ 6 step 5): the writer's known cost counts and the
    /// dashboard adds only the 700 tokens it did not cover (step 7). The
    /// device has cost coverage, a Grok cost row and no token coverage, so
    /// `ledger_tokens` is null (§ 4.5) in the group and its device view.
    func testC2DashboardRowAloneIsNoCostCandidate() {
        let dashboard = UPF.cost(tool: .grok, tokens: 1000, micros: 0, models: [("Grok Build", 1000, 0)],
                                 account: "gx-ws1-Grok-Build")
        let fullCopy = UPF.event(UPF.macA, id: "grok-1", t: t10, tokens: 300, basis: 0, sourceDay: UPF.day, tool: .grok,
                                 harness: "grokBuild")
        let result = project(UPF.input(
            devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
            full: [UPF.macA: In.Full(costCoverage: true, tokenCoverage: false, costDays: [dashboard], events: [fullCopy])],
            writers: [UPF.w1: [writerCopy(tokens: 300, id: "grok-1", tool: .grok, harness: "grokBuild", cost: 3000)]]))
        let group = result.group(.grok)
        XCTAssertEqual(group?.tokens, 1000)
        XCTAssertEqual(group?.micros, 3000)
        XCTAssertNil(group?.ledgerTokens)
        XCTAssertEqual(group?.unpricedTokens, 0)
        XCTAssertEqual(group?.models, [.init(name: "model-a", tokens: 300, micros: 3000),
                                       .init(name: "Grok Build", tokens: 700, micros: 0)])
        XCTAssertEqual(group?.sources, ["full_snapshot", "writer_hour"])
        let device = result.device(UPF.macA, .grok)
        XCTAssertEqual(device?.tokens, 1000)
        XCTAssertEqual(device?.micros, 0)
        XCTAssertNil(device?.ledgerTokens)
        XCTAssertEqual(result.device(UPF.w1, .grok)?.tokens, 300)
        XCTAssertEqual(result.device(UPF.w1, .grok)?.micros, 3000)
    }

    // MARK: C3

    /// § 9.2: a lost decision is not recovered automatically. The writer
    /// stays `confirm_again` on every following run until the user confirms
    /// again, even when the result that first said so is the reference.
    func testC3ConfirmAgainSurvivesItsOwnResult() {
        let writer = UPF.writer(UPF.w1, marker: marker(h))
        let events = [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]]
        let bind = UPF.handoff(writer: UPF.w1, hour: h)
        let bound = project(linked([writer], events: events, handoffs: [bind]))
        XCTAssertEqual(bound.group()?.tokens, 109)
        let lost = project(linked([writer], events: events, reference: UPF.published(bound)))
        XCTAssertEqual(lost.state(UPF.w1)?.link, "confirm_again")
        // No contract is readable: v1 unbounded (100 + 30), the writer held.
        XCTAssertEqual(lost.group()?.tokens, 130)
        var previous = lost
        for round in 2...3 {
            let next = project(linked([writer], events: events, reference: UPF.published(previous)))
            XCTAssertEqual(next.state(UPF.w1)?.link, "confirm_again", "round \(round)")
            XCTAssertEqual(next.state(UPF.subject)?.link, "confirm_again", "round \(round)")
            XCTAssertEqual(next.state(UPF.subject)?.writers, [UPF.w1], "round \(round)")
            XCTAssertEqual(next.state(UPF.subject)?.partialFrom, "2026-12-20", "round \(round)")
            XCTAssertEqual(next.group()?.tokens, 130, "round \(round)")
            XCTAssertEqual(next.group()?.partial, true, "round \(round)")
            XCTAssertNil(next.device(UPF.w1), "round \(round)")
            previous = next
        }
        let confirmed = UPF.handoff(writer: UPF.w1, hour: h, markerHead: 2)
        let rebound = project(linked([writer], events: events, handoffs: [confirmed], reference: UPF.published(previous)))
        XCTAssertEqual(rebound.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(rebound.group()?.tokens, 109)
    }

    /// The bound writer removed its marker while the bind was in force (it
    /// may, § 9.2), then the bind became unreadable. The lost decision holds
    /// the writer; it is never counted as an unmarked writer of its own.
    func testC3LostBindAfterTheMarkerWasRemovedHolds() {
        let events = [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]]
        let bound = project(linked([UPF.writer(UPF.w1, marker: marker(h))], events: events,
                                   handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        let lost = project(linked([UPF.writer(UPF.w1)], events: events, reference: UPF.published(bound)))
        XCTAssertEqual(lost.state(UPF.w1)?.link, "confirm_again")
        XCTAssertNil(lost.device(UPF.w1))
        XCTAssertFalse(lost.writerRevisionDrafts.contains { $0.subject == UPF.w1 })
        XCTAssertEqual(lost.group()?.tokens, 130)
        XCTAssertEqual(lost.group()?.partial, true)
    }

    // MARK: C4

    /// § 9.3 (c): two binds, nothing applied. Both writers in the conflict
    /// are held and v1 is bounded at the earliest disputed bind hour (12:00),
    /// so only the 100 tokens before it count, even though w1 has since
    /// removed its marker.
    func testC4ConflictParticipantWithoutMarkerStaysHeld() {
        let result = project(linked([UPF.writer(UPF.w1), UPF.writer(UPF.w2, marker: marker(h2))],
                                    events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h), UPF.handoff(writer: UPF.w2, hour: h2)]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.micros, 0)
        XCTAssertEqual(result.state(UPF.w1)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.w2)?.link, "conflict")
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertFalse(result.writerRevisionDrafts.contains { $0.subject == UPF.w1 })
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1, UPF.w2])
    }

    // MARK: C5

    private func withdrawnCarry(day: String, inherited: Bool) -> UsageProjectionResult {
        let root = UPF.revision()
        let withdraw = UPF.revision(revision: 2, previous: root.digest, sharing: false)
        let models = [In.ModelRow(name: "model-a", tokens: 50, micros: 500)]
        let group = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: day, micros: 500, tokens: 57,
                                    ledgerTokens: 57, unpricedTokens: 7,
                                    models: models + [.init(name: "model-unpriced", tokens: 7, micros: 0)],
                                    sources: ["full_snapshot", "legacy_hour"])
        let subjectDay = UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: day, micros: 0, tokens: 7,
                                         ledgerTokens: 7, unpricedTokens: 7,
                                         models: [.init(name: "model-unpriced", tokens: 7, micros: 0)], sources: ["legacy_hour"])
        let macADay = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex, day: day, micros: 500, tokens: 50,
                                      ledgerTokens: 50, models: models, sources: ["full_snapshot"])
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(day, tokens: 50, micros: 500)],
                           tokenDays: [UPF.ledger(day, tokens: 50)])
        return project(UPF.input(devices: legacyDevices, full: [UPF.macA: full], subjects: [root, withdraw],
                                 reference: In.Reference(days: [group, subjectDay, macADay], inherited: inherited),
                                 term: inherited ? .init(startedAt: UPF.now, inheritanceVerified: true) : nil))
    }

    private func assertWithdrawn(_ record: UsageSummaryDay?, _ label: String, file: StaticString = #filePath,
                                 line: UInt = #line) {
        XCTAssertEqual(record?.final, "unavailable", label, file: file, line: line)
        XCTAssertEqual(record?.finalReason, "withdrawn", label, file: file, line: line)
        XCTAssertEqual(record?.tokens, 0, label, file: file, line: line)
        XCTAssertEqual(record?.micros, 0, label, file: file, line: line)
        XCTAssertEqual(record?.ledgerTokens, 0, label, file: file, line: line)
        XCTAssertEqual(record?.unpricedTokens, 0, label, file: file, line: line)
        XCTAssertEqual(record?.models, [], label, file: file, line: line)
        XCTAssertEqual(record?.partial, true, label, file: file, line: line)
    }

    /// § 6 step 12, withdrawal exception, on a late freeze: 2025-11-19 is
    /// late at `now` (R = 2025-11-18T12:00 ≥ its earliest instant
    /// 2025-11-18T10:00). The records last published for it still hold the
    /// withdrawn subject's 7 tokens; they are frozen unavailable, never as
    /// figures.
    func testC5LateFreezeHidesWithdrawnHistory() {
        let result = withdrawnCarry(day: "2025-11-19", inherited: false)
        assertWithdrawn(result.device(UPF.subject, .codex, "2025-11-19"), "subject")
        assertWithdrawn(result.group(.codex, "2025-11-19"), "group")
        XCTAssertEqual(result.device(UPF.macA, .codex, "2025-11-19")?.final, "frozen")
        XCTAssertEqual(result.device(UPF.macA, .codex, "2025-11-19")?.tokens, 50)
    }

    /// The same on the first run after a takeover: 2025-11-20 became final
    /// before the term began but was not final in the inherited result.
    func testC5InheritedFreezeHidesWithdrawnHistory() {
        let result = withdrawnCarry(day: frozenDay, inherited: true)
        assertWithdrawn(result.device(UPF.subject, .codex, frozenDay), "subject")
        assertWithdrawn(result.group(.codex, frozenDay), "group")
        XCTAssertEqual(result.device(UPF.macA, .codex, frozenDay)?.final, "frozen")
        XCTAssertEqual(result.device(UPF.macA, .codex, frozenDay)?.tokens, 50)
    }

    // MARK: C6

    /// § 6 step 12: a writer's counted events leaving a frozen day is a
    /// scope change. The writer became unavailable (A6), a known departure.
    /// Its detail expiring while it is still counted is not one.
    func testC6FrozenDayLosingAWriterIsScopeChange() {
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: 50, micros: 500)],
                           tokenDays: [UPF.ledger(frozenDay, tokens: 50)])
        let event = writerCopy(t: UPF.at("2025-11-20T10"), tokens: 20, id: "w-1", cost: 200)
        let first = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: full],
                                      writers: [UPF.w1: [event]]))
        XCTAssertEqual(first.group(.codex, frozenDay)?.tokens, 70)
        XCTAssertEqual(first.group(.codex, frozenDay)?.final, "frozen")
        let gone = In.Device(id: UPF.w1, kind: .writer, revoked: true, unavailable: true, timeZone: "UTC")
        let departed = project(UPF.input(devices: [UPF.full(UPF.macA), gone], full: [UPF.macA: full],
                                         writers: [UPF.w1: [event]], reference: UPF.published(first)))
        for (record, tokens) in [(departed.group(.codex, frozenDay), 70), (departed.device(UPF.w1, .codex, frozenDay), 20)] {
            XCTAssertEqual(record?.final, "regenerate")
            XCTAssertEqual(record?.finalReason, "scope_change")
            XCTAssertEqual(record?.tokens, Int64(tokens))
        }
        XCTAssertEqual(departed.device(UPF.macA, .codex, frozenDay)?.final, "frozen")
        XCTAssertNil(departed.device(UPF.macA, .codex, frozenDay)?.finalReason)

        let expired = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: full],
                                        reference: UPF.published(first), now: UPF.now + 3 * 86_400))
        XCTAssertEqual(expired.group(.codex, frozenDay)?.final, "frozen")
        XCTAssertNil(expired.group(.codex, frozenDay)?.finalReason)
        XCTAssertEqual(expired.device(UPF.w1, .codex, frozenDay)?.final, "frozen")
    }

    /// The applied bind of a frozen day becomes unreadable: the writer is
    /// held (`confirm_again`), so its counted events leave the day and the
    /// handoff decision covering it changed — a scope change, not frozen.
    func testC6FrozenDayLosingItsAppliedHandoffIsScopeChange() {
        let h0 = UPF.at("2025-11-20T05")
        let writer = UPF.writer(UPF.w1, marker: marker(h0))
        let events = [UPF.w1: [writerCopy(t: UPF.at("2025-11-20T10"), tokens: 5, id: "w-1", cost: 50)]]
        let facts = [UPF.fact("early", t: UPF.at("2025-11-20T03"), input: 7)]
        let bound = project(linked([writer], events: events, handoffs: [UPF.handoff(writer: UPF.w1, hour: h0)], facts: facts))
        XCTAssertEqual(bound.group(.codex, frozenDay)?.tokens, 12)
        XCTAssertEqual(bound.group(.codex, frozenDay)?.final, "frozen")
        let lost = project(linked([writer], events: events, reference: UPF.published(bound), facts: facts))
        XCTAssertEqual(lost.state(UPF.w1)?.link, "confirm_again")
        for record in [lost.group(.codex, frozenDay), lost.device(UPF.subject, .codex, frozenDay)] {
            XCTAssertEqual(record?.final, "regenerate")
            XCTAssertEqual(record?.finalReason, "scope_change")
            XCTAssertEqual(record?.tokens, 12)
        }
    }

    // MARK: C7

    /// Model identity is the UTF-8 byte sequence: two canonically equivalent
    /// spellings are two models, whatever order the events arrive in.
    func testC7ModelIdentityIsItsUTF8Bytes() {
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        let events = [writerCopy(t: t10, tokens: 10, id: "w-1", cost: 100, model: composed),
                      writerCopy(t: t10 + 60, tokens: 20, id: "w-2", cost: 200, model: decomposed, position: 1)]
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], writers: [UPF.w1: events]))
        for record in [result.group(), result.device(UPF.w1)] {
            XCTAssertEqual(record?.tokens, 30)
            XCTAssertEqual(record?.micros, 300)
            XCTAssertEqual(record?.models.map { Array($0.name.utf8) }, [Array(decomposed.utf8), Array(composed.utf8)])
            XCTAssertEqual(record?.models.map(\.tokens), [20, 10])
            XCTAssertEqual(record?.models.map(\.micros), [200, 100])
        }
    }

    // MARK: C8

    /// Value inputs bypass the wire bounds; a sum past `Int64` must come
    /// back as `amountOverflow` for the record, not trap. macA's own device
    /// record (`Int64.max` tokens, past the limit) offends too, and its id is
    /// the least in UTF-8 order, ahead of the group's.
    func testC8OverflowIsAFailureNotATrap() {
        func full(_ tokens: Int64) -> In.Full {
            In.Full(costCoverage: true, tokenCoverage: false, costDays: [UPF.cost(tokens: tokens, micros: 0)])
        }
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                              full: [UPF.macA: full(.max), UPF.macB: full(1)])
        guard case let .failure(.amountOverflow(id)) = UsageProjection.run(input) else {
            return XCTFail("expected amountOverflow")
        }
        XCTAssertEqual(id, "day/d/\(UPF.macA)/codex/\(UPF.day)")
    }

    /// A null `ledger_tokens` is not published, so its sum is not bounded:
    /// macA has cost coverage and a row but no token coverage; macB and macC
    /// carry ledger rows at the bound each.
    func testC8NullLedgerIsNotBounded() {
        let limit = SyncCostAuthority.limit
        let costOnly = In.Full(costCoverage: true, tokenCoverage: false, costDays: [UPF.cost(tokens: 10, micros: 100)])
        let tokensOnly = In.Full(costCoverage: false, tokenCoverage: true, tokenDays: [UPF.ledger(tokens: limit)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC)],
                                       full: [UPF.macA: costOnly, UPF.macB: tokensOnly, UPF.macC: tokensOnly]))
        XCTAssertEqual(result.group()?.tokens, 10)
        XCTAssertEqual(result.group()?.micros, 100)
        XCTAssertNil(result.group()?.ledgerTokens)
        XCTAssertEqual(result.device(UPF.macB)?.ledgerTokens, limit)
    }

    // MARK: C9

    /// § 9.2: a resolution gives every other writer whose records it names
    /// an effective reject. A later bind from w3 puts the via in conflict
    /// again; the applied set {resolution} is coherent with a bind (§ 9.3
    /// (a)): v1 bounded at 12:00 (100), w1 bound (9), w3 held, and w2 —
    /// rejected by the resolution, in no tip — counted as its own subject
    /// from its marker hour (4).
    func testC9SupersededWriterIsRejectedInAConflict() {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h)
        let r2 = UPF.handoff(writer: UPF.w2, hour: h2)
        let resolution = UPF.handoff(writer: UPF.w1, hour: h, decision: 2, resolves: [r1.digest, r2.digest])
        let r3 = UPF.handoff(writer: UPF.w3, hour: h3)
        let writers = [UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2)),
                       UPF.writer(UPF.w3, marker: marker(h3))]
        let events = [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)],
                      UPF.w2: [writerCopy(UPF.w2, t: h2 - 60, tokens: 5, id: "w2-0", cost: 50),
                               writerCopy(UPF.w2, t: h2 + 60, tokens: 4, id: "w2-1", cost: 40, position: 1)],
                      UPF.w3: [writerCopy(UPF.w3, t: h3 + 60, tokens: 3, id: "w3-1", cost: 30)]]
        let result = project(linked(writers, events: events, handoffs: [r1, r2, resolution, r3],
                                    reference: applied([resolution])))
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(result.state(UPF.w2)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.w3)?.link, "conflict")
        XCTAssertEqual(result.device(UPF.w2)?.tokens, 4)
        XCTAssertNil(result.device(UPF.w3))
        XCTAssertEqual(result.group()?.tokens, 113)
        XCTAssertEqual(result.group()?.micros, 130)
    }

    // MARK: C10

    private func withdrawal(owner: String, parent: In.SubjectRevision, createdAt: Int64) -> In.SubjectRevision {
        let json: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_subject"), "id": .string("subject/\(UPF.subject)/2"),
            "subject": .string(UPF.subject), "revision": .int(2), "previous": .string(parent.digest),
            "origin": .string("legacy"),
            "legacy": .object(["workspace": .string(UPF.workspace), "producer": .string(UPF.producer)]),
            "importer": .string(UPF.macA), "writer": .null, "name": .string("Build server"),
            "time_zone": .string("UTC"), "sharing": .bool(false), "created_at": .int(createdAt)
        ])
        guard let value = In.subjectRevision(json, owner: owner) else { fatalError("bad withdrawal") }
        return value
    }

    /// § 4.6: among withdrawals the lowest owner wins. macA's withdrawal is
    /// selected over macB's; macC republishing macA's record byte for byte
    /// changes nothing.
    func testC10VerbatimReplayKeepsTheSelectedChild() {
        let root = UPF.revision()
        let byB = withdrawal(owner: UPF.macB, parent: root, createdAt: 100)
        let byA = withdrawal(owner: UPF.macA, parent: root, createdAt: 200)
        let replay = withdrawal(owner: UPF.macC, parent: root, createdAt: 200)
        XCTAssertEqual(replay.digest, byA.digest)
        XCTAssertNotEqual(byA.digest, byB.digest)
        let devices = legacyDevices + [UPF.full(UPF.macC)]
        let before = project(UPF.input(devices: devices, subjects: [root, byB, byA]))
        XCTAssertEqual(before.state(UPF.subject)?.revision, .init(number: 2, digest: byA.digest))
        let after = project(UPF.input(devices: devices, subjects: [root, byB, byA, replay]))
        XCTAssertEqual(after.state(UPF.subject)?.revision, .init(number: 2, digest: byA.digest))
    }

    // MARK: C11

    /// A revision published by a writer is not a valid subject revision
    /// (§ 4.6), orphaned or not: it cannot pause the subject.
    func testC11OrphanFromAWriterIsIgnored() {
        let orphan = UPF.revision(owner: UPF.w1, revision: 2, previous: SyncCrypto.b64(Data(repeating: 4, count: 32)),
                                  importer: UPF.macA, sharing: false)
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], feeds: [UPF.feed([fact20])],
                                       subjects: [UPF.revision(), orphan]))
        XCTAssertEqual(result.state(UPF.subject)?.history, "complete")
        XCTAssertNil(result.state(UPF.subject)?.historyReason)
        XCTAssertEqual(result.group()?.tokens, 100)
    }

    /// A6: an unavailable owner's `usage` records do not exist for the run.
    /// Its feed neither refreshes the trusted set nor names a subject.
    func testC11UnavailableImporterFeedIsIgnored() {
        let devices = [UPF.full(UPF.macA, revoked: true, unavailable: true), UPF.full(UPF.macB)]
        let result = project(UPF.input(devices: devices, feeds: [UPF.feed([fact20])], subjects: [UPF.revision()]))
        XCTAssertEqual(result.trusted, [])
        XCTAssertEqual(result.state(UPF.subject)?.history, "unknown")
        XCTAssertEqual(result.state(UPF.subject)?.historyReason, "importer_unavailable")
        XCTAssertTrue(result.days.isEmpty)
        let kept = In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 3,
                                       headHash: String(repeating: "K", count: 43), coverage: UPF.coverage([]), facts: [])
        let held = project(UPF.input(devices: devices, feeds: [UPF.feed([fact20])], trusted: [kept],
                                     subjects: [UPF.revision()]))
        XCTAssertEqual(held.trusted, [kept])
        let orphanFeed = project(UPF.input(devices: devices, feeds: [UPF.feed([fact20])]))
        XCTAssertNil(orphanFeed.state(UPF.subject))
        XCTAssertTrue(orphanFeed.days.isEmpty)
    }

    // MARK: C12

    /// An upsert moves a member's only fact on a frozen day to the next day.
    /// The subject is still shared, so this is a changed forwarded fact:
    /// `correction`, not `scope_change` (§ 6 step 12).
    func testC12MovedFactOfAMemberIsACorrection() {
        let old = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let first = project(frozenLegacy([old, fact20]))
        XCTAssertEqual(first.group(.codex, frozenDay)?.tokens, 57)
        let moved = UPF.fact("old", t: UPF.at("2025-11-21T03"), input: 7)
        XCTAssertEqual(moved.lid, old.lid)
        let later = project(frozenLegacy([moved, fact20], reference: UPF.published(first)))
        for (record, tokens) in [(later.group(.codex, frozenDay), 57), (later.device(UPF.subject, .codex, frozenDay), 7)] {
            XCTAssertEqual(record?.final, "regenerate")
            XCTAssertEqual(record?.finalReason, "correction")
            XCTAssertEqual(record?.tokens, Int64(tokens))
        }
        XCTAssertEqual(later.device(UPF.macA, .codex, frozenDay)?.final, "frozen")
    }

    // MARK: C13

    func testC13DuplicateDeviceIDsFail() {
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.macA)])
        let result = UsageProjection.run(input)
        guard case .failure(.duplicateDevice(UPF.macA)) = result else {
            return XCTFail("expected duplicateDevice, got \(result)")
        }
    }

    /// Two trusted rows for one importer and subject: the one with the
    /// higher head is kept, whatever order they arrive in. The feed fails its
    /// check, so the trusted set is what counts: 100 + 50.
    func testC13DuplicateTrustedSetsPickByHead() {
        let a = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)
        let b = UPF.fact("b", t: UPF.at("2026-12-20T04"), input: 50)
        let hash = String(repeating: "H", count: 43)
        let older = In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 5, headHash: hash,
                                        coverage: UPF.coverage([a]), facts: [a])
        let newer = In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 7, headHash: hash,
                                        coverage: UPF.coverage([a, b]), facts: [a, b])
        let broken = UPF.feed([a, b], coverage: UPF.coverage([a, b], count: 3))
        for trusted in [[older, newer], [newer, older]] {
            let label = "heads \(trusted.map(\.head))"
            let result = project(UPF.input(devices: legacyDevices, feeds: [broken], trusted: trusted,
                                           subjects: [UPF.revision()]))
            XCTAssertEqual(result.state(UPF.subject)?.history, "check_failed", label)
            XCTAssertEqual(result.group()?.tokens, 150, label)
            XCTAssertEqual(result.trusted, [newer], label)
        }
    }

    // MARK: Q1, Q2

    /// Q1: a partial day record exists only for a tool and day on which the
    /// subject itself has usage. History is unknown from 2026-12-20 through
    /// today; the subject has usage on 2026-12-20 only. Another device's
    /// record on 2026-12-22 is not marked and no zero record is written.
    func testQ1PartialOnlyWhereTheSubjectHasUsage() {
        let coverage = UPF.coverage([fact20], state: "backfilling", forwarded: UPF.at("2026-12-20T00"))
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost("2026-12-22", tokens: 10, micros: 100)],
                           tokenDays: [UPF.ledger("2026-12-22", tokens: 10)])
        let result = project(UPF.input(devices: legacyDevices, full: [UPF.macA: full],
                                       feeds: [UPF.feed([fact20], coverage: coverage)], subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.device(UPF.subject)?.partial, true)
        XCTAssertEqual(result.group(.codex, "2026-12-22")?.partial, false)
        XCTAssertEqual(result.group(.codex, "2026-12-22")?.tokens, 10)
        XCTAssertEqual(result.device(UPF.macA, .codex, "2026-12-22")?.partial, false)
        for day in ["2026-12-21", "2026-12-23"] { XCTAssertNil(result.group(.codex, day), day) }
        XCTAssertNil(result.device(UPF.subject, .codex, "2026-12-22"))
    }

    /// Q2: a legacy state's `time_zone` is null when the subject contributes
    /// nothing (§ 4.11), and its zone when it does.
    func testQ2LegacyZoneNullWithoutContribution() {
        let empty = UPF.coverage([], state: "complete")
        let silent = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([], coverage: empty)],
                                       subjects: [UPF.revision(zone: "Asia/Tokyo")]))
        XCTAssertEqual(silent.state(UPF.subject)?.history, "complete")
        XCTAssertNil(silent.state(UPF.subject)?.timeZone)
        let notStarted = project(UPF.input(devices: legacyDevices, subjects: [UPF.revision(zone: "Asia/Tokyo")]))
        XCTAssertNil(notStarted.state(UPF.subject)?.timeZone)
        let counted = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([fact20])],
                                        subjects: [UPF.revision(zone: "Asia/Tokyo")]))
        XCTAssertEqual(counted.state(UPF.subject)?.timeZone, "Asia/Tokyo")
    }
}
