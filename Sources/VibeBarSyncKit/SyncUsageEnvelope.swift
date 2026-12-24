import Foundation

extension SyncStore {
    package enum UsageOperationKind: String, Sendable, CaseIterable {
        case claim
        case subjectDecision = "subject_decision"
        case handoffDecision = "handoff_decision"
        case withdrawal
        case projectionBatch = "projection_batch"
        case projectionManifest = "projection_manifest"
    }

    package enum UsageSettlementError: Error, Equatable, Sendable {
        /// The result is unknown and the old confirmation is no longer
        /// eligible. Check again after synchronization or enter recovery.
        case retryInvalidated

        package var nextAction: String { "wait_for_relay_or_recover" }
    }

    package func updatePending(_ pending: Pending, plaintext: Data) throws {
        try db().run("UPDATE outbox SET plaintext=? WHERE collection=? AND body=?",
                     [.bytes(plaintext), .text(pending.collection), .bytes(pending.body)])
    }

    package func markUsageTransportAttempt(_ envelope: Pending, publicationMark: UsageSummaryReadMark? = nil) throws -> Bool {
        let db = try db()
        return try db.transaction {
            guard let stored = try pending(envelope.collection).first, stored.body == envelope.body else {
                #if DEBUG
                if try SyncJSON.parse(envelope.plaintext)["publication_plan"] == .bool(true) {
                    throw SyncProtocolError("usage_authority_outcome_pending")
                }
                #endif
                return false
            }
            let work = try SyncJSON.parse(stored.plaintext)
            #if DEBUG
            if work["publication_plan"] == .bool(true) {
                let head = try SyncHead(SyncJSON.parse(envelope.body)["head"] ?? .null)
                guard let publicationMark, try usageSummaryReadMark() == publicationMark else {
                    throw SyncProtocolError("usage_projector_evidence_changed")
                }
                guard let link = try PublicationEnvelope(work, scope: head.scope),
                      work["retry_invalidated"] != .bool(true) else {
                    throw UsageSettlementError.retryInvalidated
                }
                try requireUsagePublicationSendEvidence(usagePublicationSendHeader(link))
            }
            #endif
            if work["transport_attempted"] == .bool(true) { return true }
            try updatePending(stored, plaintext: work.setting("transport_attempted", .bool(true)).encoded())
            return false
        }
    }

    package enum UsageEnvelopeOutcome: Equatable, Sendable {
        case committed, definitelyRefused, displaced, unknown, waitingEvidence

        package static func reconcile(expected: SyncCheckpoint, verified: SyncCheckpoint?,
                                      successorPrevious: String?, last: SyncCheckpoint?, incomplete: Bool,
                                      refused: Bool = false) -> Self {
            if verified == expected || last == expected ||
                (verified?.number == expected.number + 1 && successorPrevious == expected.hash) { return .committed }
            if verified?.number == expected.number || last?.number == expected.number { return .displaced }
            if refused { return .definitelyRefused }
            return incomplete ? .waitingEvidence : .unknown
        }

        package func mayRetry(operation: UsageOperationKind, evidenceValid: Bool) -> Bool {
            guard self == .unknown, evidenceValid else { return false }
            switch operation {
            case .claim, .subjectDecision, .handoffDecision, .withdrawal, .projectionBatch, .projectionManifest: return true
            }
        }
    }

    /// D supplies this identity with each of its journaled envelopes. The
    /// transport can settle the envelope without advancing the journal.
    package struct UsageProjectionEnvelope: Sendable {
        package let planID: String
        package let claimDigest: String
        package let targetManifestDigest: String
        package let batchIndex: Int64
        package let consentGenerations: [String: String]
        package let inputEvidence: SyncJSON

        package init(planID: String, claimDigest: String, targetManifestDigest: String, batchIndex: Int64,
                     consentGenerations: [String: String], inputEvidence: SyncJSON) {
            self.planID = planID
            self.claimDigest = claimDigest
            self.targetManifestDigest = targetManifestDigest
            self.batchIndex = batchIndex
            self.consentGenerations = consentGenerations
            self.inputEvidence = inputEvidence
        }

        var wire: SyncJSON {
            .object(["plan_id": .string(planID), "claim_digest": .string(claimDigest),
                "target_manifest_digest": .string(targetManifestDigest), "batch_index": .int(batchIndex),
                "consent_generations": .object(Dictionary(uniqueKeysWithValues: consentGenerations.map {
                    (SyncJSONKey($0.key), .string($0.value))
                })), "input_evidence": inputEvidence])
        }
    }

    struct PublicationEnvelope {
        let key: UsagePublicationKey
        let projection: UsageProjectionEnvelope
        let operation: UsagePublicationOperation

        init?(_ work: SyncJSON, scope: SyncScope) throws {
            guard work["publication_plan"] == .bool(true) else { return nil }
            guard scope.collection == SyncCollection.usageSummary, let value = work["projection"],
                  let id = value["plan_id"]?.text, let uuid = UUID(uuidString: id),
                  let claim = value["claim_digest"]?.text, UsageSummaryInput.isDigest(claim),
                  let digest = value["target_manifest_digest"]?.text, UsageSummaryInput.isDigest(digest),
                  let index = value["batch_index"]?.number, index >= 0,
                  let grants = value["consent_generations"]?.dictionary,
                  grants.allSatisfy({ UsageSummaryInput.isSubjectID($0.key.text) && $0.value.text != nil }),
                  let inputs = value["input_evidence"] else { throw UsagePublicationRecovery.damagedJournal }
            switch work["operation_kind"]?.text {
            case UsageOperationKind.projectionBatch.rawValue: operation = .records
            case UsageOperationKind.projectionManifest.rawValue: operation = .manifest
            default: throw UsagePublicationRecovery.damagedJournal
            }
            key = .init(run: .init(workspace: scope.workspace, device: scope.owner, claimDigest: claim), planID: uuid)
            projection = .init(planID: id, claimDigest: claim, targetManifestDigest: digest, batchIndex: index,
                               consentGenerations: Dictionary(uniqueKeysWithValues: grants.compactMap { grant in
                                   grant.value.text.map { (grant.key.text, $0) }
                               }), inputEvidence: inputs)
        }
    }

    package func summaryRetryWitness(workspace: String, owner: String) throws -> String {
        struct Witness: Encodable {
            let workspace: String
            let owner: String
            let roster: Data?
            let summary: [String: Data]
            let visible: [String: Data]
            let summaryStates: [String: String]
            let deviceEvidence: [String: Data]
            let adopted: String?
            let closed: [String]
        }
        let mark = try usageSummaryReadMark(includeDevice: true)
        var devices: [String: Data] = [:]
        for subject in mark.visibleDevice.keys where mark.visibleDevice[subject] == mark.device[subject] {
            guard let payload = try visible(owner: subject, collection: SyncCollection.device, limit: 1).first else { continue }
            let marker = payload["replaces"]
            let evidence: SyncJSON = .object(["name": payload["name"] ?? .null, "time_zone": payload["time_zone"] ?? .null,
                "via": marker?["via"] ?? .null, "hour": marker?["hour"] ?? .null])
            devices[subject] = try evidence.encoded()
        }
        let state = try Witness(workspace: workspace, owner: owner, roster: mark.roster,
            summary: mark.summary, visible: mark.visibleSummary, summaryStates: mark.summaryStates, deviceEvidence: devices,
            adopted: acceptedUsageSummary(workspace: workspace)?.manifest.digest,
            closed: closedUsageGrants(workspace: workspace).sorted())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try SyncCrypto.b64(SyncCrypto.sha(encoder.encode(state)))
    }
}
