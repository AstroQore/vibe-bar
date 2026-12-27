@testable import VibeBarCore
import XCTest

/// One test per stage-2 fixture of `docs/device-sync-usage-summary.md`
/// § 12.2, named by its row number. `project` also runs every arrival-order
/// variant and the reference reconciler.
final class UsageProjectionFixtureTests: UsageProjectionTestCase {
    let t10 = UPF.at("2026-12-20T10")

    private func shared(_ owner: String, tokens: Int64 = 40, parser: Int64 = 1, day: String = UPF.day,
                        status: String? = nil, wire: String = "hour", key: String = "k") -> In.Event {
        UPF.event(owner, id: "req-1", t: t10, tokens: tokens, basis: tokens * 10, sourceDay: day, parser: parser,
                  wire: wire, key: key, status: status)
    }

    private func writerCopy(_ owner: String = UPF.w1, t: Int64? = nil, tokens: Int64 = 40, id: String? = "req-1",
                            tool: ToolType = .codex, harness: String = "codex", cost: Int64? = 400,
                            model: String = "model-a", position: Int64 = 0) -> In.Event {
        UPF.event(owner, id: id, t: t ?? t10, tokens: tokens, cost: cost, position: position, model: model, tool: tool,
                  harness: harness)
    }

    // 1
    func testF01TwoFullsDeductLoser() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [
            UPF.macA: UPF.covered(events: [shared(UPF.macA)]),
            UPF.macB: UPF.covered(events: [shared(UPF.macB)])
        ]))
        let group = result.group()
        XCTAssertEqual(group?.tokens, 160)
        XCTAssertEqual(group?.micros, 1600)
        XCTAssertEqual(group?.ledgerTokens, 160)
        XCTAssertEqual(group?.models, [.init(name: "model-a", tokens: 160, micros: 1600)])
        XCTAssertEqual(group?.sources, ["full_snapshot"])
        XCTAssertEqual(result.device(UPF.macA)?.tokens, 100)
    }

    // 2
    func testF02WriterLosesToCoveredFull() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
                                       full: [UPF.macA: UPF.covered(events: [shared(UPF.macA)])],
                                       writers: [UPF.w1: [writerCopy()]]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.micros, 1000)
        XCTAssertEqual(result.group()?.ledgerTokens, 100)
        XCTAssertEqual(result.group()?.sources, ["full_snapshot"])
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 40)
        XCTAssertEqual(result.device(UPF.w1)?.micros, 400)
        XCTAssertEqual(result.state(UPF.w1)?.link, "none")
        XCTAssertEqual(result.state(UPF.w1)?.timeZone, "UTC")
        XCTAssertEqual(result.writerRevisionDrafts.map(\.subject), [UPF.w1])
    }

    // 3
    func testF03WriterCountsWithoutCostCoverage() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
                                       full: [UPF.macA: UPF.covered(events: [shared(UPF.macA)], cost: false, token: false)],
                                       writers: [UPF.w1: [writerCopy()]]))
        XCTAssertEqual(result.group()?.tokens, 40)
        XCTAssertEqual(result.group()?.micros, 400)
        XCTAssertEqual(result.group()?.ledgerTokens, 40)
        XCTAssertEqual(result.group()?.sources, ["writer_hour"])
        XCTAssertNil(result.device(UPF.macA))
    }

    // 4
    func testF04CostWithoutTokenNullsLedger() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
                                       full: [UPF.macA: UPF.covered(events: [shared(UPF.macA)], token: false)],
                                       writers: [UPF.w1: [writerCopy()]]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.micros, 1000)
        XCTAssertNil(result.group()?.ledgerTokens)
        XCTAssertNil(result.device(UPF.macA)?.ledgerTokens)
    }

    // 5
    func testF05TokenWithoutCost() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
                                       full: [UPF.macA: UPF.covered(events: [shared(UPF.macA)], cost: false)],
                                       writers: [UPF.w1: [writerCopy()]]))
        XCTAssertEqual(result.group()?.tokens, 40)
        XCTAssertEqual(result.group()?.micros, 400)
        XCTAssertEqual(result.group()?.ledgerTokens, 100)
        XCTAssertEqual(result.group()?.sources, ["full_snapshot", "writer_hour"])
    }

    // 6: the three-device coverage counter-example.
    func testF06ThreeDevicesCountOnce() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.writer(UPF.w1)], full: [
            UPF.macA: UPF.covered(events: [shared(UPF.macA)], cost: false, token: false),
            UPF.macB: UPF.covered(events: [shared(UPF.macB)])
        ], writers: [UPF.w1: [writerCopy()]]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.micros, 1000)
        XCTAssertEqual(result.group()?.ledgerTokens, 100)
        XCTAssertEqual(result.group()?.sources, ["full_snapshot"])
        XCTAssertEqual(result.device(UPF.macB)?.tokens, 100)
    }

    // 7
    func testF07PerAxisWinners() {
        let a = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(tokens: 100, micros: 1000)],
                        tokenDays: [], events: [shared(UPF.macA)])
        let b = In.Full(costCoverage: false, tokenCoverage: true, costDays: [UPF.cost(tokens: 100, micros: 1000)],
                        tokenDays: [UPF.ledger(tokens: 100)], events: [shared(UPF.macB)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.writer(UPF.w1)],
                                       full: [UPF.macA: a, UPF.macB: b], writers: [UPF.w1: [writerCopy()]]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.micros, 1000)
        XCTAssertEqual(result.group()?.ledgerTokens, 100)
        XCTAssertEqual(result.group()?.sources, ["full_snapshot"])
    }

    // 8: winners follow a changed selection.
    func testF08CustomSelectionRewinners() {
        let full = [UPF.macA: UPF.covered(events: [shared(UPF.macA)]), UPF.macB: UPF.covered(events: [shared(UPF.macB)]),
                    UPF.macC: UPF.covered(events: [shared(UPF.macC)])]
        let devices = [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC)]
        let group = project(UPF.input(devices: devices, full: full))
        XCTAssertEqual(group.group()?.tokens, 220)
        let custom = project(UPF.input(devices: devices, full: full, scope: .custom([UPF.macB, UPF.macC])))
        XCTAssertEqual(custom.group()?.tokens, 160)
        XCTAssertEqual(custom.group()?.micros, 1600)
        XCTAssertTrue(custom.days.allSatisfy { $0.subject == nil })
        XCTAssertTrue(custom.states.isEmpty)
    }

    // 9
    func testF09FailedCopyOnNoAxis() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [
            UPF.macA: UPF.covered(events: [shared(UPF.macA)]),
            UPF.macB: UPF.covered(events: [shared(UPF.macB, tokens: 70, parser: 2, status: "failed", wire: "hour-f", key: "kf"),
                                           shared(UPF.macB)])
        ]))
        XCTAssertEqual(result.group()?.tokens, 160)
        XCTAssertEqual(result.group()?.ledgerTokens, 160)
    }

    // 10
    func testF10DeductionOnLoserLabel() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [
            UPF.macA: UPF.covered(day: "2026-12-19", events: [shared(UPF.macA, day: "2026-12-19")]),
            UPF.macB: UPF.covered(events: [shared(UPF.macB)])
        ]))
        XCTAssertEqual(result.group(.codex, "2026-12-19")?.tokens, 100)
        XCTAssertEqual(result.group()?.tokens, 60)
        XCTAssertEqual(result.group()?.micros, 600)
    }

    // 11: model ties are deterministic.
    func testF11ModelTieByName() {
        let row = UPF.cost(tokens: 100, micros: 1000, models: [("zeta", 50, 500), ("alpha", 50, 500)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA)], full: [
            UPF.macA: In.Full(costCoverage: true, tokenCoverage: true, costDays: [row], tokenDays: [UPF.ledger(tokens: 100)])
        ]))
        XCTAssertEqual(result.group()?.models.map(\.name), ["alpha", "zeta"])
        XCTAssertEqual(result.device(UPF.macA)?.models.map(\.name), ["alpha", "zeta"])
    }

    // 12
    func testF12RevokedFullNullsOldDaysOnly() {
        let old = "2026-12-10"
        let a = In.Full(costCoverage: true, tokenCoverage: true,
                        costDays: [UPF.cost(old, tokens: 100, micros: 1000), UPF.cost(tokens: 100, micros: 1000),
                                   UPF.cost(old, tool: .claude, tokens: 30, micros: 300)],
                        tokenDays: [UPF.ledger(old, tokens: 100), UPF.ledger(tokens: 100), UPF.ledger(old, tool: .claude, tokens: 30)])
        let c = In.Full(costCoverage: true, tokenCoverage: false, costDays: [UPF.cost(old, tokens: 50, micros: 500)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macC, revoked: true)],
                                       full: [UPF.macA: a, UPF.macC: c]))
        XCTAssertNil(result.group(.codex, old)?.ledgerTokens)
        XCTAssertEqual(result.group(.codex, old)?.tokens, 150)
        XCTAssertEqual(result.group(.claude, old)?.ledgerTokens, 30)
        XCTAssertEqual(result.group()?.ledgerTokens, 100)
    }

    // 13
    func testF13NoCostCoverageKeepsLedger() {
        let c = In.Full(costCoverage: false, tokenCoverage: false, costDays: [UPF.cost(tokens: 50, micros: 500)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macC)],
                                       full: [UPF.macA: UPF.covered(), UPF.macC: c]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.ledgerTokens, 100)
    }

    // 14
    func testF14LoserDeviceViewUnadjusted() {
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [
            UPF.macA: UPF.covered(events: [shared(UPF.macA)]),
            UPF.macB: UPF.covered(events: [shared(UPF.macB)])
        ]))
        XCTAssertEqual(result.device(UPF.macB)?.tokens, 100)
        XCTAssertEqual(result.device(UPF.macB)?.micros, 1000)
        XCTAssertEqual(result.device(UPF.macB)?.ledgerTokens, 100)
        XCTAssertEqual(result.device(UPF.macB)?.models, [.init(name: "model-a", tokens: 100, micros: 1000)])
        XCTAssertEqual(result.group()?.tokens, 160)
    }

    // 15
    func testF15SharedCursorAccount() {
        func cursor(_ tokens: Int64, _ micros: Int64) -> In.Full {
            In.Full(costCoverage: true, tokenCoverage: true,
                    costDays: [UPF.cost(tool: .cursor, tokens: tokens, micros: micros, account: "acct-a")])
        }
        let result = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                                       full: [UPF.macA: cursor(500, 6_000_000), UPF.macB: cursor(550, 5_000_000)]))
        XCTAssertEqual(result.group(.cursor)?.tokens, 500)
        XCTAssertEqual(result.group(.cursor)?.micros, 6_000_000)
        XCTAssertEqual(result.device(UPF.macA, .cursor)?.micros, 6_000_000)
        XCTAssertEqual(result.device(UPF.macB, .cursor)?.tokens, 550)
        XCTAssertEqual(result.device(UPF.macB, .cursor)?.micros, 5_000_000)
    }

    // 16: Linux usage and the Grok remainder do not overlap.
    func testF16GrokRemainderCovered() {
        let dashboard = UPF.cost(tool: .grok, tokens: 1000, micros: 0, models: [("Grok Build", 1000, 0)],
                                 account: "gx-ws1-Grok-Build")
        let fact = UPF.fact("g1", tool: "grok", t: UPF.at("2026-12-20T11"), model: "unpriced-model-zz", input: 200)
        let result = project(UPF.input(
            devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)],
            full: [UPF.macA: In.Full(costCoverage: true, tokenCoverage: true, costDays: [dashboard])],
            writers: [UPF.w1: [writerCopy(tokens: 300, id: "grok-1", tool: .grok, harness: "grokBuild", cost: 3000)]],
            feeds: [UPF.feed([fact])], subjects: [UPF.revision()]))
        let group = result.group(.grok)
        XCTAssertEqual(group?.tokens, 1000)
        XCTAssertEqual(group?.micros, 3000)
        XCTAssertEqual(group?.unpricedTokens, 200)
        XCTAssertEqual(group?.ledgerTokens, 1000)
        XCTAssertEqual(group?.sources, ["full_snapshot", "legacy_hour", "writer_hour"])
        XCTAssertEqual(result.device(UPF.macA, .grok)?.tokens, 1000)
    }

    // MARK: Legacy history

    private var legacyDevices: [In.Device] { [UPF.full(UPF.macA), UPF.full(UPF.macB)] }

    // 17
    func testF17ReplayNoChange() {
        let facts = [UPF.fact("a", t: UPF.at("2026-12-20T03:10"), input: 100), UPF.fact("b", t: UPF.at("2026-12-20T05"), input: 50)]
        let first = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts)], subjects: [UPF.revision()]))
        XCTAssertEqual(first.group()?.tokens, 150)
        XCTAssertEqual(first.group()?.unpricedTokens, 150)
        XCTAssertEqual(first.group()?.sources, ["legacy_hour"])
        XCTAssertEqual(first.device(UPF.subject)?.ledgerTokens, 150)
        XCTAssertEqual(first.state(UPF.subject)?.history, "complete")
        XCTAssertEqual(first.trusted.count, 1)
        let replay = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts.reversed(), head: 11)],
                                       trusted: first.trusted, subjects: [UPF.revision()]))
        XCTAssertEqual(UPF.bytes(replay), UPF.bytes(first))
    }

    // 18
    func testF18LegacyUpsertsReplace() {
        let old = [UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100), UPF.fact("b", t: UPF.at("2026-12-20T05"), input: 50),
                   UPF.fact("c", t: UPF.at("2026-12-20T06"), input: 30)]
        let first = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(old)], subjects: [UPF.revision()]))
        XCTAssertEqual(first.group()?.tokens, 180)
        let new = [UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 150), UPF.fact("b", t: UPF.at("2026-12-21T05"), input: 50),
                   UPF.fact("c", tool: "claude", t: UPF.at("2026-12-20T06"), input: 30)]
        let second = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(new, head: 12)], trusted: first.trusted,
                                       subjects: [UPF.revision()]))
        XCTAssertEqual(second.group()?.tokens, 150)
        XCTAssertEqual(second.group(.codex, "2026-12-21")?.tokens, 50)
        XCTAssertEqual(second.group(.claude)?.tokens, 30)
    }

    // 19
    func testF19OutOfBoundsGap() {
        let hour = UPF.at("2026-12-21T04")
        let facts = [UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)]
        let coverage = UPF.coverage(facts, state: "gap", gaps: [.init(from: hour, to: hour + 3600, reason: "out_of_bounds")],
                                    outOfBounds: 1)
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts, coverage: coverage)],
                                       subjects: [UPF.revision()]))
        let state = result.state(UPF.subject)
        XCTAssertEqual(state?.history, "gap")
        XCTAssertEqual(state?.historyReason, "out_of_bounds")
        XCTAssertEqual(state?.gaps, [.init(first: "2026-12-21", last: "2026-12-21")])
        XCTAssertNil(state?.partialFrom)
        // Q1: the subject has no usage on the gap day, so no record is
        // written there; the state carries the range.
        XCTAssertNil(result.group(.codex, "2026-12-21"))
        XCTAssertNil(result.device(UPF.subject, .codex, "2026-12-21"))
        XCTAssertEqual(result.group()?.partial, false)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.outOfBounds.facts, 1)
    }

    // 20
    func testF20WrongExFailsCheck() {
        let a = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)
        let wrong = UPF.factJSON(lid: UPF.lid("g"), tool: "grok", t: UPF.at("2026-12-20T04"), total: 500, ex: .null)
        let part: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_legacy_hour"),
            "id": .string("v1/\(UPF.subject)/grok/2026-12-20T04/0"), "subject": .string(UPF.subject),
            "via": .string(UPF.producer), "tool": .string("grok"), "hour": .string("2026-12-20T04:00:00Z"),
            "facts": .array([wrong])
        ])
        XCTAssertNil(In.legacyHour(part))
        XCTAssertNotNil(In.legacyHour(part.setting("facts", .array([UPF.factJSON(lid: UPF.lid("g"), tool: "grok",
                                                                                  t: UPF.at("2026-12-20T04"), total: 500)]))))
        let trusted = In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 9, headHash: String(repeating: "H", count: 43),
                                         coverage: UPF.coverage([a]), facts: [a])
        let coverage = UPF.coverage([a], count: 2, digest: String(repeating: "Z", count: 43))
        let result = project(UPF.input(devices: legacyDevices, full: [UPF.macA: UPF.covered()],
                                       feeds: [UPF.feed([a], coverage: coverage, head: 10)], trusted: [trusted],
                                       subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.history, "check_failed")
        XCTAssertEqual(result.group()?.tokens, 200)
        XCTAssertEqual(result.device(UPF.macA)?.tokens, 100)
        XCTAssertEqual(result.trusted, [trusted])
        XCTAssertTrue(result.diagnostics.contains { $0.hasPrefix("coverage_check_failed") })
    }

    // 21
    func testF21MismatchKeepsTrusted() {
        let a = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)
        let b = UPF.fact("b", t: UPF.at("2026-12-20T04"), input: 70)
        let trusted = In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 9, headHash: String(repeating: "H", count: 43),
                                         coverage: UPF.coverage([a]), facts: [a])
        let coverage = UPF.coverage([a, b], digest: UPF.coverage([a]).factsDigest)
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([a, b], coverage: coverage)],
                                       trusted: [trusted], subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.history, "check_failed")
        XCTAssertNotEqual(result.state(UPF.subject)?.history, "complete")
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.trusted, [trusted])
    }

    // 22
    func testF22FutureFactWaits() {
        let facts = [UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100), UPF.fact("f", t: UPF.now + 7200, input: 40)]
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts)], subjects: [UPF.revision()]))
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertNil(result.group(.codex, "2026-12-23"))
        XCTAssertEqual(result.differenceReport[UPF.subject]?.notDue.facts, 1)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.counted.facts, 1)
    }

    // 23
    func testF23RevisionOnePinned() {
        let revA = UPF.revision(owner: UPF.macA)
        let revB = UPF.revision(owner: UPF.macB)
        let feeds = [UPF.feed([UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)], importer: UPF.macA),
                     UPF.feed([UPF.fact("b", t: UPF.at("2026-12-20T03"), input: 70)], importer: UPF.macB)]
        let lowest = project(UPF.input(devices: legacyDevices, feeds: feeds, subjects: [revA, revB]))
        XCTAssertEqual(lowest.group()?.tokens, 100)
        XCTAssertEqual(lowest.state(UPF.subject)?.revision?.digest, revA.digest)
        let pinned = In.Reference(states: [UsageSummaryState(subject: UPF.subject, revision: .init(number: 1, digest: revB.digest),
                                                             requestDetail: "none")])
        let kept = project(UPF.input(devices: legacyDevices, feeds: feeds, subjects: [revA, revB], reference: pinned))
        XCTAssertEqual(kept.group()?.tokens, 70)
        XCTAssertEqual(kept.state(UPF.subject)?.revision?.digest, revB.digest)
    }

    // 24
    func testF24TakeoverReadsPinnedChains() {
        var subjects: [In.SubjectRevision] = []
        var states: [UsageSummaryState] = []
        var expected: [String: String] = [:]
        for index in 0..<10 {
            let producer = String(format: "1e000000-0000-4000-8000-0000000001%02d", index)
            let a = UPF.revision(owner: UPF.macA, producer: producer)
            let b = UPF.revision(owner: UPF.macB, producer: producer, zone: "Asia/Shanghai")
            subjects += [a, b]
            states.append(UsageSummaryState(subject: b.subject, revision: .init(number: 1, digest: b.digest), requestDetail: "none"))
            expected[b.subject] = b.digest
        }
        let result = project(UPF.input(devices: legacyDevices, subjects: subjects,
                                       reference: In.Reference(states: states, inherited: true),
                                       term: .init(startedAt: UPF.now, inheritanceVerified: true)))
        for (subject, digest) in expected {
            XCTAssertEqual(result.state(subject)?.revision?.digest, digest)
        }
    }

    // 25
    func testF25WithdrawalBeatsRename() {
        let root = UPF.revision()
        let rename = UPF.revision(revision: 2, previous: root.digest, importer: UPF.macA, name: "Renamed")
        let withdraw = UPF.consent(root, owner: UPF.macB)
        let result = project(UPF.input(devices: legacyDevices,
                                       feeds: [UPF.feed([UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)])],
                                       subjects: [root, rename], consents: [withdraw]))
        XCTAssertEqual(result.state(UPF.subject)?.revision?.digest, rename.digest)
        XCTAssertEqual(result.state(UPF.subject)?.history, "withdrawn")
        XCTAssertNil(result.state(UPF.subject)?.timeZone)
        XCTAssertNil(result.group())
    }

    // 26
    func testF26ForeignRestoreInvalid() {
        let root = UPF.revision()
        let withdraw = UPF.consent(root)
        let foreign = UPF.consent(root, owner: UPF.macB, restore: withdraw)
        let feeds = [UPF.feed([UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)])]
        let invalid = project(UPF.input(devices: legacyDevices, feeds: feeds, subjects: [root], consents: [withdraw, foreign]))
        XCTAssertEqual(invalid.state(UPF.subject)?.history, "withdrawn")
        XCTAssertNil(invalid.group())
        let restore = UPF.consent(root, restore: withdraw)
        let valid = project(UPF.input(devices: legacyDevices, feeds: feeds, subjects: [root], consents: [withdraw, restore]))
        XCTAssertEqual(valid.state(UPF.subject)?.history, "complete")
        XCTAssertEqual(valid.group()?.tokens, 100)
    }

    // 27
    func testF27SharingPaused() {
        let root = UPF.revision()
        let orphan = UPF.revision(revision: 2, previous: SyncCrypto.b64(Data(repeating: 4, count: 32)), name: "Orphan")
        let feeds = [UPF.feed([UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)])]
        let paused = project(UPF.input(devices: legacyDevices, feeds: feeds, subjects: [root, orphan]))
        XCTAssertEqual(paused.state(UPF.subject)?.history, "complete")
        XCTAssertNil(paused.state(UPF.subject)?.historyReason)
        XCTAssertEqual(paused.group()?.tokens, 100)
        let withdrawnCoverage = UPF.coverage([], state: "withdrawn")
        let observed = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([], coverage: withdrawnCoverage)],
                                         subjects: [root]))
        XCTAssertEqual(observed.state(UPF.subject)?.historyReason, "sharing_paused")
    }

    // 28
    func testF28AroundH() {
        let h = UPF.at("2026-12-20T12")
        let facts = [UPF.fact("before", t: h - 1, input: 100), UPF.fact("at", t: h, input: 50), UPF.fact("after", t: h + 1, input: 30)]
        let events = [writerCopy(t: h - 1, tokens: 7, id: "w-a", cost: 70), writerCopy(t: h, tokens: 11, id: "w-b", cost: 110),
                      writerCopy(t: h + 1, tokens: 13, id: "w-c", cost: 130)]
        let bind = UPF.handoff(writer: UPF.w1, hour: h)
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1, marker: .init(via: UPF.producer, hour: h))],
                                       writers: [UPF.w1: events], feeds: [UPF.feed(facts)], subjects: [UPF.revision()],
                                       handoffs: [bind]))
        XCTAssertEqual(result.group()?.tokens, 124)
        XCTAssertEqual(result.group()?.micros, 240)
        XCTAssertEqual(result.device(UPF.subject)?.tokens, 124)
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 2)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.tokens, 80)
        XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(result.state(UPF.subject)?.link, "bound")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1])
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [bind.digest])
        XCTAssertEqual(result.state(UPF.subject)?.requestDetail, "partial")
    }

    // 29
    func testF29FixedZoneBoundaries() {
        let zone = "America/New_York"
        let facts = [UPF.fact("m1", t: UPF.at("2026-12-01T03"), input: 1), UPF.fact("m2", t: UPF.at("2026-12-01T05"), input: 2),
                     UPF.fact("d1", t: UPF.at("2026-11-01T05:30"), input: 4), UPF.fact("d2", t: UPF.at("2026-11-01T03:30"), input: 8),
                     UPF.fact("d3", t: UPF.at("2026-11-02T04:30"), input: 16)]
        let h = UPF.at("2026-12-01T05")
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1, zone: "Asia/Tokyo",
                                                                              marker: .init(via: UPF.producer, hour: h))],
                                       writers: [UPF.w1: [writerCopy(t: h, tokens: 32, id: "w-h", cost: 0)]],
                                       feeds: [UPF.feed(facts)], subjects: [UPF.revision(zone: zone)],
                                       handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(result.device(UPF.subject, .codex, "2026-11-30")?.tokens, 1)
        XCTAssertEqual(result.device(UPF.subject, .codex, "2026-12-01")?.tokens, 32)
        XCTAssertEqual(result.device(UPF.subject, .codex, "2026-10-31")?.tokens, 8)
        XCTAssertEqual(result.device(UPF.subject, .codex, "2026-11-01")?.tokens, 20)
        XCTAssertEqual(result.state(UPF.subject)?.timeZone, zone)
    }

    // 30
    func testF30GrokContextExcluded() {
        let facts = [UPF.fact("g1", tool: "grok", t: UPF.at("2026-12-20T03"), total: 500),
                     UPF.fact("g2", tool: "grok", t: UPF.at("2026-12-20T04"), total: 700),
                     UPF.fact("c1", t: UPF.at("2026-12-20T04"), input: 10)]
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts)], subjects: [UPF.revision()]))
        XCTAssertNil(result.group(.grok))
        XCTAssertEqual(result.differenceReport[UPF.subject]?.contextSize.facts, 2)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.contextSize.tokens, 1200)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.forwarded, 3)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.contributing, 1)
    }

    // 31
    func testF31GrokContextAfterH() {
        let h = UPF.at("2026-12-20T12")
        let facts = [UPF.fact("g1", tool: "grok", t: h + 60, total: 500)]
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1, marker: .init(via: UPF.producer, hour: h))],
                                       feeds: [UPF.feed(facts)], subjects: [UPF.revision()],
                                       handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 1)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.contextSize.facts, 0)
    }

    // 32
    func testF32NonGrokTotalUnpriced() {
        let facts = [UPF.fact("t1", t: UPF.at("2026-12-20T03"), model: "gpt-5", total: 500)]
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts)], subjects: [UPF.revision()]))
        XCTAssertEqual(result.group()?.tokens, 500)
        XCTAssertEqual(result.group()?.unpricedTokens, 500)
        XCTAssertEqual(result.group()?.micros, 0)
    }

    // 33
    func testF33UnknownModelUnpriced() throws {
        let priced = try XCTUnwrap(CostUsagePricing.codexCostUSD(model: "gpt-5", inputTokens: 1000, cachedInputTokens: 0,
                                                                outputTokens: 500).flatMap(SyncCostAuthority.micros))
        XCTAssertGreaterThan(priced, 0)
        let facts = [UPF.fact("u1", t: UPF.at("2026-12-20T03"), model: "unknown-model-x", input: 100),
                     UPF.fact("p1", t: UPF.at("2026-12-20T04"), model: "gpt-5", input: 1000, output: 500)]
        let result = project(UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)],
                                       writers: [UPF.w1: [writerCopy(tokens: 40, id: "w-u", cost: nil, model: "unknown-model-x")]],
                                       feeds: [UPF.feed(facts)], subjects: [UPF.revision()]))
        XCTAssertEqual(result.group()?.tokens, 1640)
        XCTAssertEqual(result.group()?.unpricedTokens, 140)
        XCTAssertEqual(result.group()?.micros, priced)
        XCTAssertEqual(result.device(UPF.w1)?.unpricedTokens, 40)
        XCTAssertEqual(result.device(UPF.w1)?.micros, 0)
    }

    // MARK: Determinism and handoffs

    private let h = UPF.at("2026-12-20T12")
    private let h2 = UPF.at("2026-12-20T15")
    private let h3 = UPF.at("2026-12-20T18")

    private func legacyFacts() -> [In.LegacyFact] {
        [UPF.fact("before", t: UPF.at("2026-12-20T11"), input: 100), UPF.fact("after", t: UPF.at("2026-12-20T16"), input: 30)]
    }

    private func linked(_ writers: [In.Device], events: [String: [In.Event]] = [:], handoffs: [In.HandoffRecord] = [],
                        subjects: [In.SubjectRevision]? = nil, consents: [SyncUsageSummary.Consent] = [], reference: In.Reference = .empty,
                        facts: [In.LegacyFact]? = nil) -> In {
        UPF.input(devices: legacyDevices + writers, writers: events, feeds: [UPF.feed(facts ?? legacyFacts())],
                  subjects: subjects ?? [UPF.revision()], handoffs: handoffs, consents: consents, reference: reference)
    }

    private func marker(_ hour: Int64, via: String = UPF.producer) -> In.Marker { .init(via: via, hour: hour) }

    private func applied(_ records: [In.HandoffRecord], writers: [String] = [UPF.w1]) -> In.Reference {
        In.Reference(states: [UsageSummaryState(subject: UPF.subject, revision: nil, handoffs: records.map(\.digest),
                                                link: "bound", writers: writers, requestDetail: "partial")])
    }

    // 34: two Macs in different zones produce byte-identical records.
    func testF34ProjectorZoneIndependent() {
        let input = linked([UPF.writer(UPF.w1, marker: marker(h))],
                           events: [UPF.w1: [writerCopy(t: h + 600, tokens: 9, id: "w-1", cost: 90)]],
                           handoffs: [UPF.handoff(writer: UPF.w1, hour: h)],
                           subjects: [UPF.revision(zone: "Asia/Kolkata")])
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        NSTimeZone.default = TimeZone(identifier: "Pacific/Kiritimati")!
        let east = project(input)
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        let west = project(input)
        XCTAssertEqual(UPF.bytes(east), UPF.bytes(west))
        XCTAssertEqual(east.summaryDigest, west.summaryDigest)
    }

    // 35
    func testF35TakeoverByteIdentical() {
        let full = In.Full(costCoverage: true, tokenCoverage: true,
                           costDays: [UPF.cost("2025-11-15", tokens: 10, micros: 100), UPF.cost("2025-11-20", tokens: 20, micros: 200),
                                      UPF.cost(tokens: 30, micros: 300)],
                           tokenDays: [UPF.ledger("2025-11-20", tokens: 20), UPF.ledger(tokens: 30)])
        let base = UPF.input(devices: legacyDevices + [UPF.writer(UPF.w1)], full: [UPF.macA: full],
                             writers: [UPF.w1: [writerCopy(tokens: 5, id: "w-1", cost: 50)]],
                             feeds: [UPF.feed(legacyFacts())], subjects: [UPF.revision()])
        let first = project(base)
        XCTAssertEqual(first.group(.codex, "2025-11-15")?.finalReason, "late")
        XCTAssertEqual(first.group(.codex, "2025-11-20")?.final, "frozen")
        var takeover = base
        takeover.reference = In.Reference(days: first.days, states: first.states, inherited: true)
        takeover.term = .init(startedAt: UPF.now, inheritanceVerified: true)
        let second = project(takeover)
        XCTAssertEqual(UPF.bytes(second), UPF.bytes(first))
    }

    // 36
    func testF36TopTwentyModels() {
        let facts = (1...25).map { UPF.fact("m\($0)", t: UPF.at("2026-12-20T03"), model: String(format: "model-%02d", $0),
                                            input: Int64(100 + $0)) }
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed(facts)], subjects: [UPF.revision()]))
        let group = result.group()
        XCTAssertEqual(group?.models.count, 20)
        XCTAssertEqual(group?.models.first?.name, "model-25")
        XCTAssertEqual(group?.models.last?.name, "model-06")
        XCTAssertEqual(group?.modelsTruncated, true)
        let capped = UPF.cost(tokens: 2000, micros: 2000, models: (1...20).map { (String(format: "row-%02d", $0), 10, 10) })
        let full = project(UPF.input(devices: [UPF.full(UPF.macA)],
                                     full: [UPF.macA: In.Full(costCoverage: true, tokenCoverage: true, costDays: [capped])]))
        XCTAssertEqual(full.group()?.models.count, 20)
        XCTAssertEqual(full.group()?.modelsTruncated, true)
    }

    // 37
    func testF37WriterBelowHExcluded() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: h - 3600, tokens: 5, id: "w-1", cost: 50),
                                                      writerCopy(t: h + 3600, tokens: 9, id: "w-2", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(result.group()?.tokens, 109)
        XCTAssertEqual(result.group()?.micros, 90)
    }

    // 38
    func testF38UnsharedProducerOwn() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h, via: UPF.producer2))],
                                    events: [UPF.w1: [writerCopy(t: h - 1, tokens: 5, id: "w-1", cost: 50),
                                                      writerCopy(t: h + 1, tokens: 9, id: "w-2", cost: 90)]]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "own")
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.group()?.tokens, 139)
        XCTAssertEqual(result.writerRevisionDrafts.map(\.subject), [UPF.w1])
    }

    // 39
    func testF39SharingLaterWaitsThenBinds() {
        let writer = UPF.writer(UPF.w1, marker: marker(h))
        let events = [UPF.w1: [writerCopy(t: h + 3600, tokens: 9, id: "w-1", cost: 90)]]
        let alone = project(UPF.input(devices: legacyDevices + [writer], writers: events))
        XCTAssertEqual(alone.state(UPF.w1)?.link, "own")
        XCTAssertEqual(alone.group()?.tokens, 9)
        let waiting = project(linked([writer], events: events))
        XCTAssertEqual(waiting.state(UPF.w1)?.link, "waiting")
        XCTAssertEqual(waiting.group()?.tokens, 130)
        XCTAssertEqual(waiting.group()?.partial, true)
        XCTAssertNil(waiting.device(UPF.w1))
        let bound = project(linked([writer], events: events, handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(bound.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(bound.group()?.tokens, 109)
        XCTAssertEqual(bound.group()?.partial, false)
        XCTAssertEqual(bound.device(UPF.subject)?.tokens, 109)
    }

    // 40
    func testF40MarkerWaiting() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]]))
        let state = result.state(UPF.subject)
        XCTAssertEqual(state?.link, "waiting")
        XCTAssertEqual(state?.writers, [UPF.w1])
        XCTAssertEqual(state?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.group()?.tokens, 130)
        // Q1: partial where the subject has usage (2026-12-20); no zero
        // records for the rest of the range.
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertEqual(result.device(UPF.subject)?.partial, true)
        XCTAssertNil(result.group(.codex, "2026-12-23"))
        XCTAssertNil(result.device(UPF.subject, .codex, "2026-12-22"))
        XCTAssertEqual(result.state(UPF.w1)?.timeZone, nil)
    }

    // 41
    func testF41RejectOwnSubject() {
        let reject = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: h - 60, tokens: 5, id: "w-0", cost: 50),
                                                      writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [reject]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "rejected")
        XCTAssertEqual(result.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(result.group()?.tokens, 139)
        XCTAssertEqual(result.state(UPF.subject)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [reject.digest])
    }

    // 42
    func testF42ConflictOrderFree() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2))],
                                    events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h), UPF.handoff(writer: UPF.w2, hour: h2)]))
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1, UPF.w2])
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [])
        XCTAssertEqual(result.state(UPF.w1)?.link, "conflict")
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertTrue(result.diagnostics.contains { $0.hasPrefix("handoff_conflict") })
    }

    // 43
    func testF43PartitionBindsConflict() {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h2)
        let r2 = UPF.handoff(writer: UPF.w1, hour: h, owner: UPF.macB, claim: UPF.claimB)
        let writer = UPF.writer(UPF.w1, marker: marker(h2))
        let events = [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)]]
        let conflicted = project(linked([writer], events: events, handoffs: [r1, r2], reference: applied([r1])))
        XCTAssertEqual(conflicted.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(conflicted.state(UPF.subject)?.handoffs, [r1.digest])
        XCTAssertEqual(conflicted.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(conflicted.group()?.tokens, 109)
        XCTAssertEqual(conflicted.group()?.partial, true)
        XCTAssertEqual(conflicted.state(UPF.subject)?.partialFrom, "2026-12-20")
        let resolution = UPF.handoff(writer: UPF.w1, hour: h2, decision: 2, resolves: [r1.digest, r2.digest])
        let settled = project(linked([writer], events: events, handoffs: [r1, r2, resolution], reference: applied([r1])))
        XCTAssertEqual(settled.state(UPF.subject)?.link, "bound")
        XCTAssertEqual(settled.state(UPF.subject)?.handoffs, [resolution.digest])
        XCTAssertEqual(settled.group()?.partial, false)
    }

    private func threeWay() -> (In.HandoffRecord, In.HandoffRecord, In.HandoffRecord) {
        (UPF.handoff(writer: UPF.w1, hour: h), UPF.handoff(writer: UPF.w2, hour: h2), UPF.handoff(writer: UPF.w3, hour: h3))
    }

    private var threeWriters: [In.Device] {
        [UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2)), UPF.writer(UPF.w3, marker: marker(h3))]
    }

    // 44
    func testF44ResolutionMissingKeptInvalid() {
        let (r1, r2, r3) = threeWay()
        let resolution = UPF.handoff(writer: UPF.w1, hour: h, decision: 2, resolves: [r2.digest, r3.digest])
        let result = project(linked(threeWriters, handoffs: [r1, r2, r3, resolution]))
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.w1)?.link, "conflict")
    }

    // 45
    func testF45ResolutionNewHourInvalid() {
        let (r1, r2, _) = threeWay()
        let resolution = UPF.handoff(writer: UPF.w1, hour: h3, decision: 2, resolves: [r1.digest, r2.digest])
        let result = project(linked(Array(threeWriters.prefix(2)), handoffs: [r1, r2, resolution]))
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.group()?.tokens, 100)
    }

    // 46
    func testF46ResolutionReuseInvalid() {
        let (r1, r2, _) = threeWay()
        let first = UPF.handoff(writer: UPF.w1, hour: h, decision: 2, resolves: [r1.digest, r2.digest])
        let reuse = UPF.handoff(writer: UPF.w2, hour: h2, decision: 3, resolves: [r2.digest, first.digest])
        let result = project(linked(Array(threeWriters.prefix(2)), handoffs: [r1, r2, first, reuse]))
        XCTAssertEqual(result.state(UPF.subject)?.link, "bound")
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [first.digest])
        XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(result.state(UPF.w2)?.link, "rejected")
    }

    // 47
    func testF47DisagreeingResolutions() {
        let (r1, r2, _) = threeWay()
        let keepFirst = UPF.handoff(writer: UPF.w1, hour: h, decision: 2, resolves: [r1.digest, r2.digest])
        let keepSecond = UPF.handoff(writer: UPF.w2, hour: h2, decision: 2, resolves: [r1.digest, r2.digest])
        let writers = Array(threeWriters.prefix(2))
        let split = project(linked(writers, handoffs: [r1, r2, keepFirst, keepSecond]))
        XCTAssertEqual(split.state(UPF.subject)?.link, "conflict")
        let final = UPF.handoff(writer: UPF.w1, hour: h, decision: 3, resolves: [keepFirst.digest, keepSecond.digest])
        let settled = project(linked(writers, handoffs: [r1, r2, keepFirst, keepSecond, final]))
        XCTAssertEqual(settled.state(UPF.subject)?.link, "bound")
        XCTAssertEqual(settled.state(UPF.w2)?.link, "rejected")
    }

    // 48
    func testF48ResolutionKeepsFirst() {
        let (r1, r2, _) = threeWay()
        let resolution = UPF.handoff(writer: UPF.w1, hour: h, decision: 2, resolves: [r1.digest, r2.digest])
        let result = project(linked(Array(threeWriters.prefix(2)),
                                    events: [UPF.w2: [writerCopy(UPF.w2, t: h2 - 60, tokens: 5, id: "w2-0", cost: 50),
                                                      writerCopy(UPF.w2, t: h2 + 60, tokens: 9, id: "w2-1", cost: 90)]],
                                    handoffs: [r1, r2, resolution]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(result.state(UPF.w2)?.link, "rejected")
        XCTAssertEqual(result.device(UPF.w2)?.tokens, 9)
    }

    // 49
    func testF49SecondWriterAgainstContract() {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h)
        let writers = [UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2))]
        let events = [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)],
                      UPF.w2: [writerCopy(UPF.w2, t: h3, tokens: 4, id: "w2-1", cost: 40)]]
        let held = project(linked(writers, events: events, handoffs: [r1]))
        XCTAssertEqual(held.state(UPF.w2)?.link, "conflict")
        XCTAssertEqual(held.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(held.group()?.tokens, 109)
        let rejected = project(linked(writers, events: events,
                                      handoffs: [r1, UPF.handoff(writer: UPF.w2, hour: h2, binding: "reject")]))
        XCTAssertEqual(rejected.state(UPF.w2)?.link, "rejected")
        XCTAssertEqual(rejected.device(UPF.w2)?.tokens, 4)
        let confirmed = project(linked(writers, events: events, handoffs: [r1, UPF.handoff(writer: UPF.w2, hour: h2)],
                                       reference: applied([r1])))
        XCTAssertEqual(confirmed.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(confirmed.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(confirmed.state(UPF.w2)?.link, "conflict")
        XCTAssertEqual(confirmed.group()?.tokens, 109)
    }

    // 50
    func testF50RevokedBoundWriterContract() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h), revoked: true)],
                                    events: [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(result.group()?.tokens, 109)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 1)
    }

    // 51
    func testF51LaterMarkerIgnored() {
        for later in [marker(h3), nil] as [In.Marker?] {
            let result = project(linked([UPF.writer(UPF.w1, marker: later)],
                                        events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                        handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
            XCTAssertEqual(result.group()?.tokens, 109)
            XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
            if later != nil { XCTAssertTrue(result.diagnostics.contains { $0.hasPrefix("bound_marker_differs") }) }
        }
    }

    // 52
    func testF52UsageBeforeDeviceHeadHeld() {
        let events = [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]]
        let early = project(linked([UPF.writer(UPF.w1, verified: false)], events: events))
        XCTAssertNil(early.device(UPF.w1))
        XCTAssertTrue(early.writerRevisionDrafts.isEmpty)
        XCTAssertEqual(early.group()?.tokens, 130)
        let confirmed = project(linked([UPF.writer(UPF.w1, marker: marker(h))], events: events,
                                       handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(confirmed.group()?.tokens, 109)
    }

    // 52b: a writer whose contract already exists but whose device head is
    // not verified yet. v1 stays bounded at H, the writer's events are held,
    // and the legacy subject's days from the contract start are partial.
    func testF52bContractWriterWithUnverifiedHeadHeldFromStart() {
        let events = [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]]
        let result = project(linked([UPF.writer(UPF.w1, verified: false)], events: events,
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        // 100 before H counts; the fact at 16:00 is after H; the writer's 9 wait.
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertEqual(result.device(UPF.subject)?.tokens, 100)
        XCTAssertEqual(result.device(UPF.subject)?.partial, true)
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 1)
        XCTAssertNil(result.state(UPF.w1)?.timeZone)
        XCTAssertTrue(result.writerRevisionDrafts.isEmpty)
        XCTAssertTrue(result.diagnostics.contains { $0.hasPrefix("writer_device_head_missing") })
    }

    // 53
    func testF53PastHMarker() {
        let facts = [UPF.fact("a", t: h - 60, input: 100), UPF.fact("b", t: h + 60, input: 30), UPF.fact("c", t: h + 120, input: 20)]
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)], facts: facts))
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 2)
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.tokens, 50)
        XCTAssertEqual(result.group()?.tokens, 109)
    }

    // 54
    func testF54SuccessorNeedsRecovery() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h), revoked: true), UPF.writer(UPF.w2, marker: marker(h2))],
                                    events: [UPF.w2: [writerCopy(UPF.w2, t: h3, tokens: 4, id: "w2-1", cost: 40)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertEqual(result.state(UPF.w2)?.link, "needs_recovery")
        XCTAssertNil(result.device(UPF.w2))
        XCTAssertFalse(result.writerRevisionDrafts.contains { $0.subject == UPF.w2 })
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertEqual(result.group()?.partial, true)
    }

    // 55
    func testF55ConfirmAgain() {
        let lost = In.Reference(states: [UsageSummaryState(subject: UPF.subject, handoffs: [String(repeating: "N", count: 43)],
                                                           link: "bound", writers: [UPF.w1], requestDetail: "partial")])
        let writer = UPF.writer(UPF.w1, marker: marker(h))
        let events = [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]]
        let held = project(linked([writer], events: events, reference: lost))
        XCTAssertEqual(held.state(UPF.w1)?.link, "confirm_again")
        XCTAssertEqual(held.state(UPF.subject)?.partialFrom, "2026-12-20")
        let again = UPF.handoff(writer: UPF.w1, hour: h)
        let unproven = project(linked([writer], events: events, handoffs: [again], reference: lost))
        XCTAssertEqual(unproven.state(UPF.w1)?.link, "confirm_again")
        XCTAssertNil(unproven.device(UPF.w1))
    }

    // 56
    func testF56AppliedSetDecides() {
        let r1 = UPF.handoff(writer: UPF.w1, hour: h2)
        let r2 = UPF.handoff(writer: UPF.w2, hour: h)
        let writers = [UPF.writer(UPF.w1, marker: marker(h2)), UPF.writer(UPF.w2, marker: marker(h))]
        let events = [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)]]
        let with = project(linked(writers, events: events, handoffs: [r1, r2], reference: applied([r1])))
        XCTAssertEqual(with.state(UPF.w1)?.link, "bound")
        XCTAssertEqual(with.group()?.tokens, 109)
        let without = project(linked(writers, events: events, handoffs: [r1, r2]))
        XCTAssertEqual(without.state(UPF.w1)?.link, "conflict")
        XCTAssertEqual(without.state(UPF.w2)?.link, "conflict")
        XCTAssertEqual(without.group()?.tokens, 100)
    }

    // 56b: an applied set naming two records of a via that later conflicts
    // keeps both, whatever order their digests fall in (§ 9.3).
    func testF56bAppliedSetKeepsEveryRecord() {
        let writers = [UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2))]
        let events = [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)]]
        let late = UPF.handoff(writer: UPF.w2, hour: h2, owner: UPF.macB, claim: UPF.claimB)
        var orders: Set<Bool> = []
        for head in Int64(1)...64 where orders.count < 2 {
            let bind = UPF.handoff(writer: UPF.w1, hour: h, markerHead: head)
            let reject = UPF.handoff(writer: UPF.w2, hour: h2, binding: "reject", markerHead: 65 - head)
            let bindFirst = bind.digest < reject.digest
            guard orders.insert(bindFirst).inserted else { continue }
            let before = project(linked(writers, events: events, handoffs: [bind, reject]))
            XCTAssertEqual(Set(before.state(UPF.subject)?.handoffs ?? []), [bind.digest, reject.digest])
            let result = project(linked(writers, events: events, handoffs: [bind, reject, late],
                                        reference: applied([bind, reject])))
            XCTAssertEqual(result.state(UPF.subject)?.link, "conflict", "bind first: \(bindFirst)")
            XCTAssertEqual(result.state(UPF.w1)?.link, "bound", "bind first: \(bindFirst)")
            XCTAssertEqual(result.state(UPF.w2)?.link, "rejected", "bind first: \(bindFirst)")
            XCTAssertEqual(result.group()?.tokens, 109, "bind first: \(bindFirst)")
            XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 1, "bind first: \(bindFirst)")
            XCTAssertEqual(result.group()?.partial, true)
        }
        XCTAssertEqual(orders, [true, false])
    }

    // 56c: an applied set whose records no longer agree falls back to the
    // no-decision rule: every writer held, legacy facts bounded by the
    // earliest conflicting bind (§ 9.3).
    func testF56cDisagreeingAppliedSetFallsBack() {
        let writers = [UPF.writer(UPF.w1, marker: marker(h)), UPF.writer(UPF.w2, marker: marker(h2))]
        let events = [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)]]
        let r1 = UPF.handoff(writer: UPF.w1, hour: h)
        let r2 = UPF.handoff(writer: UPF.w2, hour: h2)
        let result = project(linked(writers, events: events, handoffs: [r1, r2], reference: applied([r1, r2])))
        XCTAssertEqual(result.state(UPF.w1)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.w2)?.link, "conflict")
        XCTAssertEqual(result.group()?.tokens, 100)
    }

    // 56f: § 9.3 case (b). The applied set survives the conflict and holds
    // rejects only: v1 has no upper bound, the rejected writer counts as its
    // own device, and days from the earliest conflict hour are partial.
    func testF56fAppliedRejectOnlyConflictLeavesV1Unbounded() {
        let reject = UPF.handoff(writer: UPF.w2, hour: h, binding: "reject")
        let bind = UPF.handoff(writer: UPF.w2, hour: h, owner: UPF.macB, claim: UPF.claimB)
        let result = project(linked([UPF.writer(UPF.w2, marker: marker(h))],
                                    events: [UPF.w2: [writerCopy(UPF.w2, t: h + 1800, tokens: 200, id: "w2-1", cost: 2000)]],
                                    handoffs: [reject, bind], reference: applied([reject], writers: [UPF.w2]),
                                    facts: [UPF.fact("after", t: h + 3600, input: 100)]))
        // 100 from v1 after 12:00 (no bound) + 200 from w2 as its own subject.
        XCTAssertEqual(result.group()?.tokens, 300)
        XCTAssertEqual(result.group()?.micros, 2000)
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertEqual(result.device(UPF.subject)?.tokens, 100)
        XCTAssertEqual(result.device(UPF.w2)?.tokens, 200)
        XCTAssertEqual(result.state(UPF.w2)?.link, "rejected")
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [reject.digest])
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w2])
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 0)
    }

    // 56g: § 9.3 case (c) between rejects only. Nothing applied, two rejects
    // of one writer at different hours and no bind tip: no bound on v1, the
    // writer held, days from the earliest conflict hour partial.
    func testF56gConflictBetweenRejectsHasNoBound() {
        let early = UPF.handoff(writer: UPF.w1, hour: h, binding: "reject")
        let later = UPF.handoff(writer: UPF.w1, hour: h2, binding: "reject", owner: UPF.macB, claim: UPF.claimB)
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [early, later]))
        // Both v1 facts count (100 at 11:00, 30 at 16:00); the writer's 9 wait.
        XCTAssertEqual(result.group()?.tokens, 130)
        XCTAssertEqual(result.group()?.partial, true)
        XCTAssertEqual(result.device(UPF.subject)?.tokens, 130)
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.state(UPF.w1)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.subject)?.link, "conflict")
        XCTAssertEqual(result.state(UPF.subject)?.handoffs, [])
        XCTAssertEqual(result.state(UPF.subject)?.writers, [UPF.w1])
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-20")
        XCTAssertEqual(result.differenceReport[UPF.subject]?.afterHandoff.facts, 0)
    }

    // 56d: a replayed handoff copy under an owner without the record's
    // claim never shadows the original, in either order (§ 4.7).
    func testF56dReplayedHandoffCopy() {
        let original = UPF.handoff(writer: UPF.w1, hour: h)
        let replay = UPF.handoff(writer: UPF.w1, hour: h, owner: UPF.macB, claim: UPF.claimA)
        XCTAssertEqual(replay.digest, original.digest)
        let events = [UPF.w1: [writerCopy(t: h3, tokens: 9, id: "w-1", cost: 90)]]
        for handoffs in [[replay, original], [original, replay]] {
            let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))], events: events, handoffs: handoffs))
            XCTAssertEqual(result.state(UPF.w1)?.link, "bound")
            XCTAssertEqual(result.group()?.tokens, 109)
        }
    }

    // 56e: a withdrawal republished by a writer never shadows the full
    // Mac's own, in either order (§ 4.6).
    func testF56eReplayedRevisionCopy() {
        let root = UPF.revision()
        let withdraw = UPF.consent(root)
        let replay = UPF.consent(root, owner: UPF.w1)
        XCTAssertEqual(replay.digest, withdraw.digest)
        for consents in [[replay, withdraw], [withdraw, replay]] {
            let result = project(linked([UPF.writer(UPF.w1)], subjects: [root], consents: consents))
            XCTAssertEqual(result.state(UPF.subject)?.history, "withdrawn")
        }
    }

    // 57
    func testF57WithdrawnAfterContract() {
        let root = UPF.revision(zone: "Asia/Tokyo")
        let withdraw = UPF.consent(root)
        let late = UPF.at("2026-12-20T20")
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: late, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)], subjects: [root], consents: [withdraw]))
        XCTAssertNil(result.group(.codex, "2026-12-20"))
        XCTAssertEqual(result.group(.codex, "2026-12-21")?.tokens, 9)
        XCTAssertEqual(result.device(UPF.w1, .codex, "2026-12-21")?.tokens, 9)
        XCTAssertEqual(result.state(UPF.w1)?.timeZone, "Asia/Tokyo")
        XCTAssertEqual(result.state(UPF.subject)?.history, "withdrawn")
    }

    // 58
    func testF58BoundWriterOnce() {
        let result = project(linked([UPF.writer(UPF.w1, marker: marker(h))],
                                    events: [UPF.w1: [writerCopy(t: h + 60, tokens: 9, id: "w-1", cost: 90)]],
                                    handoffs: [UPF.handoff(writer: UPF.w1, hour: h)]))
        XCTAssertNil(result.device(UPF.w1))
        XCTAssertEqual(result.group()?.tokens, 109)
        XCTAssertNil(result.state(UPF.w1)?.timeZone)
        XCTAssertEqual(result.state(UPF.subject)?.requestDetail, "partial")
        XCTAssertTrue(result.writerRevisionDrafts.isEmpty)
    }

    // MARK: Coverage states

    private let fact20 = UPF.fact("a", t: UPF.at("2026-12-20T03"), input: 100)

    // 60
    func testF60MalformedLegacyHourFailsCheck() {
        func part(_ facts: [SyncJSON], hour: String) -> SyncJSON {
            .object(["schema": .int(1), "kind": .string("usage_legacy_hour"),
                     "id": .string("v1/\(UPF.subject)/codex/\(hour)/0"), "subject": .string(UPF.subject),
                     "via": .string(UPF.producer), "tool": .string("codex"), "hour": .string(hour + ":00:00Z"),
                     "facts": .array(facts)])
        }
        let good = part([UPF.factJSON(lid: UPF.lid("a"), t: UPF.at("2026-12-20T03"), input: 100)], hour: "2026-12-20T03")
        let bad = part([UPF.factJSON(lid: UPF.lid("b"), t: UPF.at("2026-12-20T09"), input: 5)], hour: "2026-12-20T04")
        let decoded = [good, bad].compactMap(In.legacyHour)
        XCTAssertEqual(decoded.count, 1)
        let facts = decoded.flatMap(\.facts)
        let coverage = UPF.coverage(facts, count: 2)
        let result = project(UPF.input(devices: legacyDevices, full: [UPF.macA: UPF.covered()],
                                       feeds: [UPF.feed(facts, coverage: coverage)], subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.history, "unknown")
        XCTAssertEqual(result.state(UPF.subject)?.historyReason, "coverage_missing")
        XCTAssertEqual(result.group()?.tokens, 100)
        XCTAssertTrue(result.trusted.isEmpty)
    }

    // 62
    func testF62BackfillPartial() {
        let coverage = UPF.coverage([fact20], state: "backfilling", forwarded: UPF.at("2026-12-21T05"))
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([fact20], coverage: coverage)],
                                       subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.history, "importing")
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-21")
        XCTAssertEqual(result.state(UPF.subject)?.forwardedThrough, UPF.at("2026-12-21T05"))
        XCTAssertEqual(result.group()?.partial, false)
        XCTAssertEqual(result.group()?.tokens, 100)
        // Q1: no usage of the subject from 2026-12-21, so no records there.
        for day in ["2026-12-21", "2026-12-22", "2026-12-23"] {
            XCTAssertNil(result.group(.codex, day), day)
        }
    }

    // 62b: a backfill that has forwarded nothing yet. The unknown range is
    // authoritative in the state record; with no fact and no writer there is
    // no tool to mark, so no day record exists for the subject, and another
    // device's complete record on the same day stays complete.
    func testF62bEmptyBackfillMarksStateNotDays() {
        let forwarded = UPF.at("2026-12-22T05")
        let empty = UPF.coverage([], state: "backfilling", forwarded: forwarded)
        XCTAssertEqual(empty.factCount, 0)
        let result = project(UPF.input(devices: legacyDevices, full: [UPF.macA: UPF.covered(day: "2026-12-22")],
                                       feeds: [UPF.feed([], coverage: empty)], subjects: [UPF.revision()]))
        let state = result.state(UPF.subject)
        XCTAssertEqual(state?.history, "importing")
        XCTAssertEqual(state?.partialFrom, "2026-12-22")
        XCTAssertEqual(state?.forwardedThrough, forwarded)
        XCTAssertFalse(result.days.contains { $0.subject == UPF.subject })
        XCTAssertEqual(result.device(UPF.macA, .codex, "2026-12-22")?.partial, false)
        XCTAssertEqual(result.device(UPF.macA, .codex, "2026-12-22")?.tokens, 100)
        XCTAssertEqual(result.group(.codex, "2026-12-22")?.partial, false)
        XCTAssertNil(result.group(.codex, "2026-12-23"))
    }

    // 63
    func testF63NotStarted() {
        let none = project(UPF.input(devices: legacyDevices, subjects: [UPF.revision()]))
        XCTAssertEqual(none.state(UPF.subject)?.history, "unknown")
        XCTAssertEqual(none.state(UPF.subject)?.historyReason, "not_started")
        XCTAssertTrue(none.days.isEmpty)
        let empty = UPF.coverage([], state: "backfilling", forwarded: nil)
        let nulls = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([], coverage: empty)], subjects: [UPF.revision()]))
        XCTAssertEqual(nulls.state(UPF.subject)?.historyReason, "not_started")
        XCTAssertTrue(nulls.days.isEmpty)
    }

    // 64
    func testF64RevisionMissing() {
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([fact20])]))
        let state = result.state(UPF.subject)
        XCTAssertEqual(state?.history, "unknown")
        XCTAssertEqual(state?.historyReason, "revision_missing")
        XCTAssertNil(state?.revision)
        XCTAssertNil(state?.timeZone)
        XCTAssertTrue(result.days.isEmpty)
    }

    // 65
    func testF65PendingPartial() {
        let old = UPF.at("2026-12-18T03")
        let coverage = UPF.coverage([fact20], state: "catching_up", pending: [.init(from: old, to: old + 3600)])
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([fact20], coverage: coverage)],
                                       subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.gaps, [.init(first: "2026-12-18", last: "2026-12-18")])
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-23")
        // Q1: the subject's only usage is on 2026-12-20, outside both ranges.
        XCTAssertNil(result.group(.codex, "2026-12-18"))
        XCTAssertNil(result.group(.codex, "2026-12-19"))
        XCTAssertNil(result.group(.codex, "2026-12-23"))
        XCTAssertEqual(result.group()?.partial, false)
    }

    // MARK: Final days

    private let frozenDay = "2025-11-20"

    // 68
    func testF68DayFreezes() {
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: 50, micros: 500)],
                           tokenDays: [UPF.ledger(frozenDay, tokens: 50)])
        let event = writerCopy(t: UPF.at("2025-11-20T10"), tokens: 5, id: "w-1", cost: 50)
        let first = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: full],
                                      writers: [UPF.w1: [event]]))
        let group = first.group(.codex, frozenDay)
        XCTAssertEqual(group?.final, "frozen")
        XCTAssertNil(group?.finalReason)
        XCTAssertEqual(group?.tokens, 55)
        XCTAssertNotNil(first.fingerprints[group?.id ?? ""])
        let later = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], full: [UPF.macA: full],
                                      reference: In.Reference(days: first.days, states: first.states,
                                                              fingerprints: first.fingerprints),
                                      now: UPF.now + 3 * 86_400))
        XCTAssertEqual(later.group(.codex, frozenDay), group)
        XCTAssertEqual(later.device(UPF.w1, .codex, frozenDay)?.final, "frozen")
    }

    // 69
    func testF69LateFreeze() {
        let full = In.Full(costCoverage: true, tokenCoverage: true,
                           costDays: [UPF.cost("2025-11-15", tokens: 10, micros: 100), UPF.cost("2025-11-16", tokens: 20, micros: 200)])
        let published = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: "2025-11-15", micros: 770, tokens: 77,
                                        ledgerTokens: 77, sources: ["full_snapshot"])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: full],
                                       reference: In.Reference(days: [published])))
        XCTAssertEqual(result.group(.codex, "2025-11-15")?.tokens, 77)
        XCTAssertEqual(result.group(.codex, "2025-11-15")?.final, "frozen")
        XCTAssertNil(result.group(.codex, "2025-11-15")?.finalReason)
        XCTAssertEqual(result.group(.codex, "2025-11-16")?.tokens, 20)
        XCTAssertEqual(result.group(.codex, "2025-11-16")?.finalReason, "late")
        XCTAssertEqual(result.device(UPF.macA, .codex, "2025-11-15")?.finalReason, "late")
    }

    private func frozenLegacy(_ facts: [In.LegacyFact], rowTokens: Int64 = 50, subjects: [In.SubjectRevision]? = nil,
                              consents: [SyncUsageSummary.Consent] = [], reference: In.Reference = .empty) -> In {
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: rowTokens, micros: 500)],
                           tokenDays: [UPF.ledger(frozenDay, tokens: rowTokens)])
        return UPF.input(devices: legacyDevices, full: [UPF.macA: full], feeds: [UPF.feed(facts)],
                         subjects: subjects ?? [UPF.revision()], consents: consents, reference: reference)
    }

    // 70
    func testF70FrozenRegenerate() {
        let a = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let b = UPF.fact("new", t: UPF.at("2025-11-20T04"), input: 3)
        let first = project(frozenLegacy([a, fact20]))
        let reference = In.Reference(days: first.days, states: first.states, fingerprints: first.fingerprints)
        XCTAssertEqual(first.group(.codex, frozenDay)?.tokens, 57)
        let more = project(frozenLegacy([a, b, fact20], reference: reference))
        XCTAssertEqual(more.group(.codex, frozenDay)?.final, "regenerate")
        XCTAssertEqual(more.group(.codex, frozenDay)?.finalReason, "new_history")
        XCTAssertEqual(more.group(.codex, frozenDay)?.tokens, 57)
        XCTAssertEqual(more.device(UPF.subject, .codex, frozenDay)?.finalReason, "new_history")
        XCTAssertEqual(more.device(UPF.macA, .codex, frozenDay)?.final, "frozen")
        let corrected = project(frozenLegacy([a, fact20], rowTokens: 60, reference: reference))
        XCTAssertEqual(corrected.group(.codex, frozenDay)?.finalReason, "correction")
        XCTAssertEqual(corrected.device(UPF.macA, .codex, frozenDay)?.finalReason, "correction")
        XCTAssertEqual(corrected.device(UPF.macA, .codex, frozenDay)?.tokens, 50)
    }

    // 70b: a legacy subject outside the scope when the day froze (no
    // revision yet) that now contributes is a scope change, not new history.
    // Its new device record is generated by the first-finalisation rule and
    // the frozen group record keeps its amounts.
    func testF70bNewcomerIsScopeChange() {
        let a = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let first = project(frozenLegacy([a], subjects: []))
        let group = first.group(.codex, frozenDay)
        XCTAssertEqual(group?.tokens, 50)
        let snapshot = first.fingerprints[group?.id ?? ""]?.scope
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(first.scopeSnapshots[snapshot ?? ""], [UPF.macA, UPF.macB])
        XCTAssertNil(first.device(UPF.subject, .codex, frozenDay))

        let later = project(frozenLegacy([a], reference: UPF.published(first)))
        XCTAssertEqual(later.group(.codex, frozenDay)?.final, "regenerate")
        XCTAssertEqual(later.group(.codex, frozenDay)?.finalReason, "scope_change")
        XCTAssertEqual(later.group(.codex, frozenDay)?.tokens, 50)
        XCTAssertEqual(later.group(.codex, frozenDay)?.models, group?.models)
        let fresh = later.device(UPF.subject, .codex, frozenDay)
        XCTAssertEqual(fresh?.final, "frozen")
        XCTAssertNil(fresh?.finalReason)
        XCTAssertEqual(fresh?.tokens, 7)
        XCTAssertEqual(later.device(UPF.macA, .codex, frozenDay)?.final, "frozen")
        // The group still refers to the old snapshot; the new record to one
        // that lists the subject. Both travel with the result.
        let newSnapshot = later.fingerprints[fresh?.id ?? ""]?.scope
        XCTAssertNotEqual(newSnapshot, snapshot)
        XCTAssertEqual(later.fingerprints[group?.id ?? ""]?.scope, snapshot)
        XCTAssertEqual(later.scopeSnapshots[newSnapshot ?? ""], [UPF.macA, UPF.macB, UPF.subject].sorted {
            $0.utf8.lexicographicallyPrecedes($1.utf8)
        })
        XCTAssertNotNil(later.scopeSnapshots[snapshot ?? ""])
    }

    // 70c: a legacy subject that was already shared when the day froze but
    // had no facts on it: its first facts for that day are new history.
    func testF70cMemberFirstFactsAreNewHistory() {
        let a = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let first = project(frozenLegacy([fact20]))
        let group = first.group(.codex, frozenDay)
        XCTAssertNil(first.fingerprints[group?.id ?? ""]?.legacy[UPF.subject])
        let later = project(frozenLegacy([a, fact20], reference: UPF.published(first)))
        XCTAssertEqual(later.group(.codex, frozenDay)?.final, "regenerate")
        XCTAssertEqual(later.group(.codex, frozenDay)?.finalReason, "new_history")
        XCTAssertEqual(later.group(.codex, frozenDay)?.tokens, 50)
        XCTAssertEqual(later.device(UPF.subject, .codex, frozenDay)?.final, "frozen")
        XCTAssertEqual(later.device(UPF.subject, .codex, frozenDay)?.tokens, 7)
    }

    // 70d: full devices on a frozen day. Changed rows of a listed device are
    // a correction; the first rows of a device that was on the roster when
    // the day froze are new history; a device that joined later is a scope
    // change. The group amounts never move.
    func testF70dFullDeviceReasons() {
        func full(_ tokens: Int64) -> In.Full {
            In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: tokens, micros: tokens * 10)],
                    tokenDays: [UPF.ledger(frozenDay, tokens: tokens)])
        }
        let first = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [UPF.macA: full(50)]))
        XCTAssertEqual(first.group(.codex, frozenDay)?.tokens, 50)
        let reference = UPF.published(first)
        let corrected = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)], full: [UPF.macA: full(60)],
                                          reference: reference))
        XCTAssertEqual(corrected.group(.codex, frozenDay)?.finalReason, "correction")
        XCTAssertEqual(corrected.group(.codex, frozenDay)?.tokens, 50)
        let member = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                                       full: [UPF.macA: full(50), UPF.macB: full(20)], reference: reference))
        XCTAssertEqual(member.group(.codex, frozenDay)?.finalReason, "new_history")
        XCTAssertEqual(member.group(.codex, frozenDay)?.tokens, 50)
        XCTAssertEqual(member.device(UPF.macB, .codex, frozenDay)?.final, "frozen")
        XCTAssertEqual(member.device(UPF.macB, .codex, frozenDay)?.tokens, 20)
        let joined = project(UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC)],
                                       full: [UPF.macA: full(50), UPF.macC: full(20)], reference: reference))
        XCTAssertEqual(joined.group(.codex, frozenDay)?.finalReason, "scope_change")
        XCTAssertEqual(joined.group(.codex, frozenDay)?.tokens, 50)
        XCTAssertEqual(joined.device(UPF.macC, .codex, frozenDay)?.final, "frozen")
    }

    // 70e: after a takeover, a device record that did not exist is generated
    // for a frozen day and the inherited group record is carried unchanged.
    func testF70eNewDeviceRecordAfterTakeover() {
        let a = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let first = project(frozenLegacy([a], subjects: []))
        let group = first.group(.codex, frozenDay)
        var takeover = frozenLegacy([a], rowTokens: 80)
        takeover.reference = In.Reference(days: first.days, states: first.states, inherited: true)
        takeover.term = .init(startedAt: UPF.now, inheritanceVerified: true)
        let second = project(takeover)
        XCTAssertEqual(second.group(.codex, frozenDay), group)
        XCTAssertEqual(second.device(UPF.subject, .codex, frozenDay)?.final, "frozen")
        XCTAssertEqual(second.device(UPF.subject, .codex, frozenDay)?.tokens, 7)
        XCTAssertEqual(second.device(UPF.macA, .codex, frozenDay)?.tokens, 50)
    }

    // 70f: first generation cannot bypass a range already declared
    // unrecoverable, even for a subject that has no record there yet.
    func testF70fUnrecoverableBlocksFirstGeneration() {
        let a = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let result = project(frozenLegacy([a, fact20], reference: In.Reference(unrecoverableThrough: frozenDay)))
        XCTAssertEqual(result.unrecoverableThrough, frozenDay)
        XCTAssertFalse(result.days.contains { $0.day == frozenDay })
        XCTAssertEqual(result.device(UPF.subject)?.tokens, 100)
    }

    // 71
    func testF71WithdrawnFrozenUnavailable() {
        let a = UPF.fact("old", t: UPF.at("2025-11-20T03"), input: 7)
        let first = project(frozenLegacy([a, fact20]))
        let root = UPF.revision()
        let withdraw = UPF.consent(root)
        let result = project(frozenLegacy([a, fact20], subjects: [root], consents: [withdraw],
                                          reference: In.Reference(days: first.days, states: first.states,
                                                                  fingerprints: first.fingerprints)))
        for record in [result.device(UPF.subject, .codex, frozenDay), result.group(.codex, frozenDay)] {
            XCTAssertEqual(record?.final, "unavailable")
            XCTAssertEqual(record?.finalReason, "withdrawn")
            XCTAssertEqual(record?.tokens, 0)
            XCTAssertEqual(record?.models, [])
            XCTAssertEqual(record?.partial, true)
        }
        XCTAssertEqual(result.device(UPF.macA, .codex, frozenDay)?.final, "frozen")
        XCTAssertNil(result.group())
        XCTAssertNil(result.device(UPF.subject))
    }

    // 72
    func testF72AwaitingLink() {
        let h0 = UPF.at("2025-11-20T05")
        let writer = UPF.writer(UPF.w1, marker: marker(h0))
        let events = [UPF.w1: [writerCopy(t: UPF.at("2025-11-20T10"), tokens: 5, id: "w-old", cost: 50),
                               writerCopy(t: UPF.at("2026-12-20T20"), tokens: 9, id: "w-new", cost: 90)]]
        let zone = [UPF.revision(zone: "Asia/Tokyo")]
        let own = project(UPF.input(devices: legacyDevices + [writer], writers: events))
        XCTAssertEqual(own.group(.codex, frozenDay)?.final, "frozen")
        let reference = In.Reference(days: own.days, states: own.states, fingerprints: own.fingerprints)
        let waiting = project(linked([writer], events: events, subjects: zone, reference: reference, facts: [fact20]))
        XCTAssertEqual(waiting.state(UPF.w1)?.link, "waiting")
        XCTAssertEqual(waiting.group(.codex, frozenDay)?.final, "regenerate")
        XCTAssertEqual(waiting.group(.codex, frozenDay)?.finalReason, "awaiting_link")
        XCTAssertEqual(waiting.group(.codex, frozenDay)?.tokens, 5)
        XCTAssertEqual(waiting.device(UPF.w1, .codex, frozenDay)?.finalReason, "awaiting_link")
        // Q1: the waiting writer's usage is held, the subject has none of its
        // own on 2026-12-21, so no record is written there.
        XCTAssertNil(waiting.group(.codex, "2026-12-21"))
        XCTAssertEqual(waiting.state(UPF.subject)?.partialFrom, "2025-11-20")
        let bound = project(linked([writer], events: events, handoffs: [UPF.handoff(writer: UPF.w1, hour: h0)],
                                   subjects: zone, reference: reference, facts: [fact20]))
        XCTAssertEqual(bound.group(.codex, frozenDay)?.finalReason, "scope_change")
        XCTAssertEqual(bound.group(.codex, frozenDay)?.tokens, 5)
        XCTAssertEqual(bound.group(.codex, "2026-12-21")?.tokens, 9)
        XCTAssertEqual(bound.device(UPF.subject, .codex, "2026-12-21")?.tokens, 9)
        XCTAssertNil(bound.device(UPF.w1, .codex, "2026-12-20"))
    }

    // 59: a writer that appeared as its own device and was bound later.
    // Its frozen device records stay under its UUID; its non-final days move
    // under the legacy subject; a subject record that did not exist on the
    // frozen day is generated by the first-finalisation rule.
    func testF59OwnDeviceBoundLater() {
        let h0 = UPF.at("2025-11-20T05")
        let events = [UPF.w1: [writerCopy(t: UPF.at("2025-11-20T10"), tokens: 5, id: "w-old", cost: 50),
                               writerCopy(t: UPF.at("2026-12-20T20"), tokens: 9, id: "w-new", cost: 90)]]
        let own = project(linked([UPF.writer(UPF.w1)], events: events, facts: [fact20]))
        XCTAssertEqual(own.state(UPF.w1)?.link, "none")
        let frozenOwn = own.device(UPF.w1, .codex, frozenDay)
        XCTAssertEqual(frozenOwn?.final, "frozen")
        XCTAssertEqual(frozenOwn?.tokens, 5)
        XCTAssertEqual(own.device(UPF.w1)?.tokens, 9)
        XCTAssertEqual(own.group(.codex, frozenDay)?.tokens, 5)

        let bound = project(linked([UPF.writer(UPF.w1, marker: marker(h0))], events: events,
                                   handoffs: [UPF.handoff(writer: UPF.w1, hour: h0)],
                                   reference: UPF.published(own), facts: [fact20]))
        XCTAssertEqual(bound.state(UPF.w1)?.link, "bound")
        // Frozen: the writer's own record, byte for byte.
        XCTAssertEqual(bound.device(UPF.w1, .codex, frozenDay), frozenOwn)
        // Non-final: under the legacy subject now, not the writer.
        XCTAssertNil(bound.device(UPF.w1))
        XCTAssertEqual(bound.device(UPF.subject)?.tokens, 9)
        XCTAssertEqual(bound.group()?.tokens, 9)
        // New subject record on the frozen day: frozen on first generation.
        XCTAssertEqual(bound.device(UPF.subject, .codex, frozenDay)?.final, "frozen")
        XCTAssertNil(bound.device(UPF.subject, .codex, frozenDay)?.finalReason)
        XCTAssertEqual(bound.device(UPF.subject, .codex, frozenDay)?.tokens, 5)
        // The group record keeps its amounts and reports the link.
        XCTAssertEqual(bound.group(.codex, frozenDay)?.tokens, 5)
        let adopted = AdoptedUsage(digest: "bound", days: bound.days, states: bound.states)
        let card = adopted.devices[UPF.subject]?.filter { $0.day == frozenDay && $0.tool == .codex }
        XCTAssertEqual(card?.map(\.tokens), [5])
        XCTAssertEqual(bound.group(.codex, frozenDay)?.final, "regenerate")
        XCTAssertEqual(bound.group(.codex, frozenDay)?.finalReason, "scope_change")
    }

    // 73
    func testF73CustomFinalDays() {
        let full = In.Full(costCoverage: true, tokenCoverage: true,
                           costDays: [UPF.cost(frozenDay, tokens: 50, micros: 500), UPF.cost(tokens: 10, micros: 100)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: full], scope: .custom([UPF.macA])))
        XCTAssertEqual(result.expiredDays, [frozenDay])
        XCTAssertNil(result.group(.codex, frozenDay))
        XCTAssertEqual(result.group()?.tokens, 10)
    }

    private func negativeDeduction(rowA: Int64) -> In {
        let id = UPF.event(UPF.macA, id: "req-1", t: UPF.at("2025-11-20T10"), tokens: 100, basis: 1000, sourceDay: frozenDay)
        var idB = id
        idB.owner = UPF.macB
        func full(_ tokens: Int64, _ event: In.Event) -> In.Full {
            In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(frozenDay, tokens: tokens, micros: tokens * 10)],
                    tokenDays: [UPF.ledger(frozenDay, tokens: tokens)], events: [event])
        }
        return UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.writer(UPF.w1)],
                         full: [UPF.macA: full(rowA, id), UPF.macB: full(100, idB)],
                         writers: [UPF.w1: [writerCopy(t: UPF.at("2025-11-20T11"), tokens: 20, id: "w-1", cost: 200)]])
    }

    // 74: a negative frozen adjustment survives a takeover.
    func testF74InheritNegativeDeduction() {
        let first = project(negativeDeduction(rowA: 100))
        XCTAssertEqual(first.group(.codex, frozenDay)?.tokens, 120)
        var takeover = negativeDeduction(rowA: 230)
        takeover.reference = In.Reference(days: first.days, states: first.states, inherited: true)
        takeover.term = .init(startedAt: UPF.now, inheritanceVerified: true)
        let second = project(takeover)
        XCTAssertEqual(second.group(.codex, frozenDay)?.tokens, 120)
        XCTAssertEqual(second.group(.codex, frozenDay)?.final, "frozen")
    }

    // 75
    func testF75InheritMissedFreeze() {
        let day = "2025-11-21"
        let inherited = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: day, micros: 550, tokens: 55,
                                        ledgerTokens: 55, sources: ["full_snapshot"])
        let full = In.Full(costCoverage: true, tokenCoverage: true, costDays: [UPF.cost(day, tokens: 10, micros: 100)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: full],
                                       reference: In.Reference(days: [inherited], inherited: true),
                                       term: .init(startedAt: UPF.now, inheritanceVerified: true)))
        XCTAssertEqual(result.group(.codex, day)?.tokens, 55)
        XCTAssertEqual(result.group(.codex, day)?.final, "frozen")
        XCTAssertNil(result.group(.codex, day)?.finalReason)
    }

    // 76
    func testF76UnrecoverableThrough() {
        let full = In.Full(costCoverage: true, tokenCoverage: true,
                           costDays: [UPF.cost(frozenDay, tokens: 50, micros: 500), UPF.cost(tokens: 10, micros: 100)])
        let result = project(UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: full],
                                       term: .init(startedAt: UPF.now, inheritanceVerified: false)))
        XCTAssertEqual(result.unrecoverableThrough, "2025-11-21")
        XCTAssertNil(result.group(.codex, frozenDay))
        XCTAssertEqual(result.group()?.tokens, 10)
    }

    // 82
    func testF82RestoreImporting() {
        let root = UPF.revision()
        let withdraw = UPF.consent(root)
        let restore = UPF.consent(root, restore: withdraw)
        let consents = [withdraw, restore]
        let fresh = UPF.coverage([], state: "backfilling", forwarded: nil)
        let started = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([], coverage: fresh)], subjects: [root], consents: consents))
        XCTAssertEqual(started.state(UPF.subject)?.historyReason, "not_started")
        let batch = UPF.coverage([fact20], state: "backfilling", forwarded: UPF.at("2026-12-22T00"))
        let importing = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([fact20], coverage: batch)], subjects: [root], consents: consents))
        XCTAssertEqual(importing.state(UPF.subject)?.history, "importing")
        XCTAssertEqual(importing.state(UPF.subject)?.revision?.digest, root.digest)
        XCTAssertEqual(importing.state(UPF.subject)?.grant, restore.digest)
        XCTAssertEqual(importing.group()?.tokens, 100)
        XCTAssertEqual(importing.state(UPF.subject)?.partialFrom, "2026-12-22")
    }

    // 83
    func testF83EmptyLedgerNotUnknown() {
        let complete = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([], coverage: UPF.coverage([]))],
                                         subjects: [UPF.revision()]))
        XCTAssertEqual(complete.state(UPF.subject)?.history, "complete")
        let hour = UPF.at("2026-12-19T02")
        let onlyBounds = UPF.coverage([], state: "gap", gaps: [.init(from: hour, to: hour + 3600, reason: "out_of_bounds")],
                                      outOfBounds: 2)
        let gap = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([], coverage: onlyBounds)],
                                    subjects: [UPF.revision()]))
        XCTAssertEqual(gap.state(UPF.subject)?.history, "gap")
        XCTAssertEqual(gap.state(UPF.subject)?.historyReason, "out_of_bounds")
    }

    // 85
    func testF85StoragePauseImporting() {
        let forwarded = UPF.at("2026-12-22T06")
        let paused = UPF.coverage([fact20], state: "backfilling", forwarded: forwarded,
                                  gaps: [.init(from: forwarded, to: nil, reason: "storage_limit")])
        let result = project(UPF.input(devices: legacyDevices, feeds: [UPF.feed([fact20], coverage: paused)],
                                       subjects: [UPF.revision()]))
        XCTAssertEqual(result.state(UPF.subject)?.history, "importing")
        XCTAssertEqual(result.state(UPF.subject)?.historyReason, "storage_limit")
        XCTAssertEqual(result.state(UPF.subject)?.partialFrom, "2026-12-22")
        // Q1: no usage of the subject on 2026-12-22, so no record there.
        XCTAssertNil(result.group(.codex, "2026-12-22"))
    }

    // MARK: Stage 2 acceptance

    /// § 11 stage 2: two fulls at 100, a deduction of 100 and a writer at 20
    /// give 120, inherited at 120 when the full baseline moves to 230.
    func testStageTwoAcceptanceExample() {
        let first = project(negativeDeduction(rowA: 100))
        let frozen = first.group(.codex, frozenDay)
        XCTAssertEqual(frozen?.tokens, 120)
        XCTAssertEqual(frozen?.micros, 1200)
        XCTAssertEqual(first.device(UPF.macB, .codex, frozenDay)?.tokens, 100)
        var takeover = negativeDeduction(rowA: 230)
        takeover.reference = In.Reference(days: first.days, states: first.states, inherited: true)
        takeover.term = .init(startedAt: UPF.now, inheritanceVerified: true)
        let second = project(takeover)
        XCTAssertEqual(second.group(.codex, frozenDay), frozen)
        guard case let .success(fresh) = UsageProjection.run(negativeDeduction(rowA: 230)) else { return XCTFail() }
        XCTAssertEqual(fresh.group(.codex, frozenDay)?.tokens, 250)
    }
}
