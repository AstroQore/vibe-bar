@testable import VibeBarCore
import XCTest

/// Synthetic builders for the usage projection fixtures (§ 12.2). Every
/// identifier is synthetic (project rule 2).
enum UPF {
    typealias In = UsageSummaryInput

    static let macA = "0a000000-0000-4000-8000-00000000000a"
    static let macB = "0b000000-0000-4000-8000-00000000000b"
    static let macC = "0d000000-0000-4000-8000-00000000000d"
    static let w1 = "0c000000-0000-4000-8000-00000000000c"
    static let w2 = "0e000000-0000-4000-8000-00000000000e"
    static let w3 = "0f000000-0000-4000-8000-00000000000f"
    static let workspace = "1f000000-0000-4000-8000-000000000001"
    static let producer = "1e000000-0000-4000-8000-000000000002"
    static let producer2 = "1e000000-0000-4000-8000-000000000003"
    static let claimA = SyncCrypto.b64(Data(repeating: 1, count: 32))
    static let claimB = SyncCrypto.b64(Data(repeating: 2, count: 32))
    static let markerHash = SyncCrypto.b64(Data(repeating: 3, count: 32))

    /// 2026-12-23T12:00:00Z.
    static let now: Int64 = 1_798_027_200
    static let day = "2026-12-20"
    static let subject = In.subjectID(workspace: workspace, producer: producer)
    static let subject2 = In.subjectID(workspace: workspace, producer: producer2)

    static var pricing: In.Pricing { .init(revision: PricingResolver.activeRevision, digest: String(repeating: "D", count: 43)) }

    static func at(_ text: String) -> Int64 {
        guard let value = In.hourValue(String(text.prefix(13)) + ":00:00Z") else { fatalError(text) }
        let minutes = text.count > 14 ? Int64(text.dropFirst(14).prefix(2)) ?? 0 : 0
        let seconds = text.count > 17 ? Int64(text.dropFirst(17).prefix(2)) ?? 0 : 0
        return value + minutes * 60 + seconds
    }

    static func full(_ id: String, revoked: Bool = false, unavailable: Bool = false) -> In.Device {
        .init(id: id, kind: .full, revoked: revoked, unavailable: unavailable, timeZone: "UTC")
    }

    static func writer(_ id: String, zone: String = "UTC", marker: In.Marker? = nil, verified: Bool = true,
                       revoked: Bool = false) -> In.Device {
        .init(id: id, kind: .writer, revoked: revoked, deviceHeadVerified: verified, marker: marker, timeZone: zone,
              name: "Writer")
    }

    static func event(_ owner: String, id: String?, t: Int64, tokens: Int64, cost: Int64? = nil, basis: Int64? = nil,
                      sourceDay: String? = nil, parser: Int64 = 1, wire: String = "hour", key: String = "k",
                      position: Int64 = 0, model: String = "model-a", tool: ToolType = .codex,
                      harness: String = "codex", status: String? = nil) -> In.Event {
        In.Event(owner: owner, wireID: wire, recordKey: key, position: position, parser: parser, nativeID: id,
                 tool: tool, harness: harness, t: t, model: model, status: status, freshInput: tokens,
                 reportedCost: cost, basisCost: basis ?? cost, sourceDay: sourceDay)
    }

    static func cost(_ day: String = day, tool: ToolType = .codex, tokens: Int64, micros: Int64,
                     models: [(String, Int64, Int64)]? = nil, account: String = "") -> In.CostDay {
        let rows = (models ?? [("model-a", tokens, micros)]).map { In.ModelRow(name: $0.0, tokens: $0.1, micros: $0.2) }
        return In.CostDay(tool: tool, day: day, account: account, tokens: tokens, micros: micros,
                          models: account.isEmpty || account.hasPrefix("gx-") ? rows : [])
    }

    static func ledger(_ day: String = day, tool: ToolType = .codex, tokens: Int64) -> In.TokenDay {
        In.TokenDay(tool: tool, day: day, tokens: tokens)
    }

    static var lidCounter = 0

    static func lid(_ key: String) -> String { In.legacyID(workspace: workspace, producer: producer, eventKey: key) }

    static func factJSON(lid: String, tool: String = "codex", t: Int64, model: String? = "model-unpriced",
                         input: Int64 = 0, output: Int64 = 0, total: Int64? = nil, ex: SyncJSON? = nil) -> SyncJSON {
        let expected: SyncJSON = tool == "grok" && total != nil ? .string("context_size") : .null
        return .object([
            "lid": .string(lid), "t": .int(t), "m": model.map(SyncJSON.string) ?? .null, "in": .int(input),
            "out": .int(output), "cr": .int(0), "cw": .int(0), "rs": .int(0), "tl": .int(0),
            "total": total.map(SyncJSON.int) ?? .null, "n": .int(1), "tier": .null, "acct": .string("metered"),
            "p": .int(3), "g": .int(1), "ex": ex ?? expected
        ])
    }

