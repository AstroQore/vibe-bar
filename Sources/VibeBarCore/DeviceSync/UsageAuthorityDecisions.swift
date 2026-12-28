import Foundation

struct UsageDecisionState: Sendable {
    let mark: SyncStore.UsageSummaryReadMark
    let controls: SyncViewer.UsageSummaryControls
    let input: UsageSummaryInput
    let resolved: SyncUsageSummary.ResolvedInput
    let accepted: String?
    let markers: [String: SyncJSON]
}

extension DeviceSyncEngine {
    /// Shared authority, subject and consent read used by both the projector
    /// and the legacy forwarder. Only visible verified heads are eligible.
    func usageDecisionState(_ current: Context, now: Int64, allowMissingAccepted: Bool = false) async throws -> UsageDecisionState {
        let store = self.store
        let mark = try await store.usageSummaryReadMark(includeDevice: true)
        let previous = try await store.acceptedUsageSummary(workspace: current.workspace)
        let recovery = try await store.usageAdoptionRecoveryRequired(workspace: current.workspace, result: previous)
        try syncRequire(!recovery || allowMissingAccepted, "usage_summary_recovery_required")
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
        let priorStates: [UsageSummaryState]
        if recovery {
            priorStates = try await store.usageAdoptionPins(workspace: current.workspace).map(\.state)
        } else {
            priorStates = try previous?.states.map { try SyncUsageSummary.state($0) } ?? []
        }
        var input = UsageSummaryInput(now: now, pricing: .init(revision: "", digest: ""), devices: devices,
            subjects: controls.revisions, handoffs: controls.handoffs, validClaims: controls.authority.validClaims,
            reference: .init(states: priorStates),
            unavailableSummaryOwners: controls.unavailableSummaryOwners)
        input.consents = controls.consents
        input.bindingReceipts = controls.bindingReceipts
        guard let evidenced = try await store.resolveUsageConsent(input, workspace: current.workspace, mark: mark, includeDevice: true),
              try await store.acceptedUsageSummary(workspace: current.workspace)?.manifest.digest == previous?.manifest.digest else {
            throw SyncProtocolError("usage_decision_changed")
        }
        return .init(mark: mark, controls: controls, input: evidenced, resolved: SyncUsageSummary.resolve(evidenced),
                     accepted: previous?.manifest.digest, markers: markers)
    }
}

enum UsageDecisionOperation: Sendable {
    case legacyRoot(workspace: UUID, producer: UUID, name: String, timeZone: String)
    case writerRoot(writer: String)
    case rename(subject: String, name: String)
    case withdraw(subject: String)
    case restore(subject: String, withdrawal: String)
    case bind(subject: String, writer: String)
    case reject(subject: String, writer: String)
    case resolve(subject: String, keep: String)
    case reconfirm(subject: String)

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
        case .reconfirm: return "reconfirm"
        }
    }

    var isWithdrawal: Bool {
        if case .withdraw = self { return true }
        return false
    }

    var subject: String {
        switch self {
        case let .legacyRoot(workspace, producer, _, _):
            return UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(), producer: producer.uuidString.lowercased())
        case let .writerRoot(writer): return writer
        case let .rename(subject, _), let .withdraw(subject), let .restore(subject, _),
             let .bind(subject, _), let .reject(subject, _), let .resolve(subject, _), let .reconfirm(subject): return subject
        }
    }
}

struct UsageDecisionPlan: Sendable {
    let operation: UsageDecisionOperation
    let payload: SyncJSON
    let confirmation: SyncJSON
    fileprivate let now: Int64
    fileprivate let operationID: String
}

extension DeviceSyncEngine {
    private func usageDecisionMember(writing: Bool, allowPaused: Bool = false) async throws -> Context {
        let current: Context
        if allowPaused && !writing {
            // A relay-imposed wait must not prevent recording local consent.
            guard let restored = try await restore(), restored.configuration.phase == .member,
                  restored.pin?.latest?.devices[restored.device]?.active == true else {
                throw SyncProtocolError("not_configured")
            }
            current = restored
        } else {
            current = try await member(writing: writing)
        }
        try syncRequire(allowPaused || (legacyUsageEnabled && !usageAuthorityReadsPaused), "usage_decision_disabled")
        try syncRequire(current.pin?.latest?.devices[current.device]?.kind == .full, "usage_decision_requires_full")
        return current
    }

