import Foundation

extension SyncUsageSummary {
    /// Independently retained control evidence for every pinned subject.
    package struct AdoptionPin: Sendable {
        package let state: UsageSummaryState
        let root: String?
        package let name: String?

        package init(state: UsageSummaryState, root: String?, name: String? = nil) {
            self.state = state
            self.root = root
            self.name = name
        }

        var wire: SyncJSON {
            SyncJSON.object(["subject": .string(state.subject), "state": state.payload, "root": root.map(SyncJSON.string) ?? .null])
                .setting("name", name.map(SyncJSON.string))
        }

        init(_ wire: SyncJSON) throws {
            guard let state = wire["state"] else { throw SyncProtocolError("usage_summary_continuity") }
            self.init(state: try SyncUsageSummary.state(state), root: wire["root"]?.text, name: wire["name"]?.text)
        }
    }

    package static func continuePins(_ prior: [AdoptionPin], states: [UsageSummaryState],
                                    roots: [String: String], ancestors: [String: Set<String>],
                                    grants: [String: Grant], closed: Set<String>,
                                    validResolutions: [String: UsageSummaryInput.HandoffRecord],
                                    movedWriters: [String: Set<String>] = [:],
                                    names: [String: String] = [:],
                                    payloads: [SyncJSON]? = nil) -> [AdoptionPin]? {
        var proof: [SyncJSONKey: SyncJSON] = [:]
        let oldBySubject = Dictionary(prior.map { ($0.state.subject, $0) }, uniquingKeysWith: { first, _ in first })
        for state in states {
            let prior = oldBySubject[state.subject]
            let old = prior?.state
            let root = state.revision.flatMap { roots[$0.digest] }
            let continues: Bool
            if let priorRevision = old?.revision?.digest, let candidateRevision = state.revision?.digest {
                continues = ancestors[candidateRevision]?.contains(priorRevision) == true
            } else {
                continues = false
            }
            var proofRow: SyncJSON = .object(["root": root.map(SyncJSON.string) ?? .null,
                "root_unread": .bool(oldBySubject[state.subject]?.root != nil && root == nil),
                "revision": state.payload["revision"] ?? .null,
                "continues_revision": .bool(continues && root != nil && (prior?.root == nil || root == prior?.root))])
            if let name = state.revision.flatMap({ names[$0.digest] }) {
                proofRow = proofRow.setting("name", .string(name))
            }
            if let moved = movedWriters[state.subject], !moved.isEmpty {
                proofRow = proofRow.setting("moved_writers", .array(moved.sorted().map(SyncJSON.string)))
            }
            var replacements: [SyncJSONKey: SyncJSON] = [:]
            for previous in old?.bindings ?? [] where !state.bindings.contains(previous) {
                if let evidence = state.bindings.first(where: { candidate in
                    validResolutions[candidate.decisionDigest].map {
                        resolves($0, ancestor: previous.decisionDigest, in: validResolutions) && BindingEvidence($0) == candidate
                    } == true
                }) { replacements[SyncJSONKey(previous.decisionDigest)] = evidence.payload }
            }
            proofRow = proofRow.setting("resolved_bindings", .object(replacements))
            if let grant = grants[state.subject], let evidence = grantContinuationEvidence(grant, state: state) {
                proofRow = proofRow.setting("grant", evidence["grant"]).setting("retired_grants", evidence["retired_grants"])
            }
            proof[SyncJSONKey(state.subject)] = proofRow
        }
        let pins = prior.map { pin -> SyncJSON in
            if let grant = pin.state.grant, closed.contains(grant) { return pin.wire.setting("closed_grant", .string(grant)) }
            return pin.wire
        }
        for state in states {
            if let grant = grants[state.subject], grant.status != .open {
                guard state.grant == grant.generation, state.history == "withdrawn" else { return nil }
            }
        }
        guard continuityVerdict(pins: pins, states: payloads ?? states.map(\.payload), verified: .object(proof)) == nil else { return nil }
        return states.compactMap { state in
            guard let revision = state.revision else { return nil }
            return .init(state: state, root: roots[revision.digest] ?? oldBySubject[state.subject]?.root,
                         name: names[revision.digest] ?? oldBySubject[state.subject]?.name)
        }
    }
}