    static func fact(_ key: String, tool: String = "codex", t: Int64, model: String? = "model-unpriced",
                     input: Int64 = 0, output: Int64 = 0, total: Int64? = nil) -> In.LegacyFact {
        let json = factJSON(lid: lid(key), tool: tool, t: t, model: model, input: input, output: output, total: total)
        guard let fact = In.legacyFact(json, tool: tool, hour: t - t % 3600) else { fatalError("bad fact \(key)") }
        return fact
    }

    static func coverage(_ facts: [In.LegacyFact], subject: String = subject, via: String = producer,
                         state: String = "complete", forwarded: Int64? = now - now % 3600,
                         pending: [In.HourRange] = [], gaps: [In.Gap] = [], outOfBounds: Int64 = 0,
                         count: Int64? = nil, digest: String? = nil) -> In.Coverage {
        In.Coverage(subject: subject, via: via, state: state, snapshotSequence: 10, importedThrough: 10,
                    forwardedThrough: forwarded, pending: pending, firstT: facts.map(\.t).min(),
                    lastT: facts.map(\.t).max(), factCount: count ?? Int64(facts.count),
                    factsDigest: digest ?? In.factsDigest(facts), outOfBounds: outOfBounds, gaps: gaps)
    }

    static func feed(_ facts: [In.LegacyFact], importer: String = macA, subject: String = subject,
                     via: String = producer, coverage: In.Coverage? = nil, head: Int64 = 10) -> In.LegacyFeed {
        In.LegacyFeed(importer: importer, subject: subject, via: via, head: head,
                      headHash: String(repeating: "H", count: 43),
                      coverage: coverage ?? UPF.coverage(facts, subject: subject, via: via), facts: facts)
    }

    static func revisionJSON(owner: String, producer: String = producer, revision: Int64 = 1, previous: String? = nil,
                             importer: String? = nil, name: String = "Build server", zone: String = "UTC",
                             grant: String? = nil) -> SyncJSON {
        let subject = In.subjectID(workspace: workspace, producer: producer)
        let operation = operationID([producer, String(revision), previous ?? "", name, zone, importer ?? owner])
        return SyncJSON.object([
            "schema": .int(1), "kind": .string("usage_summary_subject"), "id": .string("subject/\(subject)/\(revision)/\(operation)"),
            "subject": .string(subject), "revision": .int(revision), "previous": previous.map(SyncJSON.string) ?? .null,
            "origin": .string("legacy"),
            "legacy": .object(["workspace": .string(workspace), "producer": .string(producer)]),
            "importer": .string(importer ?? owner), "writer": .null, "name": .string(name),
            "time_zone": .string(zone), "created_at": .int(1_797_994_800)
        ]).setting("grant", (grant ?? previous).map(SyncJSON.string))
    }

    static func revision(owner: String = macA, producer: String = producer, revision: Int64 = 1,
                         previous: String? = nil, importer: String? = nil, name: String = "Build server",
                         zone: String = "UTC", grant: String? = nil) -> In.SubjectRevision {
        let json = revisionJSON(owner: owner, producer: producer, revision: revision, previous: previous,
                                importer: importer, name: name, zone: zone, grant: grant)
        guard let value = In.subjectRevision(json, owner: owner) else { fatalError("bad revision") }
        return value
    }