    func usageDecisions(now: Int64) async throws -> SyncUsageSummary.ResolvedInput {
        let current = try await usageDecisionMember(writing: false)
        return try await usageDecisionState(current, now: now).resolved
    }

    func prepareUsageDecision(_ operation: UsageDecisionOperation, now: Int64) async throws -> UsageDecisionPlan {
        try await exclusive(reportFailures: false) {
            _ = try await usageDecisionMember(writing: !operation.isWithdrawal, allowPaused: operation.isWithdrawal)
            if !operation.isWithdrawal { try await catchUp() }
            let current = try await usageDecisionMember(writing: !operation.isWithdrawal, allowPaused: operation.isWithdrawal)
            let state = try await usageDecisionState(current, now: now, allowMissingAccepted: operation.isWithdrawal)
            return try Self.usageDecisionPlan(operation, current: current, state: state, now: now, operationID: UUID().uuidString.lowercased())
        }
    }

    func withdrawHistory(workspace: UUID, producer: UUID, now: Int64) async -> SharedUsageResult {
        let subject = UsageSummaryInput.subjectID(workspace: workspace.uuidString.lowercased(),
                                                  producer: producer.uuidString.lowercased())
        let outcome: SharedUsageResult = await Self.$usageWithdrawalNetwork.withValue(true) {
            do {
                let plan = try await prepareUsageDecision(.withdraw(subject: subject), now: now)
                _ = try await commitUsageDecision(plan)
                return .completed
            } catch {
                if let current = context,
                   let intents = try? await store.localUsageGrantIntents(workspace: current.workspace, device: current.device),
                   intents.contains(where: { $0["subject"]?.text == subject }) { return .catchingUp }
                if (error as? SyncProtocolError)?.code == "usage_decision_withdrawal",
                   let current = context,
                   let state = try? await usageDecisionState(current, now: now, allowMissingAccepted: true),
                   state.resolved.subjects.selected[subject]?.sharing != true { return .completed }
                return .failed((error as? SyncProtocolError)?.code ?? "usage_sync_failed")
            }
        }
        await closePausedUsageWithdrawal()
        return outcome
    }

    package func drainUsageWithdrawals() async throws {
        do { try await drainRecordedWithdrawals() }
        catch {
            await closePausedUsageWithdrawal()
            throw error
        }
        await closePausedUsageWithdrawal()
    }

    private func drainRecordedWithdrawals() async throws {
        guard await hasStoredState(), let configuration = try await store.metadata("configuration"),
              let workspace = configuration["workspace"]?.text, let device = configuration["device"]?.text,
              try await !store.localUsageGrantIntents(workspace: workspace, device: device).isEmpty else { return }
        try await Self.$usageWithdrawalNetwork.withValue(true) {
            try await resumeUsageWithdrawals(now: timing.wallSeconds())
        }
    }

    func resumeUsageWithdrawals(now: Int64) async throws {
        let current = try await exclusive(reportFailures: false) {
            _ = try await usageDecisionMember(writing: true, allowPaused: true)
            try await catchUp()
            try await flush(SyncCollection.usageSummary)
            return try await usageDecisionMember(writing: true, allowPaused: true)
        }
        let intents = try await store.localUsageGrantIntents(workspace: current.workspace, device: current.device)
        for intent in intents {
            guard let subject = intent["subject"]?.text, let grant = intent["grant"]?.text,
                  let operation = intent["operation"]?.text else { continue }
            let state = try await usageDecisionState(current, now: now, allowMissingAccepted: true)
            guard state.resolved.subjects.grants[subject]?.generation == grant,
                  state.resolved.subjects.grants[subject]?.verifiedWithdrawals.isEmpty == true else { continue }
            let plan = try Self.usageDecisionPlan(.withdraw(subject: subject), current: current, state: state,
                                                  now: now, operationID: operation)
            _ = try await commitUsageDecision(plan)
        }
    }