extension SyncUsageSummary {
    package static func grantContinuationEvidence(_ grant: Grant, state: UsageSummaryState) -> SyncJSON? {
        guard state.grant == grant.generation, !grant.previousGenerations.isEmpty,
              (grant.status == .closed && state.history == "withdrawn") ||
              (grant.status == .open && state.history != "withdrawn") else { return nil }
        return .object(["grant": .string(grant.generation),
                        "retired_grants": .array(grant.previousGenerations.sorted().map(SyncJSON.string))])
    }

    /// Verdict over authenticated controls and a candidate state set. An
    /// unread root permits only an exact paused carry-forward.
    package static func continuityVerdict(pins: [SyncJSON], states: [SyncJSON], verified: SyncJSON,
                                          closedLatches: SyncJSON = .object([:]), missingAccepted: Bool = false) -> String? {
        let bySubject = Dictionary(states.compactMap { state in state["subject"]?.text.map { ($0, state) } },
                                   uniquingKeysWith: { first, _ in first })
        func restores(_ candidate: SyncJSON, evidence: SyncJSON?, old: SyncJSON?) -> Bool {
            let grant = candidate["grant"]?.text
            guard let old, grant != nil, evidence?["grant"]?.text == grant else { return false }
            return evidence?["restored_from"] == old || evidence?["retired_grants"]?.items?.contains(old) == true
        }
        for pin in pins {
            guard let subject = pin["subject"]?.text, let before = pin["state"], let after = bySubject[subject] else {
                return "continuity"
            }
            let checked = verified[subject]
            let paused = after["history"] == .string("withdrawn") && after["history_reason"] == .string("sharing_paused")
            if checked?["root_unread"] == .bool(true) {
                if subject.hasPrefix("s-") {
                    if !paused { return "continuity_pending" }
                } else {
                    let pinFields = ["revision", "time_zone", "link", "handoffs", "writers"]
                    if pinFields.contains(where: { before[$0] != after[$0] }) { return "continuity" }
                    let name = pin["name"] ?? before["name"]
                    if (after["name"] ?? name) != name || (checked?["name"] ?? name) != name { return "continuity" }
                }
            }
            let pinnedRoot = pin["root"]?.text
            let verifiedRoot = checked?["root"]?.text
            if let pinnedRoot, let verifiedRoot, verifiedRoot != pinnedRoot { return "continuity" }
            if before["revision"] != .null, before["revision"] != after["revision"] {
                guard let verifiedRoot, pinnedRoot == nil || verifiedRoot == pinnedRoot,
                      checked?["revision"] == after["revision"],
                      checked?["continues_revision"] == .bool(true) else { return "continuity" }
            }
            if paused {
                let fields = ["revision", "time_zone", "legacy_via", "handoffs", "link"]
                if fields.contains(where: { before[$0] != after[$0] }) { return "continuity" }
                let old = Set(before["writers"]?.items?.compactMap(\.text) ?? [])
                let moved = Set(checked?["moved_writers"]?.items?.compactMap(\.text) ?? [])
                if old.subtracting(moved) != Set(after["writers"]?.items?.compactMap(\.text) ?? []) { return "continuity" }
            }
            let previousBindings = before["binding_evidence"]?.items ?? []
            let currentBindings = after["binding_evidence"]?.items ?? []
            func sameBinding(_ left: SyncJSON, _ right: SyncJSON) -> Bool {
                guard let lhs = try? BindingEvidence(left), let rhs = try? BindingEvidence(right) else { return false }
                return lhs == rhs
            }
            for binding in previousBindings where !currentBindings.contains(where: { sameBinding(binding, $0) }) {
                guard let digest = binding["decision_digest"]?.text,
                      let replacement = checked?["resolved_bindings"]?[digest],
                      currentBindings.contains(where: { sameBinding(replacement, $0) }) else { return "continuity" }
            }
            if let old = before["grant"], old != .null, old != after["grant"], !restores(after, evidence: checked, old: old) {
                return "continuity"
            }
            if let closed = pin["closed_grant"] {
                if after["grant"] == closed {
                    if after["history"] != .string("withdrawn") { return "continuity" }
                } else if !restores(after, evidence: checked, old: closed) { return "continuity" }
            }
        }
        for (subject, grant) in closedLatches.dictionary ?? [:] {
            guard let after = bySubject[subject.text] else { continue }
            if after["grant"] == grant {
                if after["history"] != .string("withdrawn") { return "continuity" }
            } else if !restores(after, evidence: verified[subject.text], old: grant) { return "continuity" }
        }
        return missingAccepted ? "recovery_required" : nil
    }
}