    static func writerRevision(_ writer: String, owner: String = macA, zone: String) -> In.SubjectRevision {
        let json: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_subject"), "id": .string("subject/\(writer)/1/\(operationID([writer, owner, zone]))"),
            "subject": .string(writer), "revision": .int(1), "previous": .null, "origin": .string("writer"),
            "legacy": .null, "importer": .null, "writer": .string(writer), "name": .string("Writer"),
            "time_zone": .string(zone), "authority_claim": .string(owner == macB ? claimB : claimA), "created_at": .int(1)
        ])
        guard let value = In.subjectRevision(json, owner: owner) else { fatalError("bad writer revision") }
        return value
    }

    private static func operationID(_ fields: [String]) -> String {
        let bytes = Array(SyncCrypto.sha(Data(fields.joined(separator: "|").utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            .uuidString.lowercased()
    }

    static func consent(_ root: In.SubjectRevision, owner: String = macA, generation: String? = nil,
                        restore: SyncUsageSummary.Consent? = nil) -> SyncUsageSummary.Consent {
        let grant = generation ?? root.digest
        let action = restore == nil ? "withdraw" : "restore"
        let wire = SyncJSON.object(["schema": .int(1), "kind": .string("usage_summary_consent"),
            "id": .string("\(action)/\(root.subject)/\(grant)"), "subject": .string(root.subject),
            "root": .string(root.digest), "action": .string(action), "grant": .string(grant)])
            .setting("withdrawal", restore.map { .string($0.digest) })
        return try! SyncUsageSummary.Consent(wire, owner: owner)
    }

    static func handoff(writer: String, hour: Int64, binding: String = "bind", via: String = producer,
                        decision: Int64 = 1, resolves: [String] = [], owner: String = macA, claim: String = claimA,
                        markerHead: Int64 = 1) -> In.HandoffRecord {
        let hourText = UsageSummaryState.hourText(hour)
        let json: SyncJSON = .object([
            "schema": .int(1), "kind": .string("usage_summary_handoff"),
            "id": .string("handoff/\(via)/\(writer)/\(decision)"), "authority_claim": .string(claim),
            "via": .string(via), "subject": .string(In.subjectID(workspace: workspace, producer: via)),
            "writer": .string(writer), "binding": .string(binding), "hour": .string(hourText),
            "start": .string(hourText), "sequence": .int(1), "previous_writer": .null, "decision": .int(decision),
            "resolves": .array(resolves.map(SyncJSON.string)), "marker_head": .int(markerHead),
            "marker_hash": .string(markerHash), "recorded_at": .int(1)
        ])
        guard let value = In.handoff(json, owner: owner) else { fatalError("bad handoff") }
        return value
    }

    static func input(devices: [In.Device], full: [String: In.Full] = [:], writers: [String: [In.Event]] = [:],
                      feeds: [In.LegacyFeed] = [], trusted: [In.TrustedLegacySet] = [],
                      subjects: [In.SubjectRevision] = [], handoffs: [In.HandoffRecord] = [],
                      consents: [SyncUsageSummary.Consent] = [], reference: In.Reference = .empty, term: In.Term? = nil, now: Int64 = now,
                      scope: In.Scope = .group) -> In {
        var input = In(now: now, scope: scope, pricing: pricing, devices: devices, full: full, writerEvents: writers,
           legacyFeeds: feeds, trusted: trusted, subjects: subjects, handoffs: handoffs,
           validClaims: [macA: [claimA], macB: [claimB]], reference: reference, term: term)
        input.consents = consents
        return input
    }

    /// A full device with both coverages and one codex row of `tokens` and
    /// `micros` on `day`, plus the given events.
    static func covered(tokens: Int64 = 100, micros: Int64 = 1000, day: String = day,
                        events: [In.Event] = [], cost: Bool = true, token: Bool = true) -> In.Full {
        In.Full(costCoverage: cost, tokenCoverage: token, costDays: [UPF.cost(day, tokens: tokens, micros: micros)],
                tokenDays: [UPF.ledger(day, tokens: tokens)], events: events)
    }
}

// MARK: - Deterministic variants

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

extension UPF {
    /// The same input in another arrival order. `paged` re-delivers each list
    /// in pages of two read back to front, as split commits and page
    /// boundaries would.
    static func variant(_ input: In, seed: UInt64?) -> In {
        var rng = SeededGenerator(state: seed ?? 0)
        func mix<T>(_ list: [T]) -> [T] {
            guard seed != nil else {
                var pages: [[T]] = []
                var index = 0
                while index < list.count {
                    pages.append(Array(list[index..<min(index + 2, list.count)]))
                    index += 2
                }
                return pages.reversed().flatMap { $0 }
            }
            return list.shuffled(using: &rng)
        }
        var copy = input
        copy.devices = mix(input.devices)
        copy.full = input.full.mapValues { full in
            In.Full(costCoverage: full.costCoverage, tokenCoverage: full.tokenCoverage, costDays: mix(full.costDays),
                    tokenDays: mix(full.tokenDays), events: mix(full.events))
        }
        copy.writerEvents = input.writerEvents.mapValues { mix($0) }
        copy.legacyFeeds = mix(input.legacyFeeds.map { feed in
            var feed = feed
            feed.facts = mix(feed.facts)
            return feed
        })
        copy.trusted = mix(input.trusted.map { set in
            var set = set
            set.facts = mix(set.facts)
            return set
        })
        copy.subjects = mix(input.subjects)
        copy.handoffs = mix(input.handoffs)
        copy.reference.days = mix(input.reference.days)
        copy.reference.states = mix(input.reference.states)
        return copy
    }

    static func bytes(_ result: UsageProjectionResult) -> [Data] {
        result.days.map { (try? $0.payload.encoded()) ?? Data() } + result.states.map { (try? $0.payload.encoded()) ?? Data() }
    }

    /// Everything the calculator returns besides the records that must also
    /// be order-free: the trusted sets, fingerprints and scope snapshots, the
    /// writer drafts, diagnostics and expired custom days.
    static func sideOutputDifferences(_ a: UsageProjectionResult, _ b: UsageProjectionResult) -> [String] {
        var out: [String] = []
        if a.trusted != b.trusted { out.append("trusted") }
        if a.fingerprints != b.fingerprints { out.append("fingerprints") }
        if a.scopeSnapshots != b.scopeSnapshots { out.append("scopeSnapshots") }
        if a.writerRevisionDrafts != b.writerRevisionDrafts { out.append("writerRevisionDrafts") }
        if a.diagnostics != b.diagnostics { out.append("diagnostics") }
        if a.expiredDays != b.expiredDays { out.append("expiredDays") }
        return out
    }

    /// Where the reconciler and the calculator disagree; empty when they
    /// agree on every record, the final-day fingerprints and the snapshots.
    static func disagreements(_ result: UsageProjectionResult, _ reference: UsageReconciler.Output) -> [String] {
        var out: [String] = []
        if reference.days != result.days {
            let ids = Set(result.days.map(\.id)).union(reference.days.map(\.id)).sorted()
            for id in ids where result.days.first(where: { $0.id == id }) != reference.days.first(where: { $0.id == id }) {
                out.append("day \(id)")
            }
            if out.isEmpty { out.append("days") }
        }
        if reference.states != result.states { out.append("states") }
        if reference.unrecoverableThrough != result.unrecoverableThrough { out.append("unrecoverableThrough") }
        if reference.fingerprints != result.fingerprints {
            let ids = Set(result.fingerprints.keys).union(reference.fingerprints.keys).sorted()
            for id in ids where result.fingerprints[id] != reference.fingerprints[id] { out.append("fingerprint \(id)") }
        }
        if reference.scopeSnapshots != result.scopeSnapshots { out.append("scopeSnapshots") }
        if reference.expiredDays != result.expiredDays { out.append("expiredDays") }
        return out
    }

    /// The reference input of the next run over `result`.
    static func published(_ result: UsageProjectionResult, inherited: Bool = false) -> In.Reference {
        In.Reference(days: result.days, states: result.states, unrecoverableThrough: result.unrecoverableThrough,
                     fingerprints: result.fingerprints, scopeSnapshots: result.scopeSnapshots, inherited: inherited)
    }
}

class UsageProjectionTestCase: XCTestCase {
    typealias In = UsageSummaryInput

    /// Runs the calculator, checks that every arrival-order variant gives
    /// byte-identical records and that the reconciler agrees, and returns
    /// the result.
    @discardableResult
    func project(_ input: In, file: StaticString = #filePath, line: UInt = #line) -> UsageProjectionResult {
        guard case let .success(result) = UsageProjection.run(input) else {
            XCTFail("projection failed", file: file, line: line)
            fatalError()
        }
        let expected = UPF.bytes(result)
        for seed in [nil, 1, 7, 42] as [UInt64?] {
            let variant = UPF.variant(input, seed: seed)
            let label = "variant \(String(describing: seed))"
            guard case let .success(other) = UsageProjection.run(variant) else {
                XCTFail("variant failed", file: file, line: line)
                continue
            }
            XCTAssertEqual(UPF.bytes(other), expected, label, file: file, line: line)
            XCTAssertEqual(other.summaryDigest, result.summaryDigest, file: file, line: line)
            XCTAssertEqual(UPF.sideOutputDifferences(other, result), [], label, file: file, line: line)
            XCTAssertEqual(UPF.disagreements(result, UsageReconciler.reconcile(variant)), [], "reconciler, \(label)",
                           file: file, line: line)
        }
        XCTAssertEqual(UPF.disagreements(result, UsageReconciler.reconcile(input)), [], "reconciler", file: file, line: line)
        return result
    }
}

extension UsageProjectionResult {
    func group(_ tool: ToolType = .codex, _ day: String = UPF.day) -> UsageSummaryDay? {
        days.first { $0.subject == nil && $0.tool == tool && $0.day == day }
    }

    func device(_ subject: String, _ tool: ToolType = .codex, _ day: String = UPF.day) -> UsageSummaryDay? {
        days.first { $0.subject == subject && $0.tool == tool && $0.day == day }
    }

    func state(_ subject: String) -> UsageSummaryState? { states.first { $0.subject == subject } }
}
