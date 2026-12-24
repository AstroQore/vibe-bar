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
        XCTAssertEqual(cases.count, 272)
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
        case "day_payload", "state_payload":
            return Summary.validate(input, collection: collection) ?? .null
        case "legacy_coverage_payload":
            return Summary.validate(input, collection: SyncCollection.usage) ?? .null
        case "revision_pause_marker_rounds":
            return try pauseMarkerRounds(input)
        case "revision_pause_roundtrip":
            return try pauseRoundtrip(input)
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
        case "creation_action":
            let authority = try XCTUnwrap(input["authority"])
            let selected = try selectClaims(authority)
            let owners = authority["owners"]?.dictionary ?? [:]
            let unavailable = owners.values.contains {
                $0["revoked_at"]?.number != nil && $0["last_complete"] == .bool(false)
            }
            let action = Summary.creationAction(drained: input["drained"] == .bool(true), requested: input["requested"] == .bool(true),
                restartConfirmed: input["restart_confirmed"] == .bool(true), hasVisibleClaim: selected["tip"] != .null,
                orphanOnly: !(selected["orphans"]?.items ?? []).isEmpty, previousStatistics: input["adopted_result"] == .bool(true) || unavailable)
            return .string(action.rawValue)
        case "accept_manifest":
            return try acceptance(input)
        case "select_revision":
            return try selectRevision(input)
        case "revision_selection_stage4c":
            let result = try selectRevision(input)
            return .object(["paused": result["paused"] ?? .bool(false), "selected": result["selected"] ?? .null])
        case "pinned_revision_rounds":
            return try pinnedRevisionRounds(input)
        case "retain_paused_state":
            let previous = try Summary.state(XCTUnwrap(input["previous"]))
            let projection = UPF.input(devices: [UPF.writer(previous.subject)], reference: .init(states: [previous]))
            return try XCTUnwrap(UsageProjection.run(projection).get().states.first { $0.subject == previous.subject }).payload
        case "control_payload", "subject_payload":
            return Summary.validate(input, collection: collection) ?? .null
        case "resolve_consent", "revision_policy", "revision_write_policy":
            let root = try XCTUnwrap(input["root"])
            let importer = try text(root["importer"])
            let revision = try XCTUnwrap(UsageSummaryInput.subjectRevision(root, owner: importer))
            let records = try consentEntries(input["records"])
            let roster = try owners(input["owners"])
            let full = Set((input["owners"]?.dictionary ?? [:]).compactMap { key, value in
                value["kind"] == .string("full") && (roster[key.text]?.revoked != true || roster[key.text]?.complete == true)
                    ? key.text : nil
            })
            let closed = Set(input["closed_grant"]?.text.map { [$0] } ?? [])
            let grant = Summary.resolveGrant(root: revision, records: records, fullOwners: full, closed: closed)
            if operation != "resolve_consent" {
                let entry = try XCTUnwrap(input["entry"])
                guard var edit = UsageSummaryInput.subjectRevision(try XCTUnwrap(entry["payload"]), owner: try text(entry["owner"])) else {
                    return .bool(false)
                }
                edit.streamHead = entry["head"]?.number
                let eligible = Summary.legacyRevisionOrdered(edit, root: revision, records: records)
                return .bool(eligible && (operation == "revision_policy" ||
                    (grant.status == .open && edit.grant == grant.generation)))
            }
            return .object(["grant": .string(grant.generation), "status": .string(grant.status.rawValue)])
        case "writer_root":
            let entry = try XCTUnwrap(input["entry"])
            let owner = try text(entry["owner"])
            guard let root = UsageSummaryInput.subjectRevision(try XCTUnwrap(entry["payload"]), owner: owner) else { return .bool(false) }
            let selection = try selectClaims(input)
            let valid = Set(selection["valid"]?.items?.compactMap(\.text) ?? [])
            var claimHeads: [String: Int64] = [:]
            for row in try items(input["claims"]) where row["owner"]?.text == owner {
                guard let payload = row["payload"], let claim = try? Summary.Claim(payload, owner: owner) else { continue }
                claimHeads[claim.digest] = row["head"]?.number
            }
            return .bool(Summary.writerRootAuthorized(root, head: entry["head"]?.number ?? 0,
                                                    claimHeads: claimHeads, validClaims: [owner: valid]))
        case "continuity":
            return try continuity(input, states: items(input["states"]))
        case "bind_eligible":
            return .bool(try Summary.bindEligible(subject: text(input["subject"]), via: text(input["via"]),
                                                  identities: items(input["legacy_subjects"])))
        case "confirm_marker":
            let marker = try XCTUnwrap(input["marker"])
            let confirmed = try XCTUnwrap(input["confirmed_marker"])
            let same = marker["eligible"] == .bool(true) && ["writer", "via", "hour", "eligible"].allSatisfy { marker[$0] == confirmed[$0] }
            if input["binding"] != .string("bind") { return .bool(same) }
            return .bool(try same && Summary.bindEligible(subject: text(input["subject"]), via: text(marker["via"]),
                                                           identities: items(input["legacy_subjects"])))
        case "contract", "contract_state":
            return try contract(input, includeState: operation == "contract_state")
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
        var unread = Set<String>()
        for record in try items(input["claims"]) {
            let owner = try text(record["owner"])
            let payload = try XCTUnwrap(record["payload"])
            all.insert(try Summary.digest(Summary.Kind.authority.label, payload))
            if let claim = try? Summary.Claim(payload, owner: owner) {
                claims.append(claim)
                if record["checkpoint_unread"] == .bool(true) { unread.insert(claim.digest) }
            }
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
            unavailableOwners: unavailable, revokedAt: revoked, unreadCheckpoints: unread,
            usageOwners: try input["usage_owners"].map(owners) ?? [:]) { claim in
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
        var checkpoints = checkpoint.map { [claim.digest: $0] } ?? [:]
        let ancestors = try (input["ancestors"]?.items ?? []).map { row in
            let ancestor = try Summary.Claim(XCTUnwrap(row["payload"]))
            if let value = row["checkpoint"] { checkpoints[ancestor.digest] = try Summary.Checkpoint(value) }
            return ancestor
        }
        let authority = Summary.Authority(chain: ancestors + [claim], validClaims: [claim.publisher: [claim.digest]],
                                          checkpoints: checkpoints, orphaned: [])
        let accepted = try Summary.acceptance(Summary.Manifest(XCTUnwrap(input["manifest"])),
            owner: text(input["owner"]), authority: authority, days: items(input["days"]), states: items(input["states"]),
            previousInputs: heads(input["previous_inputs"]), omittable: omittable(input["usage_owners"]),
            supportedVersion: items(input["supported_versions"]).compactMap(\.number).max() ?? 0,
            usageOwners: owners(input["usage_owners"]))
        switch accepted {
        case .accepted:
            if let context = input["continuity"] { return try continuity(context, states: items(input["states"])) }
            return .null
        case .wrongAuthority: return .string("wrong_authority")
        case .unsupportedVersion: return .string("unsupported_projection")
        case .watermark: return .string("watermark")
        case .checkpointFloor: return .string("checkpoint_floor")
        case .awaitingFloor: return .string("checkpoint_pending")
        case .inputHashConflict: return .string("input_hash_conflict")
        case .resultMismatch: return .string("result_mismatch")
        case .missingInputOwner: return .string("missing_input_owner")
        }
    }

    private func continuity(_ input: SyncJSON, states: [SyncJSON]) throws -> SyncJSON {
        let pins = try items(input["pins"])
        var verified = input["verified"] ?? .object([:])
        for (subject, row) in verified.dictionary ?? [:] {
            guard let proof = row["consent"] else { continue }
            let check = row.setting("grant", nil).setting("restored_from", nil)
            verified = verified.setting(subject, check)
            let rootWire = try XCTUnwrap(proof["root"])
            let owner = try text(rootWire["importer"])
            let root = try XCTUnwrap(UsageSummaryInput.subjectRevision(rootWire, owner: owner))
            guard root.subject == subject.text,
                  pins.first(where: { $0["subject"]?.text == subject.text })?["root"]?.text.map({ $0 == root.digest }) != false,
                  let payload = states.first(where: { $0["subject"]?.text == subject.text }) else { continue }
            let full = Set((proof["owners"]?.dictionary ?? [:]).filter { _, owner in
                owner["kind"] == .string("full") && (owner["revoked_at"]?.number == nil || owner["last_complete"] != .bool(false))
            }.keys.map(\.text))
            let closed = Set(proof["closed_grant"]?.text.map { [$0] } ?? [])
            let grant = Summary.resolveGrant(root: root, records: try consentEntries(proof["records"]), fullOwners: full, closed: closed)
            if let evidence = try Summary.grantContinuationEvidence(grant, state: Summary.state(payload)) {
                verified = verified.setting(subject, check.setting("grant", evidence["grant"])
                    .setting("retired_grants", evidence["retired_grants"]))
            }
        }
        return Summary.continuityVerdict(pins: pins, states: states, verified: verified,
            closedLatches: input["closed_latches"] ?? .object([:]),
            missingAccepted: input["adopted_result_missing"] == .bool(true)).map(SyncJSON.string) ?? .null
    }

    private func pinnedRevisionRounds(_ input: SyncJSON) throws -> SyncJSON {
        var inherited = SyncJSON.null
        var pins: [SyncJSON] = []
        var output: [SyncJSON] = []
        let subject = try text(input["subject"])
        for snapshot in try items(input["snapshots"]) {
            let request = input.setting("revisions", snapshot).setting("applied_revision", inherited)
            let reader = try selectRevision(request)
            let projector = try selectRevision(request.setting("revisions", .array(Array(items(snapshot).reversed()))))
            XCTAssertEqual(reader, projector)
            XCTAssertEqual(reader["paused"], .bool(false))
            let selected = try XCTUnwrap(reader["selected"])
            let revisions = try items(snapshot).map { try XCTUnwrap($0["payload"]) }
            let payload = try XCTUnwrap(revisions.first {
                try .string(Summary.digest(Summary.Kind.subject.label, $0)) == selected
            })
            let revision = SyncJSON.array([try XCTUnwrap(payload["revision"]), selected])
            let state = try XCTUnwrap(input["state_template"]).setting("revision", revision)
            let chain = try items(reader["chain"])
            let root = try XCTUnwrap(chain.first)
            let proof: SyncJSON = .object(["root": root, "revision": revision, "continues_revision": .bool(chain.dropLast().contains(inherited))])
            let context: SyncJSON = .object(["pins": .array(pins), "verified": .object([SyncJSONKey(subject): proof])])
            let manifestInput = try XCTUnwrap(input["manifest_input"])
            let days = try items(manifestInput["days"])
            let manifest = try XCTUnwrap(manifestInput["manifest"]).setting("summary_digest",
                .string(Summary.summaryDigest(days: days, states: [state])))
            XCTAssertEqual(try acceptance(manifestInput.setting("states", .array([state]))
                .setting("manifest", manifest).setting("continuity", context)), .null)
            pins = [.object(["subject": .string(subject), "root": root, "state": state])]
            inherited = selected
            output.append(selected)
        }
        return .array(output)
    }

    private func contract(_ input: SyncJSON, includeState: Bool) throws -> SyncJSON {
        let via = try text(input["via"])
        let subject = try text(input["subject"])
        var claims: [String: Set<String>] = [:]
        for (digest, owner) in input["claims"]?.dictionary ?? [:] {
            claims[try text(owner), default: []].insert(digest.text)
        }
        let handoffs = try items(input["records"]).compactMap {
            UsageSummaryInput.handoff(try XCTUnwrap($0["payload"]), owner: try text($0["owner"]))
        }
        let receipts = try items(input["receipts"]).compactMap {
            try? Summary.BindingReceipt(XCTUnwrap($0["payload"]), owner: text($0["owner"]))
        }
        let confirmed = input["confirmed"].flatMap { try? Summary.BindingEvidence($0) }
        let prior = UsageSummaryState(subject: subject, handoffs: input["applied"]?.items?.compactMap(\.text) ?? [],
            requestDetail: "partial", bindingEvidence: confirmed)
        let others = (input["other_bindings"]?.items ?? []).compactMap { try? Summary.BindingEvidence($0) }
        let otherPins = others.map {
            UsageSummaryState(subject: $0.subject, handoffs: [$0.decisionDigest], requestDetail: "partial", bindingEvidence: $0)
        }
        var projection = UsageSummaryInput(now: 0, pricing: UPF.pricing, handoffs: handoffs,
            validClaims: claims, reference: .init(states: [prior] + otherPins))
        projection.bindingReceipts = receipts
        let resolved = Summary.resolve(projection).vias[via]
        let evidence = resolved?.evidence.flatMap { $0.subject == subject ? $0 : nil }
        let status: String
        if resolved?.conflict == true { status = "conflict" }
        else if resolved?.awaitingEvidence == true { status = "awaiting_evidence" }
        else { status = evidence == nil ? "recovery" : "confirmed" }
        let contract: SyncJSON = .object(["binding": evidence?.payload ?? .null, "status": .string(status)])
        if includeState {
            let state = try XCTUnwrap(input["state"])
            let bindings = Summary.bindingBoundaries(subject: subject, via: via, state: try XCTUnwrap(resolved),
                                                      valid: Summary.validHandoffs(projection), prior: prior.bindings)
            let projected = state.setting("binding_evidence", .array(bindings.map(\.payload)))
            XCTAssertNoThrow(try Summary.state(projected))
            return .object(["contract": contract, "state": projected])
        }
        return contract
    }

    private func consentEntries(_ value: SyncJSON?) throws -> [Summary.Consent] {
        try (value?.items ?? []).compactMap { entry in
            guard var consent = try? Summary.Consent(XCTUnwrap(entry["payload"]), owner: text(entry["owner"])) else { return nil }
            consent.streamHead = entry["head"]?.number
            return consent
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
        var claimsByOwner: [String: Set<String>] = [:]
        var claimHeadsByOwner: [String: [String: Int64]] = [:]
        if input["claims"] != nil {
            let selected = try selectClaims(input)
            let valid = Set(selected["valid"]?.items?.compactMap(\.text) ?? [])
            for entry in input["claims"]?.items ?? [] {
                guard let body = entry["payload"], let claim = try? Summary.Claim(body), valid.contains(claim.digest) else { continue }
                claimsByOwner[claim.publisher, default: []].insert(claim.digest)
                claimHeadsByOwner[claim.publisher, default: [:]][claim.digest] = entry["head"]?.number
            }
        }
        let revisions = try items(input["revisions"]).compactMap { record -> UsageSummaryInput.SubjectRevision? in
            let owner = try text(record["owner"])
            guard var revision = UsageSummaryInput.subjectRevision(try XCTUnwrap(record["payload"]), owner: owner) else { return nil }
            revision.streamHead = record["head"]?.number
            if revision.origin == "writer", revision.operationID != nil, revision.revision == 1,
               !Summary.writerRootAuthorized(revision, head: record["head"]?.number ?? 0,
                    claimHeads: claimHeadsByOwner[owner] ?? [:], validClaims: claimsByOwner) { return nil }
            return revision
        }
        let applied = input["applied_revision"]?.text
        let state = UsageSummaryState(subject: subject, revision: applied.map { .init(number: 1, digest: $0) },
                                      requestDetail: "none")
        var projection = UsageSummaryInput(now: 0, pricing: .init(revision: "", digest: ""), devices: devices,
            subjects: revisions, validClaims: claimsByOwner, reference: .init(states: [state]),
            unavailableSummaryOwners: unavailable)
        projection.consents = try consentEntries(input["consents"])
        let selected = Summary.selectSubjects(projection)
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

    private func pauseMarkerRounds(_ input: SyncJSON) throws -> SyncJSON {
        let rawPrior = try XCTUnwrap(input["prior_state"])
        var prior = try Summary.state(rawPrior)
        var refPrior = prior
        let writer = try text(input["writer"])
        let roster = try XCTUnwrap(input["owners"]?.dictionary)
        let times = try items(input["times"])
        let events = try times.enumerated().map { index, time in
            UPF.event(writer, id: nil, t: try XCTUnwrap(time.number), tokens: 1 << index, cost: 1)
        }
        return try .array(items(input["snapshots"]).map { snapshot in
            let revisions = try items(snapshot["revisions"]).compactMap {
                UsageSummaryInput.subjectRevision(try XCTUnwrap($0["payload"]), owner: try text($0["owner"]))
            }
            let markerVia = try text(snapshot["marker"]?["via"])
            let hour = try XCTUnwrap(UsageSummaryInput.hourValue(text(snapshot["marker"]?["hour"])))
            let devices = roster.keys.map { UPF.full($0.text) } + [UPF.writer(writer, marker: .init(via: markerVia, hour: hour))]
            var projection = UsageSummaryInput(now: events.map(\.t).max() ?? hour, pricing: UPF.pricing,
                devices: devices, writerEvents: [writer: events], subjects: revisions, reference: .init(states: [prior]))
            let plan = try XCTUnwrap(Summary.resolve(projection).writers[writer])
            let projected = try UsageProjection.run(projection).get()
            projection.reference = .init(states: [refPrior])
            let reference = UsageReconciler.reconcile(projection)
            XCTAssertEqual(projected.states, reference.states)
            XCTAssertEqual(projected.days, reference.days)
            prior = try Summary.state(XCTUnwrap(projected.states.first { $0.subject == prior.subject }).payload)
            refPrior = try Summary.state(XCTUnwrap(reference.states.first { $0.subject == refPrior.subject }).payload)
            let tokens = projected.days.filter { $0.subject == nil }.reduce(Int64(0)) { $0 + $1.tokens }
            let counted = times.enumerated().compactMap { index, value in tokens & (1 << index) != 0 ? value : nil }
            // Python's fixture leaves unrelated projected fields as supplied by its baseline.
            var state = rawPrior
            for key in ["revision", "link", "writers", "handoffs", "time_zone", "history", "history_reason", "legacy_via"] {
                state = state.setting(SyncJSONKey(key), prior.payload[key])
            }
            return .object(["paused_state": state, "writer_link": .string(plan.link),
                            "writer_from": plan.lower.map { .string(UsageSummaryState.hourText($0)) } ?? .null,
                            "counted": .array(counted)])
        })
    }

    private func pauseRoundtrip(_ input: SyncJSON) throws -> SyncJSON {
        let prior = try Summary.state(XCTUnwrap(input["prior_state"]))
        let writer = try XCTUnwrap(prior.writers.first)
        let handoff = try XCTUnwrap(input["handoff"])
        let via = try text(handoff["via"])
        let records = try items(handoff["records"]).compactMap {
            UsageSummaryInput.handoff(try XCTUnwrap($0["payload"]), owner: try text($0["owner"]))
        }
        var claims: [String: Set<String>] = [:]
        for (digest, owner) in try XCTUnwrap(handoff["claims"]?.dictionary) {
            claims[try text(owner), default: []].insert(digest.text)
        }
        let roster = try XCTUnwrap(input["owners"]?.dictionary)
        let times = try items(input["times"])
        let now = times.compactMap(\.number).max() ?? 0
        let devices = roster.keys.map { UPF.full($0.text) } + [UPF.writer(writer, marker: .init(via: via, hour: now - now % 3600))]
        var previous = prior
        return try .array(items(input["snapshots"]).map { snapshot in
            let revisions = try items(snapshot).compactMap {
                UsageSummaryInput.subjectRevision(try XCTUnwrap($0["payload"]), owner: try text($0["owner"]))
            }
            let projection = UsageSummaryInput(now: now, pricing: UPF.pricing, devices: devices, subjects: revisions,
                handoffs: records, validClaims: claims, reference: .init(states: [previous]))
            let resolved = Summary.resolve(projection)
            let plan = try XCTUnwrap(resolved.writers[writer])
            let paused = resolved.subjects.paused.contains(prior.subject)
            let live = try UsageProjection.run(projection).get()
            let actual = try XCTUnwrap(live.states.first { $0.subject == prior.subject })
            XCTAssertEqual(UsageReconciler.reconcile(projection).states.first { $0.subject == prior.subject }, actual)
            if paused { previous = actual }
            // This vector supplies a synthetic baseline for state fields
            // independent of pinning, such as coverage and actual usage.
            var projected = paused ? actual : prior
            // On recovery the vector retains its synthetic baseline authorship
            // and uses the producer hint emitted by the Swift projection.
            projected.legacyVia = actual.legacyVia
            var state = try XCTUnwrap(input["prior_state"])
            for key in ["revision", "link", "handoffs", "writers", "time_zone", "history", "history_reason", "legacy_via"] {
                state = state.setting(SyncJSONKey(key), projected.payload[key])
            }
            let zone = plan.link == "bound" ? plan.zone : (projected.timeZone ?? prior.timeZone ?? "UTC")
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let labels = try times.map { value in
                let parts = calendar.dateComponents([.year, .month, .day],
                    from: Date(timeIntervalSince1970: Double(try XCTUnwrap(value.number))))
                return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            }
            let bound = resolved.vias[via]?.bound
            func hour(_ time: Int64?) -> SyncJSON { time.map { .string(UsageSummaryState.hourText($0)) } ?? .null }
            let eligibleLegacy = times.filter { time in bound.map { (time.number ?? 0) < $0 } ?? true }
            let eligibleWriter = plan.held ? [] : times.filter { time in plan.lower.map { (time.number ?? 0) >= $0 } ?? true }
            return .object(["paused": .bool(paused), "sharing": .bool(resolved.subjects.selected[prior.subject]?.sharing == true && !paused),
                "state": state, "day_labels": strings(labels), "plan": .object([
                    "legacy_before": hour(bound), "writer_from": hour(plan.lower), "held": .bool(plan.held),
                    "eligible_by_hour": .object(["legacy": .array(eligibleLegacy), "writer": .array(eligibleWriter)])
                ])])
        })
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
        let projection = UsageSummaryInput(now: 0, pricing: UPF.pricing, devices: devices,
            subjects: [revision], handoffs: decoded, validClaims: digestByOwner, reference: .init(states: [applied]))
        let result = Summary.resolve(projection)
        let reference = UsageReconciler.reconcile(projection)
        for (writer, plan) in result.writers {
            XCTAssertEqual(reference.states.first { $0.subject == writer }?.link, plan.link, writer)
        }
        guard let state = result.vias[via] else {
            return .object(["applied": .array([]), "tips": .array([]), "conflict": .bool(false),
                            "decisions": .object([:]), "held": .array([]),
                            "invalid": strings(all.subtracting(result.validHandoffs).sorted()),
                            "legacy_before": .null, "partial_from_hour": .null])
        }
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

extension DeviceSyncUsageSummaryVectorTests {
    func testColdReaderChecksAncestorCheckpointWhenChildDropsFloor() throws {
        let vector = try Self.fixture()
        let input = try XCTUnwrap(vector["cases"]?["cold-reader-enforces-checkpoint-floor"]?["input"])
        let tip = try Summary.Claim(XCTUnwrap(input["claim"]))
        let ancestor = try Summary.Claim(XCTUnwrap(input["claim"]).setting("epoch", .int(1))
            .setting("id", .string("authority/1/\(tip.publisher)"))
            .setting("previous_claim", .null).setting("reason", .string("restart")))
        let floor = try Summary.Checkpoint(XCTUnwrap(input["checkpoint"]))
        let empty = try Summary.Checkpoint(XCTUnwrap(input["checkpoint"])
            .setting("required_inputs", .array([])).setting("predecessor_inputs", .array([])))
        let authority = Summary.Authority(chain: [ancestor, tip], validClaims: [:],
                                          checkpoints: [ancestor.digest: floor, tip.digest: empty], orphaned: [])
        let result = try Summary.acceptance(Summary.Manifest(XCTUnwrap(input["manifest"])),
            owner: tip.publisher, authority: authority, days: items(input["days"]), states: items(input["states"]))
        XCTAssertEqual(result, .checkpointFloor)
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testAdoptionRefusesSiblingRevisionEvenWhenRootMatches() {
        let subject = "fixture"
        let root = "root"
        let before = UsageSummaryState(subject: subject, revision: .init(number: 2, digest: "old"),
                                      timeZone: "UTC", requestDetail: "none")
        var after = before
        after.revision = .init(number: 2, digest: "sibling")
        let pins = [Summary.AdoptionPin(state: before, root: root)]
        let roots = ["old": root, "sibling": root]
        XCTAssertNil(Summary.continuePins(pins, states: [after], roots: roots, ancestors: ["sibling": [root]],
                                          grants: [:], closed: [], validResolutions: [:]))
        after.revision = .init(number: 3, digest: "child")
        XCTAssertNotNil(Summary.continuePins(pins, states: [after], roots: ["child": root], ancestors: ["child": ["old", root]],
                                             grants: [:], closed: [], validResolutions: [:]))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testPinnedEditKeepsItsDescendantsWhenLowerOwnerSiblingAppears() {
        let root = UPF.writerRevision(UPF.w1, zone: "UTC")
        var accepted = root
        accepted.revision = 2
        accepted.previous = root.digest
        accepted.name = "Accepted"
        accepted.owner = UPF.macB
        accepted.digest = SyncCrypto.b64(Data(repeating: 9, count: 32))
        var sibling = accepted
        sibling.owner = UPF.macA
        sibling.name = "Late sibling"
        sibling.digest = SyncCrypto.b64(Data(repeating: 10, count: 32))
        var descendant = accepted
        descendant.revision = 3
        descendant.previous = accepted.digest
        descendant.name = "Descendant"
        descendant.digest = SyncCrypto.b64(Data(repeating: 11, count: 32))
        let prior = UsageSummaryState(subject: root.subject, revision: .init(number: 2, digest: accepted.digest),
                                      requestDetail: "full")
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB)],
                             subjects: [root, accepted, sibling, descendant], reference: .init(states: [prior]))
        XCTAssertEqual(SyncUsageSummary.selectSubjects(input).selected[root.subject]?.digest, descendant.digest)
    }

    func testWriterUnreadRootAcceptsUnchangedPinWithoutLegacyHistory() {
        let pin = UsageSummaryState(subject: UPF.w1, revision: .init(number: 1, digest: UPF.claimA),
                                    timeZone: "UTC", requestDetail: "full")
        let proof: SyncJSON = .object([SyncJSONKey(UPF.w1): .object(["root_unread": .bool(true)])])
        XCTAssertNil(SyncUsageSummary.continuityVerdict(
            pins: [.object(["subject": .string(pin.subject), "state": pin.payload, "root": .string(UPF.claimA)])],
            states: [pin.payload], verified: proof))
    }

    func testRejectDoesNotDisplaceOtherWritersBindWithOrWithoutPriorState() throws {
        let root = UPF.revision()
        let hour = UPF.at("2026-12-20T17")
        let reject = UPF.handoff(writer: UPF.w1, hour: hour, binding: "reject")
        let bind = UPF.handoff(writer: UPF.w2, hour: hour + 3600)
        let first = SyncUsageSummary.BindingEvidence(reject)
        let prior = UsageSummaryState(subject: root.subject, handoffs: [reject.digest], requestDetail: "partial",
                                      bindingEvidence: first)
        let devices = [UPF.full(UPF.macA), UPF.writer(UPF.w1), UPF.writer(UPF.w2)]
        let live = UPF.input(devices: devices, subjects: [root], handoffs: [reject, bind], reference: .init(states: [prior]))
        XCTAssertEqual(SyncUsageSummary.resolve(live).vias[UPF.producer]?.contractWriter, UPF.w2)
        let state = try XCTUnwrap(UsageProjection.run(live).get().states.first { $0.subject == root.subject })
        XCTAssertNoThrow(try SyncUsageSummary.state(state.payload))
        var cold = live
        cold.reference = .empty
        cold.handoffs = []
        cold.bindingReceipts = try [reject, bind].map { record in
            let evidence = SyncUsageSummary.BindingEvidence(record)
            let receipt = evidence.payload.setting("schema", .int(1)).setting("kind", .string("usage_summary_binding"))
                .setting("id", .string("binding/\(record.subject)/\(record.digest)"))
                .setting("attested_claim", .string(record.authorityClaim)).setting("decision", .int(1))
                .setting("resolves", .array([]))
            return try SyncUsageSummary.BindingReceipt(receipt, owner: record.owner)
        }
        let resolved = SyncUsageSummary.resolve(cold)
        XCTAssertFalse(resolved.vias[UPF.producer]?.conflict ?? true)
        XCTAssertEqual(resolved.vias[UPF.producer]?.contractWriter, UPF.w2)
    }

    func testBindingReceiptCannotProxyPresentResolutionWithWrongMarker() throws {
        let hour = UPF.at("2026-12-20T17")
        let first = UPF.handoff(writer: UPF.w1, hour: hour)
        let second = UPF.handoff(writer: UPF.w2, hour: hour + 3600)
        let resolution = UPF.handoff(writer: UPF.w1, hour: hour, decision: 2,
                                     resolves: [first.digest, second.digest], markerHead: first.markerHead + 1)
        let evidence = SyncUsageSummary.BindingEvidence(resolution)
        let wire = evidence.payload.setting("schema", .int(1)).setting("kind", .string("usage_summary_binding"))
            .setting("id", .string("binding/\(resolution.subject)/\(resolution.digest)"))
            .setting("attested_claim", .string(resolution.authorityClaim)).setting("decision", .int(resolution.decision))
            .setting("resolves", .array(resolution.resolves.map(SyncJSON.string)))
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
                              subjects: [UPF.revision()], handoffs: [first, second, resolution])
        input.bindingReceipts = [try SyncUsageSummary.BindingReceipt(wire, owner: resolution.owner)]

        let present = try XCTUnwrap(SyncUsageSummary.resolve(input).vias[UPF.producer])
        XCTAssertTrue(present.conflict)
        XCTAssertEqual(Set(present.tips), [first.digest, second.digest])

        var pinned = input
        pinned.handoffs = [first, resolution]
        pinned.reference = .init(states: [
            UsageSummaryState(subject: resolution.subject, handoffs: [resolution.digest], link: "bound",
                              writers: [resolution.writer], requestDetail: "partial", bindingEvidence: evidence)
        ])
        XCTAssertEqual(SyncUsageSummary.resolve(pinned).vias[UPF.producer]?.awaitingEvidence, true)

        input.handoffs.removeLast()
        let absent = try XCTUnwrap(SyncUsageSummary.resolve(input).vias[UPF.producer])
        XCTAssertFalse(absent.conflict)
        XCTAssertEqual(absent.tips, [resolution.digest])
    }

    func testOnlyLettersAndNumbersSatisfyModelIdentity() {
        XCTAssertFalse(SyncUsage.validModel("\u{0301}"))
        XCTAssertTrue(SyncUsage.validModel("é"))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testRejectsInvalidSubjectStateDomains() {
        let legacy = UsageSummaryState(subject: UPF.revision().subject, history: "unknown", requestDetail: "none")
        XCTAssertThrowsError(try SyncUsageSummary.state(legacy.payload))
        let writer = UsageSummaryState(subject: UPF.w1, requestDetail: "full")
        XCTAssertThrowsError(try SyncUsageSummary.state(writer.payload.setting("writers", .array([.string(UPF.w2), .string(UPF.w2)]))))
        XCTAssertThrowsError(try SyncUsageSummary.state(writer.payload.setting("grant", .null)))
        XCTAssertThrowsError(try SyncUsageSummary.state(writer.payload.setting("binding_evidence", .array([]))))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testCrossSubjectBindConflictKeepsOnlyConfirmedBoundary() throws {
        let first = UPF.revision()
        let otherProducer = UPF.w2
        let second = UPF.revision(producer: otherProducer)
        let hour = UPF.at("2026-12-20T17")
        let bind = UPF.handoff(writer: UPF.w1, hour: hour)
        let other = UPF.handoff(writer: UPF.w1, hour: hour + 3600, via: otherProducer)
        let devices = [UPF.full(UPF.macA), UPF.writer(UPF.w1)]
        var input = UPF.input(devices: devices, subjects: [first, second], handoffs: [bind, other])
        let cold = SyncUsageSummary.resolve(input)
        XCTAssertTrue(try XCTUnwrap(cold.vias[UPF.producer]).conflict)
        XCTAssertTrue(try XCTUnwrap(cold.vias[otherProducer]).conflict)
        XCTAssertTrue(try XCTUnwrap(cold.writers[UPF.w1]).held)
        input.reference = .init(states: [
            UsageSummaryState(subject: first.subject, handoffs: [bind.digest], link: "bound", writers: [UPF.w1],
                              requestDetail: "partial", bindingEvidence: .init(bind))
        ])
        let pinned = SyncUsageSummary.resolve(input)
        XCTAssertEqual(pinned.vias[UPF.producer]?.bound, hour)
        XCTAssertNil(pinned.vias[otherProducer]?.contractWriter)
        XCTAssertEqual(pinned.writers[UPF.w1]?.via, UPF.producer)
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testOldSubjectIdentifiersAndSharingFieldsAreIsolated() throws {
        let wire = UPF.revisionJSON(owner: UPF.macA)
        let id = try XCTUnwrap(wire["id"]?.text)
        let obsolete = id.split(separator: "/").prefix(3).joined(separator: "/")
        XCTAssertNil(UsageSummaryInput.subjectRevision(wire.setting("id", .string(obsolete)).setting("sharing", .bool(true)), owner: UPF.macA))
        XCTAssertNil(UsageSummaryInput.subjectRevision(wire.setting("sharing", .bool(true)), owner: UPF.macA))
    }

    func testContinuityAcceptsNewGrantThatWasRestoredAndWithdrawnWhileOffline() throws {
        let root = UPF.revision()
        let withdrawal = UPF.consent(root)
        let restore = UPF.consent(root, restore: withdrawal)
        let nextWithdrawal = UPF.consent(root, generation: restore.digest)
        let grant = SyncUsageSummary.resolveGrant(root: root, records: [withdrawal, restore, nextWithdrawal],
                                                  fullOwners: [UPF.macA], closed: [])
        XCTAssertEqual(grant.status, .closed)
        let before = UsageSummaryState(subject: root.subject, revision: .init(number: 1, digest: root.digest),
                                       timeZone: "UTC", history: "complete", requestDetail: "none", grant: root.digest)
        var after = before
        after.grant = grant.generation
        after.history = "withdrawn"
        after.historyReason = "sharing_paused"
        XCTAssertNotNil(SyncUsageSummary.continuePins([.init(state: before, root: root.digest)], states: [after],
            roots: [root.digest: root.digest], ancestors: [:], grants: [root.subject: grant],
            closed: [root.digest, grant.generation], validResolutions: [:]))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testPinnedLegacyStateMayDropOnlyWriterWithVerifiedMovedMarker() {
        let root = UPF.revision()
        let before = UsageSummaryState(subject: root.subject, revision: .init(number: 1, digest: root.digest),
            timeZone: "UTC", history: "complete", link: "confirm_again", writers: [UPF.w1, UPF.w2],
            requestDetail: "none", legacyVia: UPF.producer, grant: root.digest)
        var after = before
        after.history = "withdrawn"
        after.historyReason = "sharing_paused"
        after.writers = [UPF.w2]
        let pins = [SyncUsageSummary.AdoptionPin(state: before, root: root.digest)]
        XCTAssertNil(SyncUsageSummary.continuePins(pins, states: [after], roots: [:], ancestors: [:],
            grants: [:], closed: [], validResolutions: [:]))
        XCTAssertNotNil(SyncUsageSummary.continuePins(pins, states: [after], roots: [:], ancestors: [:],
            grants: [:], closed: [], validResolutions: [:], movedWriters: [root.subject: [UPF.w1]]))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testTwoResolutionLevelsPreserveOriginalPinAndAllowRejectState() throws {
        let root = UPF.revision()
        let hour = UPF.at("2026-12-20T17")
        let bind = UPF.handoff(writer: UPF.w1, hour: hour)
        let reject = UPF.handoff(writer: UPF.w1, hour: hour, binding: "reject")
        let first = UPF.handoff(writer: UPF.w1, hour: hour, decision: 2, resolves: [bind.digest, reject.digest])
        let competing = UPF.handoff(writer: UPF.w1, hour: hour + 3600, binding: "reject", owner: UPF.macB, claim: UPF.claimB)
        let final = UPF.handoff(writer: UPF.w1, hour: competing.hour, binding: "reject", decision: 3,
                                resolves: [first.digest, competing.digest])
        let pinned = UsageSummaryState(subject: root.subject, revision: .init(number: 1, digest: root.digest),
            handoffs: [bind.digest], link: "bound", writers: [UPF.w1], requestDetail: "partial",
            legacyVia: UPF.producer, grant: root.digest, bindingEvidence: .init(bind))
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.writer(UPF.w1)], subjects: [root],
            handoffs: [bind, reject, first, competing, final], reference: .init(states: [pinned]))
        let valid = SyncUsageSummary.validHandoffs(input)
        XCTAssertNotNil(valid[final.digest])
        let result = try UsageProjection.run(input).get()
        let state = try XCTUnwrap(result.states.first { $0.subject == root.subject })
        XCTAssertEqual(state.bindings.map(\.decisionDigest), [final.digest])
        XCTAssertNoThrow(try SyncUsageSummary.state(state.payload))
        XCTAssertNotNil(SyncUsageSummary.continuePins([.init(state: pinned, root: root.digest)], states: [state],
            roots: [root.digest: root.digest], ancestors: [:], grants: [:], closed: [], validResolutions: valid))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testIndependentRejectCannotCertifyAnotherWritersMissingBind() {
        let root = UPF.revision()
        let hour = UPF.at("2026-12-20T17")
        let reject = UPF.handoff(writer: UPF.w1, hour: hour, binding: "reject")
        let lost = UPF.handoff(writer: UPF.w2, hour: hour)
        let competing = UPF.handoff(writer: UPF.w2, hour: hour + 3600)
        let prior = UsageSummaryState(subject: root.subject, handoffs: [reject.digest, lost.digest].sorted(),
            link: "bound", writers: [UPF.w2], requestDetail: "partial", legacyVia: UPF.producer,
            bindingEvidence: .init(reject))
        let input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1),
            UPF.writer(UPF.w2, marker: .init(via: UPF.producer, hour: hour))], subjects: [root],
            handoffs: [reject, competing], reference: .init(states: [prior]))
        let resolved = SyncUsageSummary.resolve(input)
        XCTAssertNil(resolved.vias[UPF.producer]?.contractWriter)
        XCTAssertEqual(resolved.writers[UPF.w2]?.link, "confirm_again")
        XCTAssertEqual(resolved.writers[UPF.w1]?.link, "rejected")
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testUnavailableSummaryOwnerRequiresAnExplicitRestart() throws {
        let fixture = try Self.fixture()
        let existing = try XCTUnwrap(fixture["cases"]?["orphan-only-waits-without-initial"]?["input"])
        let authority = try XCTUnwrap(existing["authority"])
        let owners = try XCTUnwrap(authority["owners"]?.dictionary)
        let entry = try XCTUnwrap(owners.sorted { $0.key.text < $1.key.text }.first)
        let owner = entry.value.setting("revoked_at", .int(4)).setting("last_complete", .bool(false))
        let withoutClaims = authority.setting("claims", .array([])).setting("owners", .object([entry.key: owner]))
        let input = existing.setting("authority", withoutClaims).setting("adopted_result", .bool(false))
        XCTAssertEqual(try evaluate("creation_action", input, label: nil, payloads: [:]), .string("wait"))
        XCTAssertEqual(try evaluate("creation_action", input.setting("restart_confirmed", .bool(true)), label: nil, payloads: [:]),
                       .string("restart"))
    }
}

extension DeviceSyncUsageSummaryVectorTests {
    func testRootlessPausedPinLearnsVerifiedRootWithoutAllowingSibling() throws {
        let root = UPF.revision()
        let state = UsageSummaryState(subject: root.subject, revision: .init(number: 1, digest: root.digest),
            timeZone: "UTC", history: "withdrawn", historyReason: "sharing_paused", requestDetail: "none")
        let carried = try XCTUnwrap(Summary.continuePins([.init(state: state, root: nil)], states: [state],
            roots: [:], ancestors: [:], grants: [:], closed: [], validResolutions: [:]))
        var readable = state
        readable.history = "complete"
        readable.historyReason = nil
        let adopted = try XCTUnwrap(Summary.continuePins(carried, states: [readable],
            roots: [root.digest: root.digest], ancestors: [:], grants: [:], closed: [], validResolutions: [:]))
        XCTAssertNil(Summary.continuePins(adopted, states: [readable],
            roots: [root.digest: UPF.claimA], ancestors: [:], grants: [:], closed: [], validResolutions: [:]))
        let other = UPF.revision(owner: UPF.macB)
        readable.revision = .init(number: 1, digest: other.digest)
        XCTAssertNil(Summary.continuePins(carried, states: [readable],
            roots: [other.digest: other.digest], ancestors: [:], grants: [:], closed: [], validResolutions: [:]))
    }

    func testCalculatedPauseWithReadableLegacyRevisionContinuesTheAcceptedPin() throws {
        let root = UPF.revision(zone: "Asia/Tokyo")
        let fact = UPF.fact("legacy", t: UPF.at("2026-12-20T12"), input: 7)
        let baseline = UPF.input(devices: [UPF.full(UPF.macA)],
            feeds: [UPF.feed([fact])], subjects: [root])
        let open = try UsageProjection.run(baseline).get()
        let before = try XCTUnwrap(open.states.first { $0.subject == root.subject })
        XCTAssertEqual(before.timeZone, "Asia/Tokyo")
        for locallyLatched in [true, false] {
            var next = baseline
            next.reference = .init(states: open.states)
            if locallyLatched {
                next.closedGrants = [root.digest]
            } else {
                next.legacyFeeds = [UPF.feed([], coverage: UPF.coverage([], state: "withdrawn"))]
            }
            let after = try UsageProjection.run(next).get().states
            XCTAssertEqual(after.first?.historyReason, "sharing_paused")
            let grants = Summary.selectSubjects(next).grants
            XCTAssertNotNil(Summary.continuePins([.init(state: before, root: root.digest)], states: after,
                roots: [root.digest: root.digest], ancestors: [:], grants: grants,
                closed: next.closedGrants, validResolutions: [:]), "local latch: \(locallyLatched)")
        }
    }

    func testCalculatedResultCarriesRevokedUnavailableWriterPinWithoutItsUsage() throws {
        let revision = UPF.writerRevision(UPF.w1, zone: "UTC")
        let event = UPF.event(UPF.w1, id: "writer", t: UPF.now - 3600, tokens: 9, cost: 1)
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.writer(UPF.w1)], writers: [UPF.w1: [event]], subjects: [revision])
        let result = try UsageProjection.run(input).get()
        let before = try XCTUnwrap(result.states.first { $0.subject == UPF.w1 })
        XCTAssertNotNil(before.revision)
        XCTAssertTrue(result.days.contains { $0.subject == UPF.w1 })
        input.reference = .init(states: result.states)
        input.devices[1].revoked = true
        input.devices[1].unavailable = true
        let after = try UsageProjection.run(input).get()
        XCTAssertFalse(after.days.contains { $0.subject == UPF.w1 })
        XCTAssertEqual(after.states.first { $0.subject == UPF.w1 }, before)
        XCTAssertNotNil(Summary.continuePins([.init(state: before, root: revision.digest)], states: after.states,
            roots: [revision.digest: revision.digest], ancestors: [:], grants: [:], closed: [], validResolutions: [:]))
    }
}