    @discardableResult
    func commitUsageDecision(_ plan: UsageDecisionPlan, beforeSigning: () async throws -> Void = {}) async throws -> String {
        if case .withdraw = plan.operation {
            guard let workspace = plan.confirmation["workspace"]?.text, let device = plan.confirmation["operator"]?.text else {
                throw SyncProtocolError("usage_decision_changed")
            }
            try await store.latchLocalUsageWithdrawal(workspace: workspace, device: device, wire: plan.payload,
                                                       operation: plan.operationID)
        }
        return try await exclusive(reportFailures: false) {
            _ = try await usageDecisionMember(writing: true, allowPaused: plan.operation.isWithdrawal)
            try await catchUp()
            try await flush(SyncCollection.usageSummary)
            let current = try await usageDecisionMember(writing: true, allowPaused: plan.operation.isWithdrawal)
            let state = try await usageDecisionState(current, now: plan.now, allowMissingAccepted: plan.operation.isWithdrawal)
            let fresh: UsageDecisionPlan
            do { fresh = try Self.usageDecisionPlan(plan.operation, current: current, state: state, now: plan.now, operationID: plan.operationID) }
            catch { throw SyncProtocolError("usage_decision_changed") }
            try syncRequire(fresh.confirmation == plan.confirmation, "usage_decision_changed")
            let payload = fresh.payload
            let mutation = SyncMutation(identifier: try payload["id"]!.nonempty(), payload: payload)
            let digest: String
            if let revision = UsageSummaryInput.subjectRevision(payload, owner: current.device) {
                digest = revision.digest
            } else if let consent = try? SyncUsageSummary.Consent(payload, owner: current.device) {
                digest = consent.digest
            } else if (try? SyncUsageSummary.BindingReceipt(payload, owner: current.device)) != nil {
                digest = try SyncUsageSummary.digest(SyncUsageSummary.Kind.binding.label, payload)
            } else if let handoff = UsageSummaryInput.handoff(payload, owner: current.device) {
                digest = handoff.digest
            } else {
                throw SyncProtocolError("usage_decision_payload")
            }
            let authorization = UsageAuthorityAuthorization.decision(payload, sign: { isolatedStore, sign in
                let mark = try isolatedStore.usageSummaryReadMark(includeDevice: true)
                let accepted = try isolatedStore.acceptedUsageSummary(workspace: current.workspace)?.manifest.digest
                let closed = try isolatedStore.closedUsageGrants(workspace: current.workspace)
                try syncRequire(mark == state.mark && accepted == state.accepted &&
                    closed == state.input.closedGrants, "usage_decision_changed")
                return try sign()
            })
            try await beforeSigning()
            _ = try await usageDecisionMember(writing: true, allowPaused: plan.operation.isWithdrawal)
            let pending = try await makeCommit(SyncCollection.usageSummary,
                work: Self.plaintext([mutation], reset: false, complete: true).setting("operation_id", .string(plan.operationID)),
                authorizeUsageAuthority: authorization)
            try await store.save(pending)
            try await send(pending)
            try await catchUp()
            return digest
        }
    }

