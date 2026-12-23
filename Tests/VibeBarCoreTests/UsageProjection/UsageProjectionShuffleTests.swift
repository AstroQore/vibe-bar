@testable import VibeBarCore
import XCTest

/// Arrival order, commit splitting and page boundaries leave the output
/// byte-identical, on a scenario that exercises every step at once.
final class UsageProjectionShuffleTests: UsageProjectionTestCase {
    static func busyInput() -> UsageSummaryInput {
        let h = UPF.at("2026-12-20T12")
        let day = UPF.day
        func shared(_ owner: String, _ id: String, parser: Int64 = 1, status: String? = nil, key: String = "k") -> In.Event {
            UPF.event(owner, id: id, t: UPF.at("2026-12-20T09"), tokens: 30, basis: 300, sourceDay: day, parser: parser,
                      key: key, status: status)
        }
        let a = In.Full(costCoverage: true, tokenCoverage: true,
                        costDays: [UPF.cost(tokens: 200, micros: 2000, models: [("model-a", 150, 1500), ("model-b", 50, 500)]),
                                   UPF.cost(tool: .cursor, tokens: 500, micros: 6_000_000, account: "acct-a"),
                                   UPF.cost(tool: .grok, tokens: 900, micros: 0, models: [("Grok Build", 900, 0)],
                                            account: "gx-ws1-Grok-Build"),
                                   UPF.cost("2025-11-20", tokens: 40, micros: 400)],
                        tokenDays: [UPF.ledger(tokens: 200), UPF.ledger("2025-11-20", tokens: 40)],
                        events: [shared(UPF.macA, "r1"), shared(UPF.macA, "r2", key: "k2")])
        let b = In.Full(costCoverage: true, tokenCoverage: false,
                        costDays: [UPF.cost(tokens: 100, micros: 1000), UPF.cost(tool: .cursor, tokens: 550, micros: 5_000_000,
                                                                                account: "acct-a")],
                        events: [shared(UPF.macB, "r1", parser: 2, status: "failed"), shared(UPF.macB, "r1", key: "k3")])
        let c = In.Full(costCoverage: false, tokenCoverage: true, costDays: [UPF.cost(tokens: 70, micros: 700)],
                        tokenDays: [UPF.ledger(tokens: 70)], events: [shared(UPF.macC, "r2")])
        let facts = [UPF.fact("f1", t: h - 3600, input: 100), UPF.fact("f2", t: h + 3600, input: 40),
                     UPF.fact("g1", tool: "grok", t: h - 600, input: 60, total: nil),
                     UPF.fact("g2", tool: "grok", t: h - 300, total: 999),
                     UPF.fact("t1", tool: "claude", t: h - 200, model: nil, total: 25),
                     UPF.fact("o1", t: UPF.at("2025-11-20T04"), input: 3)]
        let coverage = UPF.coverage(facts, state: "catching_up", pending: [.init(from: UPF.at("2026-12-18T00"),
                                                                                to: UPF.at("2026-12-18T02"))])
        let r1 = UPF.handoff(writer: UPF.w1, hour: h)
        let writers = [UPF.writer(UPF.w1, marker: .init(via: UPF.producer, hour: h)),
                       UPF.writer(UPF.w2, zone: "Asia/Tokyo", marker: .init(via: UPF.producer, hour: h + 7200)),
                       UPF.writer(UPF.w3, zone: "Europe/Berlin")]
        let events: [String: [In.Event]] = [
            UPF.w1: [UPF.event(UPF.w1, id: "r2", t: h + 60, tokens: 30, cost: 300),
                     UPF.event(UPF.w1, id: "wg", t: h + 120, tokens: 50, cost: 500, model: "grok-4", tool: .grok,
                               harness: "grokBuild")],
            UPF.w2: [UPF.event(UPF.w2, id: "w2", t: h + 9000, tokens: 9, cost: 90)],
            UPF.w3: [UPF.event(UPF.w3, id: "r1", t: UPF.at("2026-12-20T09"), tokens: 30, cost: 300),
                     UPF.event(UPF.w3, id: nil, t: UPF.at("2026-12-20T22:30"), tokens: 11, position: 1, model: "unknown-z"),
                     UPF.event(UPF.w3, id: "old", t: UPF.at("2025-11-20T10"), tokens: 4, cost: 40, position: 2)]
        ]
        return UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC, revoked: true)] + writers,
                         full: [UPF.macA: a, UPF.macB: b, UPF.macC: c], writers: events,
                         feeds: [UPF.feed(facts, coverage: coverage)],
                         subjects: [UPF.revision(zone: "America/Los_Angeles"), UPF.revision(owner: UPF.macB)],
                         handoffs: [r1])
    }

    func testBusyScenarioIsOrderFree() {
        let input = Self.busyInput()
        let base = project(input)
        XCTAssertFalse(base.days.isEmpty)
        for seed in UInt64(100)..<UInt64(130) {
            guard case let .success(other) = UsageProjection.run(UPF.variant(input, seed: seed)) else { return XCTFail() }
            XCTAssertEqual(UPF.bytes(other), UPF.bytes(base), "seed \(seed)")
            XCTAssertEqual(other.summaryDigest, base.summaryDigest)
            XCTAssertEqual(other.trusted, base.trusted, "seed \(seed)")
            XCTAssertEqual(other.fingerprints, base.fingerprints, "seed \(seed)")
            XCTAssertEqual(other.scopeSnapshots, base.scopeSnapshots, "seed \(seed)")
            XCTAssertEqual(other.writerRevisionDrafts, base.writerRevisionDrafts, "seed \(seed)")
            XCTAssertEqual(other.diagnostics, base.diagnostics, "seed \(seed)")
        }
    }

    /// The trusted set keeps its facts in `lid` order whatever order the
    /// feed delivered them in.
    func testTrustedFactsAreInLidOrder() {
        let input = Self.busyInput()
        guard case let .success(result) = UsageProjection.run(input) else { return XCTFail() }
        XCTAssertFalse(result.trusted.isEmpty)
        for set in result.trusted {
            let lids = set.facts.map(\.lid)
            XCTAssertEqual(lids, lids.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        }
    }

    func testSecondRunOverItsOwnResultIsStable() {
        let input = Self.busyInput()
        let first = project(input)
        var again = input
        again.reference = UPF.published(first)
        again.trusted = first.trusted
        let second = project(again)
        XCTAssertEqual(UPF.bytes(second), UPF.bytes(first))
        XCTAssertEqual(second.fingerprints, first.fingerprints)
        XCTAssertEqual(second.scopeSnapshots, first.scopeSnapshots)
    }

    /// Splitting one producer's history into more parts, or one owner's
    /// events into more pages, changes nothing: the calculator reads facts
    /// by `lid` and events by their own identity.
    func testSplitPartsAndPagesUnchanged() {
        let facts = (0..<12).map { UPF.fact("s\($0)", t: UPF.at("2026-12-20T03") + Int64($0) * 300, input: Int64($0 + 1)) }
        let one = UPF.feed(facts)
        var split = UPF.feed(Array(facts[6...]) + Array(facts[..<6]))
        split.head = 11
        let first = project(UPF.input(devices: [UPF.full(UPF.macA)], feeds: [one], subjects: [UPF.revision()]))
        let second = project(UPF.input(devices: [UPF.full(UPF.macA)], feeds: [split], subjects: [UPF.revision()]))
        XCTAssertEqual(UPF.bytes(first), UPF.bytes(second))
        XCTAssertEqual(first.group()?.tokens, 78)
    }
}
