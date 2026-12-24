import Foundation

struct UsageDecisionState: Sendable {
    let mark: SyncStore.UsageSummaryReadMark
    let controls: SyncViewer.UsageSummaryControls
    let input: UsageSummaryInput
    let resolved: SyncUsageSummary.ResolvedInput
    let accepted: String?
    let markers: [String: SyncJSON]
    let localWithdrawals: [String: SyncJSON]
}

extension DeviceSyncEngine {
    /// Shared authority, subject and consent read used by both the projector
    /// and the legacy forwarder. Only visible verified heads are eligible.
    func usageDecisionState(_ current: Context, now: Int64) async throws -> UsageDecisionState {
        let store = self.store
        let mark = try await store.usageSummaryReadMark(includeDevice: true)
        let previous = try await store.acceptedUsageSummary(workspace: current.workspace)
        guard let pin = current.pin, let roster = pin.latest,
              let controls = try await SyncViewer(engine: self).usageSummaryControls(pin: pin, mark: mark, previous: previous) else {
            throw SyncProtocolError("usage_decision_changed")
        }
        var devices: [UsageSummaryInput.Device] = []
        var markers: [String: SyncJSON] = [:]
        for entry in roster.devices.values where entry.kind == .full || entry.isWriter {
            let head = try mark.visibleDevice[entry.id].map { try SyncHead(SyncJSON.parse($0)) }
            let verified = head != nil && (entry.active || head?.checkpoint == entry.last?[SyncCollection.device])
            let payload: SyncJSON?
            if verified {
                payload = try await store.visible(owner: entry.id, collection: SyncCollection.device, limit: 1).first
            } else {
                payload = nil
            }
            var marker: UsageSummaryInput.Marker?
            if entry.isWriter, let head, let wire = payload?["replaces"], let via = wire["via"]?.text,
               let label = wire["hour"]?.text, let hour = UsageSummaryInput.hourValue(label) {
                marker = .init(via: via, hour: hour)
                markers[entry.id] = wire.setting("head", .int(head.number)).setting("hash", .string(head.checkpoint.hash))
            }
            devices.append(.init(id: entry.id, kind: entry.isWriter ? .writer : .full, revoked: !entry.active,
                                 deviceHeadVerified: payload != nil, marker: marker,
                                 timeZone: payload?["time_zone"]?.text, name: payload?["name"]?.text))
        }
        let input = UsageSummaryInput(now: now, pricing: .init(revision: "", digest: ""), devices: devices,
            subjects: controls.revisions, handoffs: controls.handoffs, validClaims: controls.authority.validClaims,
            reference: .init(states: try previous?.states.map { try SyncUsageSummary.state($0) } ?? []),
            unavailableSummaryOwners: controls.unavailableSummaryOwners)
        guard let evidenced = try await store.resolveUsageConsent(input, workspace: current.workspace, mark: mark, includeDevice: true),
              try await store.acceptedUsageSummary(workspace: current.workspace)?.manifest.digest == previous?.manifest.digest else {
            throw SyncProtocolError("usage_decision_changed")
        }
        return .init(mark: mark, controls: controls, input: evidenced, resolved: SyncUsageSummary.resolve(evidenced),
                     accepted: previous?.manifest.digest, markers: markers,
                     localWithdrawals: try await store.localUsageWithdrawalIntents(workspace: current.workspace))
    }
}

#if DEBUG
enum UsageDecisionOperation: Sendable {
    case legacyRoot(workspace: UUID, producer: UUID, name: String, timeZone: String)
    case writerRoot(writer: String)
    case rename(subject: String, name: String)
    case withdraw(subject: String)
    case restore(subject: String, withdrawal: String)
    case bind(subject: String, writer: String)
    case reject(subject: String, writer: String)
    case resolve(subject: String, keep: String)

    var name: String {
        switch self {
        case .legacyRoot: return "legacy_root"
        case .writerRoot: return "writer_root"
        case .rename: return "rename"
        case .withdraw: return "withdraw"
        case .restore: return "restore"
        case .bind: return "bind"
        case .reject: return "reject"
        case .resolve: return "resolve"
        }
    }