    private static func usageDecisionPlan(_ operation: UsageDecisionOperation, current: Context,
                                          state: UsageDecisionState, now: Int64, operationID: String) throws -> UsageDecisionPlan {
        let subject = operation.subject
        let selected = state.resolved.subjects.selected[subject]
        let authority = state.controls.authority
        let grant = state.resolved.subjects.grants[subject]
        if case .withdraw = operation {} else {
            try syncRequire(!authority.restartConflict, "usage_decision_paused")
        }
        let payload: SyncJSON
        var relevantWriters = Set<String>()
            switch operation {
            case let .legacyRoot(workspace, producer, name, timeZone):
                try syncRequire(selected == nil, "usage_decision_subject_exists")
                payload = subjectRevisionWire(subject: subject, parent: nil, name: name, timeZone: timeZone,
                    legacy: .object(["workspace": .string(workspace.uuidString.lowercased()), "producer": .string(producer.uuidString.lowercased())]),
                    importer: current.device, now: now, operationID: operationID)
            case let .writerRoot(writer):
                try syncRequire(authority.current?.publisher == current.device, "usage_decision_not_projector")
                guard selected == nil, let evidence = state.input.devices.first(where: { $0.id == writer && $0.kind == .writer }),
                      evidence.deviceHeadVerified, let name = evidence.name, let zone = evidence.timeZone else {
                    throw SyncProtocolError("usage_decision_writer")
                }
                relevantWriters.insert(writer)
                payload = subjectRevisionWire(subject: subject, parent: nil, name: name, timeZone: zone,
                                              legacy: .null, importer: nil, now: now, operationID: operationID)
                    .setting("authority_claim", authority.current.map { .string($0.digest) })
            case let .rename(_, name):
                guard let selected, !state.resolved.subjects.paused.contains(subject),
                      selected.origin == "writer" || grant?.status == .open else { throw SyncProtocolError("usage_decision_paused") }
                try syncRequire(name != selected.name && (selected.origin == "writer" || selected.importer == current.device),
                                "usage_decision_rename")
                var legacy = SyncJSON.null
                if let workspace = selected.legacyWorkspace, let producer = selected.legacyProducer {
                    legacy = .object(["workspace": .string(workspace), "producer": .string(producer)])
                }
                payload = subjectRevisionWire(subject: subject, parent: selected, name: name, timeZone: selected.timeZone,
                    legacy: legacy, importer: selected.importer, now: now, operationID: operationID)
                    .setting("grant", grant.map { .string($0.generation) })
            case .withdraw:
                guard let grant, grant.verifiedWithdrawals.isEmpty else { throw SyncProtocolError("usage_decision_withdrawal") }
                payload = Self.consentWire(subject: subject, grant: grant, action: "withdraw", withdrawal: nil)
            case let .restore(_, withdrawal):
                guard let grant, selected?.importer == current.device,
                      grant.verifiedWithdrawals.contains(withdrawal) else { throw SyncProtocolError("usage_decision_withdrawal") }
                payload = Self.consentWire(subject: subject, grant: grant, action: "restore", withdrawal: withdrawal)
            case .reconfirm:
                guard authority.current?.publisher == current.device, let claim = authority.current?.digest,
                      let evidence = state.input.reference.states.first(where: { $0.subject == subject })?
                        .bindings.first(where: { $0.binding == "bind" }),
                      let depth = evidence.decisionDepth, let refs = evidence.superseded,
                      state.resolved.vias[evidence.via]?.awaitingEvidence == true else {
                    throw SyncProtocolError("usage_decision_binding_recovery")
                }
                relevantWriters.insert(evidence.writer)
                payload = evidence.payload.setting("schema", .int(1)).setting("kind", .string("usage_summary_binding"))
                    .setting("id", .string("binding/\(subject)/\(evidence.decisionDigest)")).setting("attested_claim", .string(claim))
                    .setting("decision", .int(depth)).setting("resolves", .array(refs.map(SyncJSON.string)))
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
        if let via = selected?.legacyProducer {
            for record in state.input.handoffs where record.via == via && state.resolved.vias[via]?.tips.contains(record.digest) == true {
                relevantWriters.insert(record.writer)
            }
        }
        if case .bind = operation, let via = selected?.legacyProducer {
            let identities = Set(state.resolved.subjects.selected.values.filter { $0.legacyProducer == via }.map(\.subject))
            try syncRequire(identities == [subject], "usage_decision_producer_conflict")
        }
        try syncRequire(UsageSummaryInput.subjectRevision(payload, owner: current.device) != nil ||
                        (try? SyncUsageSummary.BindingReceipt(payload, owner: current.device)) != nil ||
                        UsageSummaryInput.handoff(payload, owner: current.device) != nil ||
                        (try? SyncUsageSummary.Consent(payload, owner: current.device)) != nil, "usage_decision_payload")
        let via = selected?.legacyProducer.flatMap { state.resolved.vias[$0] }
        let tips = via?.tips ?? []
        let devices: [SyncJSONKey: SyncJSON] = Dictionary(uniqueKeysWithValues: relevantWriters.sorted().map {
            (SyncJSONKey($0), state.markers[$0]?.setting("head", nil).setting("hash", nil) ?? .null)
        })
        var shown = payload
        switch operation {
        case .bind, .reject: shown = shown.setting("marker_head", nil).setting("marker_hash", nil)
        default: break
        }
        var confirmation: SyncJSON = .object([
            "workspace": .string(current.workspace), "operator": .string(current.device),
            "claim": authority.current.map { .string($0.digest) } ?? .null,
            "revision": selected.map { .string($0.digest) } ?? .null,
            "tips": .array(tips.sorted().map(SyncJSON.string)),
            "applied": .array((via?.applied ?? []).sorted().map(SyncJSON.string)),
            "operation": .string(operation.name), "devices": .object(devices), "operation_payload": shown
        ])
        if case .withdraw = operation {
            confirmation = .object(["workspace": .string(current.workspace), "operator": .string(current.device),
                                    "operation_payload": payload])
        }
        return .init(operation: operation, payload: payload, confirmation: confirmation, now: now, operationID: operationID)
    }

    private static func subjectRevisionWire(subject: String, parent: UsageSummaryInput.SubjectRevision?, name: String,
                                            timeZone: String, legacy: SyncJSON, importer: String?,
                                            now: Int64, operationID: String) -> SyncJSON {
        let revision = (parent?.revision ?? 0) + 1
        var writer = SyncJSON.null
        if importer == nil { writer = .string(subject) }
        return .object([
            "schema": .int(1), "kind": .string("usage_summary_subject"), "id": .string("subject/\(subject)/\(revision)/\(operationID)"),
            "subject": .string(subject), "revision": .int(revision), "previous": parent.map { .string($0.digest) } ?? .null,
            "origin": .string(importer == nil ? "writer" : "legacy"), "legacy": legacy,
            "importer": importer.map(SyncJSON.string) ?? .null, "writer": writer, "name": .string(name),
            "time_zone": .string(timeZone), "created_at": .int(now)
        ])
    }

    private static func consentWire(subject: String, grant: SyncUsageSummary.Grant, action: String,
                                    withdrawal: String?) -> SyncJSON {
        SyncJSON.object(["schema": .int(1), "kind": .string("usage_summary_consent"),
            "id": .string("\(action)/\(subject)/\(grant.generation)"), "subject": .string(subject),
            "root": .string(grant.root), "action": .string(action), "grant": .string(grant.generation)])
            .setting("withdrawal", withdrawal.map(SyncJSON.string))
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
            let rawDecisions = Set(state.input.handoffs.map(\.digest))
            tips = try tips.map { digest in
                if rawDecisions.contains(digest) { return digest }
                guard let receipt = state.input.bindingReceipts.filter({
                    $0.evidence.decisionDigest == digest &&
                    state.input.validClaims[$0.owner]?.contains($0.attestedClaim) == true
                }).sorted(by: { $0.digest < $1.digest }).first else { throw SyncProtocolError("usage_decision_resolution") }
                return receipt.digest
            }
            let time = Date(timeIntervalSince1970: Double(chosen.hour))
            let formatter = ISO8601DateFormatter()
            marker = .object(["hour": .string(formatter.string(from: time))])
            if chosen.markerHead > 0 {
                marker = marker.setting("head", .int(chosen.markerHead))
            }
            if !chosen.markerHash.isEmpty {
                marker = marker.setting("hash", .string(chosen.markerHash))
            }
        default: throw SyncProtocolError("usage_decision_payload")
        }
        if decision == 1 {
            try syncRequire(state.resolved.writers[writer]?.link != "confirm_again", "usage_decision_reconfirm_required")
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
        guard let hour = marker["hour"] else {
            throw SyncProtocolError("usage_decision_marker")
        }
        return .object([
            "schema": .int(1), "kind": .string("usage_summary_handoff"), "id": .string("handoff/\(via)/\(writer)/\(decision)"),
            "authority_claim": .string(claim), "via": .string(via), "subject": .string(subject), "writer": .string(writer),
            "binding": .string(binding), "hour": hour, "start": hour, "sequence": .int(1), "previous_writer": .null,
            "decision": .int(decision), "resolves": .array(tips.map(SyncJSON.string)),
            "recorded_at": .int(now)
        ]).setting("marker_head", marker["head"]).setting("marker_hash", marker["hash"])
    }
}
