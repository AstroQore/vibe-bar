import Foundation
import XCTest
@testable import VibeBarCore

final class DeviceSyncUsageSummaryVectorTests: XCTestCase {
    typealias Summary = SyncUsageSummary

    static func fixture() throws -> SyncJSON {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "usage-summary", withExtension: "json",
                                                    subdirectory: "device-sync-v2"))
        return try SyncJSON.decode(Data(contentsOf: url))
    }

    func testProtocolUsageSummaryVectors() throws {
        let vector = try Self.fixture()
        let payloads = try XCTUnwrap(vector["payloads"]?.dictionary)
        for (kind, payload) in payloads {
            let collection = Summary.legacyKinds.contains(kind.text) ? SyncCollection.usage : SyncCollection.usageSummary
            let actual = Summary.validate(payload, collection: collection)
            XCTAssertEqual(actual, payload, kind.text)
        }
        let cases = try XCTUnwrap(vector["cases"]?.dictionary)
        XCTAssertEqual(cases.count, 81)
        for (key, item) in cases.sorted(by: { $0.key.text < $1.key.text }) {
            let name = key.text
            let input = try XCTUnwrap(item["input"], name)
            let operation = try XCTUnwrap(item["operation"]?.text, name)
            let expected = try XCTUnwrap(item["expected"], name)
            XCTAssertEqual(SyncCrypto.b64(try input.encoded()), item["canonical_b64"]?.text, name)
            do {
                let actual = try evaluate(operation, input, label: item["label"]?.text, payloads: payloads)
                XCTAssertEqual(actual, expected, name)
            } catch let error as SyncProtocolError {
                XCTAssertEqual(.object(["error": .string(error.code)]), expected, name)
            }
        }
    }

    private func evaluate(_ operation: String, _ input: SyncJSON, label: String?,
                          payloads: [SyncJSONKey: SyncJSON]) throws -> SyncJSON {
        let collection = SyncCollection.usageSummary
        switch operation {
        case "digest":
            return .string(try Summary.digest(XCTUnwrap(label), input))
        case "subject_id":
            return .string(Summary.subjectID(workspace: try text(input["workspace"]), producer: try text(input["producer"])))
        case "legacy_id":
            return .string(Summary.legacyID(workspace: try text(input["workspace"]), producer: try text(input["producer"]),
                                            eventKey: try text(input["event_key"])))
        case "summary_digest":
            return .string(try Summary.summaryDigest(days: items(input["days"]), states: items(input["states"])))
        case "facts_digest", "coverage_matches":
            let hour = try XCTUnwrap(payloads["usage_legacy_hour"])
            let facts = try items(input["facts"]).map { fact -> UsageSummaryInput.LegacyFact in
                // The vectors pass bare fact objects. The part supplies the enclosing time and tool.
                let t = try XCTUnwrap(fact["t"]?.number)
                let tool = fact["ex"] == .string("context_size") ? "grok" : try text(hour["tool"])
                return try XCTUnwrap(UsageSummaryInput.legacyFact(fact, tool: tool, hour: t - t % 3600))
            }
            if operation == "facts_digest" { return .string(Summary.factsDigest(facts)) }
            return .bool(Summary.coverageMatches(try XCTUnwrap(input["coverage"].flatMap(UsageSummaryInput.coverage)),
                                                 facts: facts))
        case "day_payload":
            return Summary.validate(input, collection: collection) ?? .null
        case "legacy_hour_payload":
            return Summary.validate(input, collection: SyncCollection.usage) ?? .null
        case "handoff_cut":
            return try handoffCut(input, subjectPayload: XCTUnwrap(payloads["usage_summary_subject"]))
        case "validate_manifest", "validate_checkpoint":
            let payload = try XCTUnwrap(input["payload"])
            var valid = Summary.validate(payload, collection: collection) != nil
            if operation == "validate_checkpoint", valid {
                valid = try Summary.Checkpoint(payload).verifies(claim: Summary.Claim(XCTUnwrap(input["claim"])),
                    predecessor: input["predecessor"].flatMap { try? Summary.Manifest($0) })
            }
            return .object(["valid": .bool(valid), "payload_bytes": .int(Int64(try payload.encoded().count))])
        case "input_owners":
            return strings(try owners(input["owners"]).filter { $0.value.isInput }.keys.sorted())
        case "merge_floors":
            let floor = try Summary.checkpointFloor(heads(input["first"]), heads(input["second"]),
                                                    omittable: omittable(input["owners"]))
            return .array(floor.map {
                .object(["owner": .string($0.owner), "head": .int($0.number), "head_hash": .string($0.hash)])
            })
        case "select_claims":
            return try selectClaims(input)
        case "accept_manifest":
            return try acceptance(input)
        case "select_revision":
            return try selectRevision(input)
        case "handoff_decisions":
            return try handoffDecisions(input, subjectPayload: XCTUnwrap(payloads["usage_summary_subject"]))
        default:
            XCTFail("Unmapped vector operation \(operation)")
            return .null
        }
    }

    private func text(_ value: SyncJSON?) throws -> String { try XCTUnwrap(value?.text) }
    private func items(_ value: SyncJSON?) throws -> [SyncJSON] { try XCTUnwrap(value?.items) }
    private func strings(_ values: [String]) -> SyncJSON { .array(values.map(SyncJSON.string)) }

    private func heads(_ input: SyncJSON?) throws -> [Summary.InputHead] {
        try items(input).map { try Summary.InputHead($0, manifest: false) }
    }

    private func owners(_ value: SyncJSON?) throws -> [String: Summary.InputOwner] {
        Dictionary(uniqueKeysWithValues: try XCTUnwrap(value?.dictionary).map { key, owner in
            (key.text, Summary.InputOwner(revoked: owner["revoked_at"]?.number != nil, verified: owner["verified"] == .bool(true),
                                          complete: owner["last_complete"] == .bool(true), contributes: owner["contributes"] == .bool(true)))
        })
    }

    private func omittable(_ value: SyncJSON?) throws -> Set<String> {
        Set(try owners(value).filter { $0.value.canOmit }.keys)
    }

    private func selectClaims(_ input: SyncJSON) throws -> SyncJSON {
        let roster = try XCTUnwrap(input["owners"]?.dictionary)
        let current = try XCTUnwrap(input["roster_version"]?.number)
        var claims: [Summary.Claim] = []
        var all = Set<String>()
        var checkpoints: [String: [Summary.Checkpoint]] = [:]
        var manifests: [Summary.Manifest] = []
        for record in try items(input["claims"]) {
            let owner = try text(record["owner"])
            let payload = try XCTUnwrap(record["payload"])
            all.insert(try Summary.digest(Summary.Kind.authority.label, payload))
            if let claim = try? Summary.Claim(payload, owner: owner) { claims.append(claim) }
            if let value = record["checkpoint"], let checkpoint = try? Summary.Checkpoint(value) {
                checkpoints[owner, default: []].append(checkpoint)
            }
            if let value = record["predecessor"], let manifest = try? Summary.Manifest(value) { manifests.append(manifest) }
        }
        let revoked = Dictionary(uniqueKeysWithValues: roster.compactMap { key, owner in
            owner["revoked_at"]?.number.map { (key.text, $0) }
        })
        let unavailable = Set(roster.filter { $0.value["revoked_at"]?.number != nil && $0.value["last_complete"] == .bool(false) }
            .keys.map(\.text))
        let selected = Summary.authority(claims: claims, checkpoints: checkpoints, manifests: manifests,
            unavailableOwners: unavailable, revokedAt: revoked) { claim in
                guard let owner = roster[SyncJSONKey(claim.publisher)], owner["kind"] == .string("full"),
                      let first = owner["active_from"]?.number else { return false }
                return claim.rosterVersion >= first && claim.rosterVersion <= current &&
                    claim.rosterVersion < (revoked[claim.publisher] ?? Int64.max)
            }
        let valid = Set(selected.validClaims.values.flatMap { $0 })
        return .object(["chain": strings(selected.chain.map(\.digest)), "tip": selected.current.map { .string($0.digest) } ?? .null,
                        "valid": strings(valid.sorted()), "orphans": strings(selected.orphaned.sorted()),
                        "invalid": strings(all.subtracting(valid).subtracting(selected.orphaned).sorted())])
    }

    private func acceptance(_ input: SyncJSON) throws -> SyncJSON {
        let claim = try Summary.Claim(XCTUnwrap(input["claim"]))
        let checkpoint = input["checkpoint"].flatMap { try? Summary.Checkpoint($0) }
        let authority = Summary.Authority(chain: [claim], validClaims: [claim.publisher: [claim.digest]],
                                          checkpoints: checkpoint.map { [claim.digest: $0] } ?? [:], orphaned: [])
        let accepted = try Summary.acceptance(Summary.Manifest(XCTUnwrap(input["manifest"])),
            owner: text(input["owner"]), authority: authority, days: items(input["days"]), states: items(input["states"]),
            previousInputs: heads(input["previous_inputs"]), omittable: omittable(input["usage_owners"]),
            supportedVersion: items(input["supported_versions"]).compactMap(\.number).max() ?? 0)
        switch accepted {
        case .accepted: return .null
        case .wrongAuthority: return .string("wrong_authority")
        case .unsupportedVersion: return .string("unsupported_projection")
        case .watermark: return .string("watermark")
        case .checkpointFloor: return .string("checkpoint_floor")
        case .resultMismatch: return .string("result_mismatch")
        }
    }

    private func selectRevision(_ input: SyncJSON) throws -> SyncJSON {
        let subject = try text(input["subject"])
        let roster = try XCTUnwrap(input["owners"]?.dictionary)
        let unavailable = Set(roster.filter { $0.value["revoked_at"]?.number != nil && $0.value["last_complete"] == .bool(false) }
            .keys.map(\.text))
        let devices = roster.map { key, owner in
            UsageSummaryInput.Device(id: key.text, kind: owner["kind"] == .string("full") ? .full : .writer)
        }
        let revisions = try items(input["revisions"]).compactMap { record in
            UsageSummaryInput.subjectRevision(try XCTUnwrap(record["payload"]), owner: try text(record["owner"]))
        }
        let applied = input["applied_revision"]?.text
        let withdrawal = input["observed_withdrawal"]?.text
        let state = UsageSummaryState(subject: subject, revision: applied.map { .init(number: 1, digest: $0) },
                                      requestDetail: "none")
        let selected = Summary.selectSubjects(.init(now: 0, pricing: .init(revision: "", digest: ""), devices: devices,
            subjects: revisions, reference: .init(states: [state]),
            observedWithdrawals: withdrawal.map { [subject: $0] } ?? [:]), unavailableSummaryOwners: unavailable)
        let tip = selected.selected[subject]
        return .object(["chain": strings(selected.chains[subject, default: []].map(\.digest)),
                        "selected": tip.map { .string($0.digest) } ?? .null, "owner": tip.map { .string($0.owner) } ?? .null,
                        "valid": strings(selected.valid.keys.sorted()), "paused": .bool(selected.paused.contains(subject)),
                        "conflict": .bool(selected.conflicts.contains(subject))])
    }

    private func handoffCut(_ input: SyncJSON, subjectPayload: SyncJSON) throws -> SyncJSON {
        let owner = try text(subjectPayload["importer"])
        let subject = try XCTUnwrap(UsageSummaryInput.subjectRevision(subjectPayload, owner: owner))
        let handoff = try XCTUnwrap(UsageSummaryInput.handoff(XCTUnwrap(input["decision"]), owner: owner))
        let legacy = try items(input["legacy"])
        let writer = try items(input["writer"])
        let now = (legacy + writer).compactMap(\.number).max() ?? 0
        let devices = [UPF.full(owner), UPF.writer(handoff.writer, marker: .init(via: handoff.via, hour: handoff.hour))]
        func project(facts: [UsageSummaryInput.LegacyFact], events: [UsageSummaryInput.Event]) throws -> Bool {
            let feed = UPF.feed(facts, importer: owner, subject: subject.subject, via: handoff.via)
            let projection = UsageSummaryInput(now: now, pricing: UPF.pricing, devices: devices,
                writerEvents: [handoff.writer: events], legacyFeeds: [feed], subjects: [subject], handoffs: [handoff],
                validClaims: [owner: [handoff.authorityClaim]])
            return try UsageProjection.run(projection).get().days.contains { $0.subject == nil && $0.tokens == 1 }
        }
        let countedLegacy = try legacy.filter { time in
            let t = try XCTUnwrap(time.number)
            return try project(facts: [UPF.fact("legacy-\(t)", t: t, input: 1)], events: [])
        }
        let countedWriter = try writer.filter { time in
            let t = try XCTUnwrap(time.number)
            return try project(facts: [], events: [UPF.event(handoff.writer, id: nil, t: t, tokens: 1, cost: 1)])
        }
        return .object(["legacy": .array(countedLegacy), "writer": .array(countedWriter)])
    }

    private func handoffDecisions(_ input: SyncJSON, subjectPayload: SyncJSON) throws -> SyncJSON {
        let via = try text(input["via"])
        let original = try text(subjectPayload["importer"])
        let revision = try XCTUnwrap(UsageSummaryInput.subjectRevision(subjectPayload, owner: original))
        var digestByOwner: [String: Set<String>] = [:]
        for (digest, owner) in try XCTUnwrap(input["claims"]?.dictionary) {
            digestByOwner[try text(owner), default: []].insert(digest.text)
        }
        let records = try items(input["records"])
        let decoded = try records.compactMap {
            UsageSummaryInput.handoff(try XCTUnwrap($0["payload"]), owner: try text($0["owner"]))
        }
        let all = try Set(records.map { try Summary.digest(Summary.Kind.handoff.label, XCTUnwrap($0["payload"])) })
        let writers = Set(decoded.map(\.writer))
        let devices = [UsageSummaryInput.Device(id: original, kind: .full)] + writers.map {
            UsageSummaryInput.Device(id: $0, kind: .writer, marker: .init(via: via, hour: 0))
        }
        let applied = UsageSummaryState(subject: revision.subject, handoffs: try items(input["applied"]).compactMap(\.text),
                                        requestDetail: "partial")
        let result = Summary.resolve(.init(now: 0, pricing: .init(revision: "", digest: ""), devices: devices,
            subjects: [revision], handoffs: decoded, validClaims: digestByOwner, reference: .init(states: [applied])))
        let state = try XCTUnwrap(result.vias[via])
        var decisions: [SyncJSONKey: SyncJSON] = [:]
        func hour(_ value: Int64?) -> SyncJSON { value.map { .string(UsageSummaryState.hourText($0)) } ?? .null }
        if let writer = state.contractWriter {
            decisions[SyncJSONKey(writer)] = .object(["binding": .string("bind"), "hour": hour(state.contractStart)])
        }
        for writer in state.rejected {
            decisions[SyncJSONKey(writer)] = .object(["binding": .string("reject"), "hour": hour(state.rejectHours[writer])])
        }
        return .object(["applied": strings(state.applied), "tips": strings(state.tips), "conflict": .bool(state.conflict),
                        "decisions": .object(decisions), "held": strings(result.writers.values.filter(\.held).map(\.id).sorted()),
                        "invalid": strings(all.subtracting(result.validHandoffs).sorted()),
                        "legacy_before": hour(state.bound), "partial_from_hour": hour(state.conflictFrom)])
    }
}