    var subject: String {
        switch self {
        case let .legacyRoot(workspace, producer, _, _):
            return UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(), producer: producer.uuidString.lowercased())
        case let .writerRoot(writer): return writer
        case let .rename(subject, _), let .withdraw(subject), let .restore(subject, _),
             let .bind(subject, _), let .reject(subject, _), let .resolve(subject, _): return subject
        }
    }
}

struct UsageDecisionPlan: Sendable {
    let operation: UsageDecisionOperation
    let payload: SyncJSON
    let confirmation: SyncJSON
    fileprivate let now: Int64
}

extension DeviceSyncEngine {
    private func usageDecisionMember(writing: Bool) async throws -> Context {
        let current = try await member(writing: writing)
        try syncRequire(allowLoopback && current.configuration.origin.url.host == "127.0.0.1" &&
                        current.pin?.latest?.devices[current.device]?.kind == .full, "usage_decision_requires_loopback_full")
        return current
    }

    func debugUsageDecisions(now: Int64) async throws -> SyncUsageSummary.ResolvedInput {
        let current = try await usageDecisionMember(writing: false)
        return try await usageDecisionState(current, now: now).resolved
    }

    func debugPrepareUsageDecision(_ operation: UsageDecisionOperation, now: Int64) async throws -> UsageDecisionPlan {
        try await exclusive(reportFailures: false) {
            _ = try await usageDecisionMember(writing: true)
            try await catchUp()
            let current = try await usageDecisionMember(writing: true)
            let state = try await usageDecisionState(current, now: now)
            return try Self.usageDecisionPlan(operation, current: current, state: state, now: now)
        }
    }

    @discardableResult
    func debugCommitUsageDecision(_ plan: UsageDecisionPlan, beforeSigning: () async throws -> Void = {}) async throws -> String {
        try await exclusive(reportFailures: false) {
            _ = try await usageDecisionMember(writing: true)
            try await catchUp()
            try await flush(SyncCollection.usageSummary)
            let current = try await usageDecisionMember(writing: true)
            let state = try await usageDecisionState(current, now: plan.now)
            let fresh: UsageDecisionPlan
            do { fresh = try Self.usageDecisionPlan(plan.operation, current: current, state: state, now: plan.now) }
            catch { throw SyncProtocolError("usage_decision_changed") }
            try syncRequire(fresh.confirmation == plan.confirmation && fresh.payload == plan.payload, "usage_decision_changed")
            let subject = plan.operation.subject
            let mutation = SyncMutation(identifier: try plan.payload["id"]!.nonempty(), payload: plan.payload)
            let digest: String
            if let revision = UsageSummaryInput.subjectRevision(plan.payload, owner: current.device) {
                digest = revision.digest
            } else if let handoff = UsageSummaryInput.handoff(plan.payload, owner: current.device) {
                digest = handoff.digest
            } else {
                throw SyncProtocolError("usage_decision_payload")
            }
            let authorization = UsageAuthorityAuthorization.decision(plan.payload, sign: { isolatedStore, sign in
                let mark = try isolatedStore.usageSummaryReadMark(includeDevice: true)
                let accepted = try isolatedStore.acceptedUsageSummary(workspace: current.workspace)?.manifest.digest
                let observed = try isolatedStore.usageObservedWithdrawals(workspace: current.workspace)
                try syncRequire(mark == state.mark && accepted == state.accepted &&
                    observed == state.input.observedWithdrawals, "usage_decision_changed")
                if case .withdraw = plan.operation {
                    try isolatedStore.recordLocalUsageWithdrawal(workspace: current.workspace, subject: subject,
                                                                  digest: digest, payload: plan.payload)
                }
                return try sign()
            })
            try await beforeSigning()
            let pending = try await makeCommit(SyncCollection.usageSummary,
                work: Self.plaintext([mutation], reset: false, complete: true), authorizeUsageAuthority: authorization)
            try await store.save(pending)
            try await send(pending)
            try await catchUp()
            return digest
        }
    }

