@testable import VibeBarCore
import XCTest

/// The reference reconciler agrees with the calculator on generated
/// inputs that mix every rule; the fixtures check agreement case by case.
final class UsageReconcilerAgreementTests: UsageProjectionTestCase {
    private func generated(_ seed: UInt64) -> In {
        var rng = SeededGenerator(state: seed)
        func pick<T>(_ values: [T]) -> T { values[Int(rng.next() % UInt64(values.count))] }
        func chance(_ percent: UInt64) -> Bool { rng.next() % 100 < percent }
        let days = ["2025-11-15", "2025-11-20", "2026-12-19", "2026-12-20"]
        let ids = ["r0", "r1", "r2", "r3", "r4"]
        let fulls = [UPF.macA, UPF.macB, UPF.macC]
        var full: [String: In.Full] = [:]
        for device in fulls {
            var costDays: [In.CostDay] = []
            var tokenDays: [In.TokenDay] = []
            for day in days where chance(70) {
                costDays.append(UPF.cost(day, tokens: Int64(50 + rng.next() % 200), micros: Int64(rng.next() % 5000),
                                         models: [("model-a", 30, 100), ("model-b", 20, 50)]))
                if chance(60) { tokenDays.append(UPF.ledger(day, tokens: Int64(40 + rng.next() % 200))) }
                if chance(30) {
                    costDays.append(UPF.cost(day, tool: .cursor, tokens: Int64(100 + rng.next() % 500),
                                             micros: Int64(rng.next() % 9_000_000), account: pick(["", "acct-a", "acct-b"])))
                }
                if chance(25) {
                    costDays.append(UPF.cost(day, tool: .grok, tokens: Int64(500 + rng.next() % 500), micros: 0,
                                             models: [("Grok Build", 400, 0)], account: pick(["gx-w-Grok-Build", "gx-w-Cursor"])))
                }
            }
            var events: [In.Event] = []
            for index in 0..<Int(rng.next() % 5) {
                let day = pick(days)
                let t = (In.dayValue(day) ?? 0) + Int64(rng.next() % 86_000)
                events.append(UPF.event(device, id: chance(80) ? pick(ids) : nil, t: t, tokens: Int64(1 + rng.next() % 40),
                                        basis: Int64(rng.next() % 300), sourceDay: day, parser: Int64(1 + rng.next() % 2),
                                        key: "k\(index)", position: Int64(index), tool: pick([.codex, .codex, .grok]),
                                        status: chance(15) ? "failed" : nil))
            }
            full[device] = In.Full(costCoverage: chance(75), tokenCoverage: chance(65), costDays: costDays,
                                   tokenDays: tokenDays, events: events)
        }
        let h = UPF.at("2026-12-20T12")
        var writers: [In.Device] = []
        var writerEvents: [String: [In.Event]] = [:]
        for (index, writer) in [UPF.w1, UPF.w2].enumerated() {
            let marker: In.Marker? = chance(70) ? .init(via: pick([UPF.producer, UPF.producer2]), hour: h + Int64(index) * 3600) : nil
            writers.append(UPF.writer(writer, zone: pick(["UTC", "Asia/Tokyo", "America/New_York"]), marker: marker,
                                      verified: chance(90), revoked: chance(15)))
            writerEvents[writer] = (0..<Int(rng.next() % 5)).map { position in
                let day = pick(days)
                return UPF.event(writer, id: chance(70) ? pick(ids) : nil,
                                 t: (In.dayValue(day) ?? 0) + Int64(rng.next() % 86_000), tokens: Int64(1 + rng.next() % 40),
                                 cost: chance(80) ? Int64(rng.next() % 300) : nil, position: Int64(position),
                                 model: pick(["model-a", "unknown-q"]), tool: pick([.codex, .grok]))
            }
        }
        var facts: [In.LegacyFact] = []
        for index in 0..<Int(rng.next() % 6) {
            let day = pick(days)
            let tool = pick(["codex", "grok", "claude"])
            let total: Int64? = chance(20) ? Int64(rng.next() % 500) : nil
            facts.append(UPF.fact("g\(index)", tool: tool, t: (In.dayValue(day) ?? 0) + Int64(rng.next() % 86_000),
                                  model: total == nil ? pick(["model-unpriced", "gpt-5"]) : nil,
                                  input: total == nil ? Int64(rng.next() % 900) : 0, total: total))
        }
        let state = pick(["complete", "backfilling", "catching_up", "gap"])
        let coverage = UPF.coverage(facts, state: state, forwarded: state == "complete" ? UPF.now - UPF.now % 3600 : h,
                                    pending: state == "catching_up" ? [.init(from: UPF.at("2026-12-19T00"), to: UPF.at("2026-12-19T01"))] : [],
                                    gaps: state == "gap" ? [.init(from: UPF.at("2026-12-18T00"), to: nil, reason: "v1_stuck")] : [],
                                    digest: chance(10) ? String(repeating: "X", count: 43) : nil)
        var handoffs: [In.HandoffRecord] = []
        if chance(50) { handoffs.append(UPF.handoff(writer: UPF.w1, hour: h, binding: pick(["bind", "reject"]))) }
        if chance(25) { handoffs.append(UPF.handoff(writer: UPF.w2, hour: h + 3600)) }
        let root = UPF.revision(zone: pick(["UTC", "Asia/Kolkata", "America/Los_Angeles"]))
        let consents = chance(20) ? [UPF.consent(root)] : []
        var trusted: [In.TrustedLegacySet] = []
        if coverage.factsDigest != In.factsDigest(facts) || chance(20) {
            let older = Array(facts.prefix(facts.count / 2))
            trusted = [In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 1, headHash: UPF.markerHash,
                                           coverage: UPF.coverage(older, state: "catching_up", forwarded: h - 86_400),
                                           facts: older)]
        }
        return UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.full(UPF.macC, revoked: chance(30))] + writers,
                         full: full, writers: writerEvents, feeds: chance(85) ? [UPF.feed(facts, coverage: coverage)] : [],
                         trusted: trusted, subjects: chance(90) ? [root] : [], handoffs: handoffs, consents: consents)
    }

    /// The next run five days later over the published result, with a
    /// change that falls on frozen days: a corrected row or new history.
    private func later(_ input: In, _ result: UsageProjectionResult, seed: UInt64) -> In {
        var next = input
        next.reference = UPF.published(result)
        next.trusted = result.trusted
        next.now = input.now + 5 * 86_400
        if seed % 2 == 0 {
            next.full[UPF.macA]?.costDays = (input.full[UPF.macA]?.costDays ?? []).map { row in
                var row = row
                row.tokens += 1
                return row
            }
        } else if var feed = next.legacyFeeds.first {
            feed.facts.append(UPF.fact("late-\(seed)", t: UPF.at("2025-11-20T07"), input: 5))
            feed.coverage = UPF.coverage(feed.facts, state: feed.coverage?.state ?? "complete",
                                         forwarded: feed.coverage?.forwardedThrough)
            feed.head += 1
            next.legacyFeeds = [feed]
        }
        // Handoff changes between the runs (§ 9.2, § 9.3 and L1–L3): an
        // applied record that is no longer readable, a writer whose marker
        // moved to the other via, a writer that removed its marker, and a
        // second writer's bind against the applied set.
        var rng = SeededGenerator(state: seed &* 0x2545_F491)
        func chance(_ percent: UInt64) -> Bool { rng.next() % 100 < percent }
        let applied = Set(result.states.flatMap(\.handoffs))
        if chance(35), let gone = next.handoffs.filter({ applied.contains($0.digest) }).min(by: { $0.digest < $1.digest }) {
            next.handoffs.removeAll { $0.digest == gone.digest }
        }
        let marked = next.devices.indices.filter { next.devices[$0].kind == .writer && next.devices[$0].marker != nil }
        if chance(35), let index = marked.first, let marker = next.devices[index].marker {
            next.devices[index].marker = .init(via: marker.via == UPF.producer ? UPF.producer2 : UPF.producer,
                                               hour: marker.hour)
        }
        if chance(35), let index = marked.last {
            next.devices[index].marker = nil
        }
        if chance(35), let bound = next.handoffs.first(where: { applied.contains($0.digest) && $0.binding == "bind" }) {
            let other = bound.writer == UPF.w1 ? UPF.w2 : UPF.w1
            next.handoffs.append(UPF.handoff(writer: other, hour: bound.hour + 7200, markerHead: 3))
        }
        return next
    }

    /// Which handoff changes `later` made, read from the two inputs and the
    /// second result.
    private func handoffChanges(_ input: In, _ next: In, _ later: UsageProjectionResult) -> [String] {
        var out: [String] = []
        let readable = Set(next.handoffs.map(\.digest))
        if next.reference.states.contains(where: { $0.handoffs.contains { !readable.contains($0) } }) {
            out.append("unreadable-handoff")
        }
        for device in next.devices where device.kind == .writer {
            let was = input.devices.first { $0.id == device.id }?.marker
            if let was, let now = device.marker, was.via != now.via { out.append("marker-moved") }
            if was != nil && device.marker == nil { out.append("marker-removed") }
        }
        // The calculator keeps a conflict's applied set only when it is
        // coherent (§ 9.3 (a), (b)).
        if later.states.contains(where: { $0.link == "conflict" && $0.subject.hasPrefix("s-") && !$0.handoffs.isEmpty }) {
            out.append("conflict-coherent-kept")
        }
        return out
    }

    func testRemovedImporterAgreement() throws {
        let facts = [UPF.fact("retained", t: UPF.now - 7200, input: 42)]
        for mode in ["complete", "backfilling", "catching_up", "incomplete"] {
            let partial = mode == "incomplete"
            let coverage = UPF.coverage(facts, state: partial ? "complete" : mode)
            let trusted = In.TrustedLegacySet(importer: UPF.macA, subject: UPF.subject, head: 1,
                headHash: UPF.claimA, coverage: coverage, facts: facts)
            let input = UPF.input(devices: [UPF.full(UPF.macA, revoked: true, unavailable: partial), UPF.full(UPF.macB)],
                feeds: partial ? [] : [UPF.feed(facts, coverage: coverage)], trusted: partial ? [trusted] : [],
                subjects: [UPF.revision()])
            let result = try UsageProjection.run(input).get()
            XCTAssertEqual(UPF.disagreements(result, UsageReconciler.reconcile(input)), [], mode)
            XCTAssertEqual(result.days.first { $0.subject == nil }?.tokens, 42, mode)
            let state = try XCTUnwrap(result.states.first { $0.subject == UPF.subject })
            XCTAssertEqual(state.history, mode == "complete" ? "complete" : "gap", mode)
            if mode != "complete" { XCTAssertEqual(state.historyReason, "importer_revoked", mode) }
            var frozen = input
            frozen.reference = .init(days: result.days, states: result.states)
            frozen.now += 405 * 86400
            let later = try UsageProjection.run(frozen).get()
            XCTAssertEqual(later.days.first { $0.subject == nil }?.tokens, 42)
            XCTAssertEqual(UPF.disagreements(later, UsageReconciler.reconcile(frozen)), [], mode)
        }
    }

    func testGeneratedInputsAgree() {
        for seed in UInt64(1)...UInt64(400) {
            let input = generated(seed)
            guard case let .success(result) = UsageProjection.run(input) else { XCTFail("seed \(seed)"); continue }
            XCTAssertEqual(UPF.disagreements(result, UsageReconciler.reconcile(input)), [], "seed \(seed)")
            // A second run over its own published result: freezing and markings.
            let next = later(input, result, seed: seed)
            guard case let .success(later) = UsageProjection.run(next) else { XCTFail("seed \(seed) later"); continue }
            XCTAssertEqual(UPF.disagreements(later, UsageReconciler.reconcile(next)), [], "seed \(seed) later")
        }
    }

    /// The generated inputs reach the rules they are meant to cross-check.
    func testGeneratedInputsCoverTheRules() {
        var seen: [String: Int] = [:]
        for seed in UInt64(1)...UInt64(60) {
            let input = generated(seed)
            guard case let .success(result) = UsageProjection.run(input) else { continue }
            let next = later(input, result, seed: seed)
            guard case let .success(later) = UsageProjection.run(next) else { continue }
            for change in handoffChanges(input, next, later) { seen["change:\(change)", default: 0] += 1 }
            for state in later.states { seen["later-link:\(state.link)", default: 0] += 1 }
            for day in result.days + later.days {
                seen["final:\(day.final ?? "none")", default: 0] += 1
                if let reason = day.finalReason { seen["reason:\(reason)", default: 0] += 1 }
                if day.partial { seen["partial", default: 0] += 1 }
                if day.ledgerTokens == nil { seen["ledger-null", default: 0] += 1 }
                if day.unpricedTokens > 0 { seen["unpriced", default: 0] += 1 }
                for source in day.sources { seen["source:\(source)", default: 0] += 1 }
            }
            for state in result.states {
                seen["link:\(state.link)", default: 0] += 1
                if let history = state.history { seen["history:\(history)", default: 0] += 1 }
            }
        }
        print("generated coverage", seen.sorted { $0.key < $1.key })
        for key in ["final:frozen", "final:none", "reason:late", "partial", "ledger-null", "unpriced", "source:full_snapshot",
                    "source:writer_hour", "source:legacy_hour", "link:bound", "link:own", "link:rejected", "link:waiting",
                    "history:complete", "history:importing", "history:check_failed", "reason:correction", "reason:new_history",
                    "change:unreadable-handoff", "change:marker-moved", "change:marker-removed",
                    "change:conflict-coherent-kept", "later-link:confirm_again"] {
            XCTAssertGreaterThan(seen[key] ?? 0, 0, key)
        }
    }

    func testCustomSelectionsAgree() {
        for seed in UInt64(200)...UInt64(220) {
            var input = generated(seed)
            input.scope = .custom([UPF.macB, UPF.macC, UPF.w1, UPF.subject])
            guard case let .success(result) = UsageProjection.run(input) else { XCTFail("seed \(seed)"); continue }
            XCTAssertEqual(UPF.disagreements(result, UsageReconciler.reconcile(input)), [], "seed \(seed)")
        }
    }

    func testBusyScenarioAgrees() {
        project(UsageProjectionShuffleTests.busyInput())
    }

    /// The comparison itself can fail: an altered day amount or an altered
    /// fingerprint is reported, so agreement is not vacuous.
    func testComparisonCatchesAlteredDayAndFingerprint() throws {
        let input = generated(3)
        let next = later(input, try XCTUnwrap(success(input)), seed: 3)
        let result = try XCTUnwrap(success(next))
        let reference = UsageReconciler.reconcile(next)
        XCTAssertEqual(UPF.disagreements(result, reference), [])
        XCTAssertFalse(result.days.isEmpty)
        XCTAssertFalse(result.fingerprints.isEmpty)

        var day = result
        day.days[0].tokens += 1
        XCTAssertEqual(UPF.disagreements(day, reference), ["day \(result.days[0].id)"])

        var print = result
        let id = try XCTUnwrap(print.fingerprints.keys.sorted().first)
        print.fingerprints[id]?.writers.append("0c000000-0000-4000-8000-00000000000c@altered")
        XCTAssertEqual(UPF.disagreements(print, reference), ["fingerprint \(id)"])

        var scope = result
        let digest = try XCTUnwrap(scope.scopeSnapshots.keys.first)
        scope.scopeSnapshots[digest]?.append("altered")
        XCTAssertEqual(UPF.disagreements(scope, reference), ["scopeSnapshots"])
    }

    private func success(_ input: In) -> UsageProjectionResult? {
        if case let .success(result) = UsageProjection.run(input) { return result }
        return nil
    }
}
