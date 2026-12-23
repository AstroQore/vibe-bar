@testable import VibeBarCore
import XCTest

/// Logic-mutation coverage for the reference reconciler (§ 12.1). For the
/// C5, C6 and C9 inputs the reconciler alone must reproduce a result written
/// by hand from `docs/device-sync-usage-summary.md`, without the calculator.
/// Then the comparison is fed the business result a plausible wrong rule
/// would publish (every field that rule moves, not one altered number) and
/// must reject it, so agreement with the reconciler can catch that bug.
final class UsageReconcilerLogicTests: XCTestCase {
    typealias In = UsageSummaryInput
    typealias Row = UsageSummaryInput.ModelRow

    private let h = UPF.at("2026-12-20T12")
    private let h2 = UPF.at("2026-12-20T15")
    private let h3 = UPF.at("2026-12-20T18")
    private let frozenDay = "2025-11-20"

    private func copy(_ owner: String, t: Int64, tokens: Int64, id: String, cost: Int64, position: Int64 = 0) -> In.Event {
        UPF.event(owner, id: id, t: t, tokens: tokens, cost: cost, position: position)
    }

    private func calculated(_ input: In, file: StaticString = #filePath, line: UInt = #line) throws -> UsageProjectionResult {
        guard case let .success(result) = UsageProjection.run(input) else {
            XCTFail("projection failed", file: file, line: line)
            throw XCTSkip("no result")
        }
        return result
    }

    /// The calculator's side outputs with another set of records: what a
    /// calculator with a wrong rule would hand to the comparison.
    private func publishing(_ days: [UsageSummaryDay], states: [UsageSummaryState], over base: UsageProjectionResult)
        -> UsageProjectionResult {
        var wrong = base
        wrong.days = days.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
        wrong.states = states
        return wrong
    }

    private func record(_ days: [UsageSummaryDay], _ subject: String?, _ day: String = UPF.day) -> UsageSummaryDay? {
        days.first { $0.subject == subject && $0.tool == .codex && $0.day == day }
    }

    // MARK: C9