    private static func usageDecisionPlan(_ operation: UsageDecisionOperation, current: Context,
                                          state: UsageDecisionState, now: Int64) throws -> UsageDecisionPlan {
        let subject = operation.subject
        let selected = state.resolved.subjects.selected[subject]
        let authority = state.controls.authority
        let retry: SyncJSON?
        if case .withdraw = operation, let wire = state.localWithdrawals[subject], let selected,
           wire["previous"] == .string(selected.digest),
           UsageSummaryInput.subjectRevision(wire, owner: current.device)?.digest == state.input.observedWithdrawals[subject] {
            retry = wire
        } else {
            retry = nil
        }
        if case let .restore(_, withdrawal) = operation {
            try syncRequire(selected?.digest == withdrawal && selected?.sharing == false, "usage_decision_withdrawal")
        }
        try syncRequire(!authority.restartConflict &&
            (!state.resolved.subjects.paused.contains(subject) || retry != nil), "usage_decision_paused")
        let payload: SyncJSON
        var relevantWriters = Set<String>()
        if let retry {
            payload = retry
        } else {
            switch operation {
            case let .legacyRoot(workspace, producer, name, timeZone):
                try syncRequire(selected == nil, "usage_decision_subject_exists")
                payload = subjectRevisionWire(subject: subject, parent: nil, name: name, timeZone: timeZone,
                    legacy: .object(["workspace": .string(workspace.uuidString.lowercased()), "producer": .string(producer.uuidString.lowercased())]),
                    importer: current.device, sharing: true, now: now)
            case let .writerRoot(writer):
                try syncRequire(authority.current?.publisher == current.device, "usage_decision_not_projector")
                guard selected == nil, let evidence = state.input.devices.first(where: { $0.id == writer && $0.kind == .writer }),
                      evidence.deviceHeadVerified, let name = evidence.name, let zone = evidence.timeZone else {
                    throw SyncProtocolError("usage_decision_writer")
                }
                relevantWriters.insert(writer)
                payload = subjectRevisionWire(subject: subject, parent: nil, name: name, timeZone: zone,
                                              legacy: .null, importer: nil, sharing: true, now: now)
            case .rename, .withdraw, .restore:
                guard let selected else { throw SyncProtocolError("usage_decision_subject") }
                var name = selected.name
                var sharing = selected.sharing
                switch operation {
                case let .rename(_, proposed):
                    try syncRequire(proposed != name && (selected.origin == "writer" || selected.importer == current.device),
                                    "usage_decision_rename")
                    name = proposed
                case .withdraw:
                    try syncRequire(selected.origin == "legacy" && sharing, "usage_decision_withdrawal")
                    sharing = false
                case let .restore(_, withdrawal):
                    try syncRequire(selected.importer == current.device && !sharing && selected.digest == withdrawal &&
                        (state.input.observedWithdrawals[subject] ?? withdrawal) == withdrawal, "usage_decision_withdrawal")
                    sharing = true
                default: break
                }
                var legacy = SyncJSON.null
                if let workspace = selected.legacyWorkspace, let producer = selected.legacyProducer {
                    legacy = .object(["workspace": .string(workspace), "producer": .string(producer)])
                }
                payload = subjectRevisionWire(subject: subject, parent: selected, name: name, timeZone: selected.timeZone,
                                              legacy: legacy, importer: selected.importer, sharing: sharing, now: now)
            case .bind, .reject, .resolve:
                guard let claim = authority.current, claim.publisher == current.device else {
                    throw SyncProtocolError("usage_decision_not_projector")
                }
                guard let selected, selected.sharing, let via = selected.legacyProducer else {
                    throw SyncProtocolError("usage_decision_subject")
                }
                let handoff = try handoffWire(operation, subject: subject, via: via, claim: claim.digest, state: state, now: now)
                relevantWriters.insert(handoff["writer"]!.text!)
                payload = handoff
            }
        }
        if let via = selected?.legacyProducer {
            for record in state.input.handoffs where record.via == via && state.resolved.vias[via]?.tips.contains(record.digest) == true {
                relevantWriters.insert(record.writer)
            }
        }
        try syncRequire(UsageSummaryInput.subjectRevision(payload, owner: current.device) != nil ||
                        UsageSummaryInput.handoff(payload, owner: current.device) != nil, "usage_decision_payload")
        let via = selected?.legacyProducer.flatMap { state.resolved.vias[$0] }
        let tips = via?.tips ?? []
        let devices: [SyncJSONKey: SyncJSON] = Dictionary(uniqueKeysWithValues: relevantWriters.sorted().map {
            (SyncJSONKey($0), state.mark.visibleDevice[$0].map { .string($0.base64EncodedString()) } ?? .null)
        })
        let confirmation: SyncJSON = .object([
            "workspace": .string(current.workspace), "operator": .string(current.device),
            "claim": authority.current.map { .string($0.digest) } ?? .null,
            "revision": selected.map { .string($0.digest) } ?? .null,
            "tips": .array(tips.sorted().map(SyncJSON.string)),
            "applied": .array((via?.applied ?? []).sorted().map(SyncJSON.string)),
            "operation": .string(operation.name), "devices": .object(devices), "operation_payload": payload
        ])
        return .init(operation: operation, payload: payload, confirmation: confirmation, now: now)
    }

    private static func subjectRevisionWire(subject: String, parent: UsageSummaryInput.SubjectRevision?, name: String,
                                            timeZone: String, legacy: SyncJSON, importer: String?, sharing: Bool,
                                            now: Int64) -> SyncJSON {
        let revision = (parent?.revision ?? 0) + 1
        var writer = SyncJSON.null
        if importer == nil { writer = .string(subject) }
        return .object([
            "schema": .int(1), "kind": .string("usage_summary_subject"), "id": .string("subject/\(subject)/\(revision)"),
            "subject": .string(subject), "revision": .int(revision), "previous": parent.map { .string($0.digest) } ?? .null,
            "origin": .string(importer == nil ? "writer" : "legacy"), "legacy": legacy,
            "importer": importer.map(SyncJSON.string) ?? .null, "writer": writer, "name": .string(name),
            "time_zone": .string(timeZone), "sharing": .bool(sharing), "created_at": .int(now)
        ])
    }

    private static func handoffWire(_ operation: UsageDecisionOperation, subject: String, via: String, claim: String,
                                    state: UsageDecisionState, now: Int64) throws -> SyncJSON {
        let current = state.resolved.vias[via]
        var writer: String
        var binding = "bind"
        var marker: SyncJSON = .null
        var decision: Int64 = 1
        var tips: [String] = []
        switch operation {
        case let .bind(_, id): writer = id
        case let .reject(_, id): writer = id; binding = "reject"
        case let .resolve(_, keep):
            tips = current?.tips.sorted() ?? []
            let valid = SyncUsageSummary.validHandoffs(state.input)
            guard current?.conflict == true, (2...16).contains(tips.count), tips.contains(keep),
                  let chosen = valid[keep] else { throw SyncProtocolError("usage_decision_resolution") }
            writer = chosen.writer
            binding = chosen.binding
            decision = (tips.compactMap { valid[$0]?.decision }.max() ?? 0) + 1
            let time = Date(timeIntervalSince1970: Double(chosen.hour))
            let formatter = ISO8601DateFormatter()
            marker = .object(["hour": .string(formatter.string(from: time)), "head": .int(chosen.markerHead),
                              "hash": .string(chosen.markerHash)])
        default: throw SyncProtocolError("usage_decision_payload")
        }
        if decision == 1 {
            let existing = (current?.tips ?? []).contains { digest in
                state.input.handoffs.contains { $0.digest == digest && $0.writer == writer }
            }
            guard !existing, state.input.devices.contains(where: { $0.id == writer && $0.kind == .writer && !$0.revoked }),
                  let observed = state.markers[writer], observed["via"] == .string(via),
                  state.resolved.writers[writer]?.link != "needs_recovery",
                  state.resolved.writers[writer]?.link != "bound" else {
                throw SyncProtocolError("usage_decision_marker")
            }
            marker = observed
        }
        guard let hour = marker["hour"], let head = marker["head"], let hash = marker["hash"] else {
            throw SyncProtocolError("usage_decision_marker")
        }
        return .object([
            "schema": .int(1), "kind": .string("usage_summary_handoff"), "id": .string("handoff/\(via)/\(writer)/\(decision)"),
            "authority_claim": .string(claim), "via": .string(via), "subject": .string(subject), "writer": .string(writer),
            "binding": .string(binding), "hour": hour, "start": hour, "sequence": .int(1), "previous_writer": .null,
            "decision": .int(decision), "resolves": .array(tips.map(SyncJSON.string)),
            "marker_head": head, "marker_hash": hash, "recorded_at": .int(now)
        ])
    }
}
#endif