    /// r1 (w1 bind 12:00), r2 (w2 bind 15:00), a resolution keeping r1, then
    /// r3 (w3 bind 18:00); the reference applied the resolution. § 9.2 gives
    /// w2 an effective reject; § 9.3 (a) keeps w1 bound and holds w3.
    private func c9Input() -> In {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h)
        let r2 = UPF.handoff(writer: UPF.w2, hour: h2)
        let resolution = UPF.handoff(writer: UPF.w1, hour: h, decision: 2, resolves: [r1.digest, r2.digest])
        let r3 = UPF.handoff(writer: UPF.w3, hour: h3)
        let facts = [UPF.fact("before", t: UPF.at("2026-12-20T11"), input: 100),
                     UPF.fact("after", t: UPF.at("2026-12-20T16"), input: 30)]
        let reference = In.Reference(states: [UsageSummaryState(subject: UPF.subject, handoffs: [resolution.digest],
                                                                link: "bound", writers: [UPF.w1], requestDetail: "partial")])
        return UPF.input(
            devices: [UPF.full(UPF.macA), UPF.full(UPF.macB),
                      UPF.writer(UPF.w1, marker: .init(via: UPF.producer, hour: h)),
                      UPF.writer(UPF.w2, marker: .init(via: UPF.producer, hour: h2)),
                      UPF.writer(UPF.w3, marker: .init(via: UPF.producer, hour: h3))],
            writers: [UPF.w1: [copy(UPF.w1, t: h + 60, tokens: 9, id: "w-1", cost: 90)],
                      UPF.w2: [copy(UPF.w2, t: h2 - 60, tokens: 5, id: "w2-0", cost: 50),
                               copy(UPF.w2, t: h2 + 60, tokens: 4, id: "w2-1", cost: 40, position: 1)],
                      UPF.w3: [copy(UPF.w3, t: h3 + 60, tokens: 3, id: "w3-1", cost: 30)]],
            feeds: [UPF.feed(facts)], subjects: [UPF.revision()], handoffs: [r1, r2, resolution, r3],
            reference: reference)
    }

    func testReconcilerAloneRejectsTheWriterAResolutionSetAside() throws {
        let input = c9Input()
        let output = UsageReconciler.reconcile(input)
        // v1 bounded at 12:00 (100, unpriced), w1 from 12:00 (9 / 90), w2
        // from its marker hour 15:00 (4 / 40; its 5 before 15:00 excluded).
        let group = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day, micros: 130, tokens: 113,
                                    ledgerTokens: 113, unpricedTokens: 100,
                                    models: [Row(name: "model-a", tokens: 13, micros: 130),
                                             Row(name: "model-unpriced", tokens: 100, micros: 0)],
                                    sources: ["legacy_hour", "writer_hour"], partial: true)
        let subject = UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: UPF.day, micros: 90,
                                      tokens: 109, ledgerTokens: 109, unpricedTokens: 100,
                                      models: [Row(name: "model-a", tokens: 9, micros: 90),
                                               Row(name: "model-unpriced", tokens: 100, micros: 0)],
                                      sources: ["legacy_hour", "writer_hour"], partial: true)
        let w2 = UsageSummaryDay(scope: "device", subject: UPF.w2, tool: .codex, day: UPF.day, micros: 40, tokens: 4,
                                 ledgerTokens: 4, models: [Row(name: "model-a", tokens: 4, micros: 40)],
                                 sources: ["writer_hour"])
        XCTAssertEqual(output.days.sorted { $0.id < $1.id }, [group, subject, w2].sorted { $0.id < $1.id })
        let states = Dictionary(uniqueKeysWithValues: output.states.map { ($0.subject, $0) })
        XCTAssertEqual(states[UPF.subject]?.link, "conflict")
        XCTAssertEqual(states[UPF.subject]?.partialFrom, UPF.day)
        XCTAssertEqual(states[UPF.w1]?.link, "bound")
        XCTAssertEqual(states[UPF.w2]?.link, "rejected")
        XCTAssertEqual(states[UPF.w2]?.timeZone, "UTC")
        XCTAssertEqual(states[UPF.w3]?.link, "conflict")
        XCTAssertNil(states[UPF.w3]?.timeZone)

        // The wrong rule: in a conflict, only the applied set decides, so w2
        // stays a conflict participant and is held.
        let base = try calculated(input)
        let wrongGroup = with(group) { $0.tokens = 109; $0.ledgerTokens = 109; $0.micros = 90
            $0.models = [Row(name: "model-a", tokens: 9, micros: 90), Row(name: "model-unpriced", tokens: 100, micros: 0)] }
        let wrongStates = base.states.map { state -> UsageSummaryState in
            var state = state
            if state.subject == UPF.w2 { state.link = "conflict"; state.timeZone = nil }
            if state.subject == UPF.subject { state.writers = [UPF.w1, UPF.w2, UPF.w3] }
            return state
        }
        let wrong = publishing([wrongGroup, subject], states: wrongStates, over: base)
        XCTAssertEqual(UPF.disagreements(wrong, output),
                       ["day day/d/\(UPF.w2)/codex/\(UPF.day)", "day day/g/-/codex/\(UPF.day)", "states"])
        XCTAssertEqual(UPF.disagreements(base, output), [])
    }

    // MARK: C6

    private func c6Full() -> In.Full {
        In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: 50, micros: 500)],
                tokenDays: [UPF.ledger(frozenDay, tokens: 50)])
    }

    func testReconcilerAloneReportsAWriterLeavingAFrozenDay() throws {
        let event = copy(UPF.w1, t: UPF.at("2025-11-20T10"), tokens: 20, id: "w-1", cost: 200)
        let firstInput = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: c6Full()],
                                   writers: [UPF.w1: [event]])
        let first = UsageReconciler.reconcile(firstInput)
        let frozenGroup = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: frozenDay, micros: 700,
                                          tokens: 70, ledgerTokens: 70, models: [Row(name: "model-a", tokens: 70, micros: 700)],
                                          sources: ["full_snapshot", "writer_hour"], final: "frozen")
        XCTAssertEqual(record(first.days, nil, frozenDay), frozenGroup)
        // The reconciler's own result is the next run's reference.
        let reference = In.Reference(days: first.days, states: first.states, unrecoverableThrough: first.unrecoverableThrough,
                                     fingerprints: first.fingerprints, scopeSnapshots: first.scopeSnapshots)

        // w1 revoked with a complete: false `last` (A6): a known departure.
        let gone = In.Device(id: UPF.w1, kind: .writer, revoked: true, unavailable: true, timeZone: "UTC")
        let departedInput = UPF.input(devices: [UPF.full(UPF.macA), gone], full: [UPF.macA: c6Full()],
                                      writers: [UPF.w1: [event]], reference: reference)
        let departed = UsageReconciler.reconcile(departedInput)
        let regenerated = with(frozenGroup) { $0.final = "regenerate"; $0.finalReason = "scope_change" }
        let writerDay = UsageSummaryDay(scope: "device", subject: UPF.w1, tool: .codex, day: frozenDay, micros: 200,
                                        tokens: 20, ledgerTokens: 20, models: [Row(name: "model-a", tokens: 20, micros: 200)],
                                        sources: ["writer_hour"], final: "regenerate", finalReason: "scope_change")
        let macA = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex, day: frozenDay, micros: 500,
                                   tokens: 50, ledgerTokens: 50, models: [Row(name: "model-a", tokens: 50, micros: 500)],
                                   sources: ["full_snapshot"], final: "frozen")
        XCTAssertEqual(departed.days.sorted { $0.id < $1.id }, [regenerated, macA, writerDay].sorted { $0.id < $1.id })

        // Its detail expiring while it is still counted changes nothing.
        let expired = UsageReconciler.reconcile(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
                                                          full: [UPF.macA: c6Full()], reference: reference,
                                                          now: UPF.now + 3 * 86_400))
        XCTAssertEqual(record(expired.days, nil, frozenDay), frozenGroup)
        XCTAssertEqual(record(expired.days, UPF.w1, frozenDay)?.final, "frozen")

        // The wrong rule: only contributors that arrive are compared, so the
        // departure goes unreported and both records stay frozen.
        let base = try calculated(departedInput)
        let wrong = publishing([frozenGroup, macA, with(writerDay) { $0.final = "frozen"; $0.finalReason = nil }],
                               states: base.states, over: base)
        XCTAssertEqual(UPF.disagreements(wrong, departed),
                       ["day day/d/\(UPF.w1)/codex/\(frozenDay)", "day day/g/-/codex/\(frozenDay)"])
        XCTAssertEqual(UPF.disagreements(base, departed), [])
    }

    // MARK: C5

    func testReconcilerAloneHidesWithdrawnHistoryOnALateFreeze() throws {
        let late = "2025-11-19"
        let root = UPF.revision()
        let withdraw = UPF.revision(revision: 2, previous: root.digest, sharing: false)
        let model = Row(name: "model-a", tokens: 50, micros: 500)
        let unpriced = Row(name: "model-unpriced", tokens: 7, micros: 0)
        // Last published before the day became final: the subject's 7 tokens
        // are in the group figure and its own record.
        let group = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: late, micros: 500, tokens: 57,
                                    ledgerTokens: 57, unpricedTokens: 7, models: [model, unpriced],
                                    sources: ["full_snapshot", "legacy_hour"])
        let subject = UsageSummaryDay(scope: "device", subject: UPF.subject, tool: .codex, day: late, tokens: 7,
                                      ledgerTokens: 7, unpricedTokens: 7, models: [unpriced], sources: ["legacy_hour"])
        let macA = UsageSummaryDay(scope: "device", subject: UPF.macA, tool: .codex, day: late, micros: 500, tokens: 50,
                                   ledgerTokens: 50, models: [model], sources: ["full_snapshot"])
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(late, tokens: 50, micros: 500)],
                           tokenDays: [UPF.ledger(late, tokens: 50)])
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [UPF.macA: full],
                              subjects: [root, withdraw], reference: In.Reference(days: [group, subject, macA]))
        let output = UsageReconciler.reconcile(input)
        func hidden(_ day: UsageSummaryDay) -> UsageSummaryDay {
            with(day) { $0.micros = 0; $0.tokens = 0; $0.ledgerTokens = 0; $0.unpricedTokens = 0; $0.models = []
                $0.partial = true; $0.final = "unavailable"; $0.finalReason = "withdrawn" }
        }
        let expected = [hidden(group), hidden(subject), with(macA) { $0.final = "frozen" }]
        XCTAssertEqual(output.days.sorted { $0.id < $1.id }, expected.sorted { $0.id < $1.id })
        XCTAssertEqual(output.states.first { $0.subject == UPF.subject }?.history, "withdrawn")

        // The wrong rule: a late freeze copies what was last published, with
        // the withdrawn subject's amounts, as a figure.
        let base = try calculated(input)
        let wrong = publishing([with(group) { $0.final = "frozen" }, with(subject) { $0.final = "frozen" },
                                with(macA) { $0.final = "frozen" }], states: base.states, over: base)
        XCTAssertEqual(UPF.disagreements(wrong, output),
                       ["day day/d/\(UPF.subject)/codex/\(late)", "day day/g/-/codex/\(late)"])
        XCTAssertEqual(UPF.disagreements(base, output), [])
    }
}

private func with<T>(_ value: T, _ change: (inout T) -> Void) -> T {
    var copy = value
    change(&copy)
    return copy
}
