import Foundation

package enum UsagePublicationPhase: String, Codable, CaseIterable, Sendable {
    case planned, writingRecords, manifestPending, verifying, adopted, retired
}

package enum UsagePublicationEligibility: String, CaseIterable, Sendable {
    case eligible, waitingEvidence, suspended, invalidated, authorityLost, recoveryRequired
}

package enum UsagePublicationOperation: String, Codable, CaseIterable, Sendable {
    case records, manifest
}

package enum UsagePublicationOwner: String, CaseIterable, Sendable {
    case currentPlan, retiredPlan, control, unknown
}

package struct UsagePublicationStorageStop: Codable, Equatable, Sendable {
    package let plan: UsagePublicationKey
    package let batchIndex: Int
    package let operation: UsagePublicationOperation
    package let refusedHead: Int64
    package let reason: String

    package init(plan: UsagePublicationKey, batchIndex: Int, operation: UsagePublicationOperation,
                 refusedHead: Int64, reason: String) {
        self.plan = plan
        self.batchIndex = batchIndex
        self.operation = operation
        self.refusedHead = refusedHead
        self.reason = reason
    }
}

package enum UsagePublicationTransport: Equatable, Sendable {
    case clear
    case unresolved(UsagePublicationOwner, UsagePublicationOperation)
    case refusedForStorage(UsagePublicationStorageStop)

    /// Pending owns the stream before a stored stop is considered. A later
    /// control envelope can occupy the stream while the stop remains durable.
    package static func derive(pending: (owner: UsagePublicationOwner, operation: UsagePublicationOperation)?,
                               stop: UsagePublicationStorageStop?) -> Self {
        if let pending { return .unresolved(pending.owner, pending.operation) }
        if let stop { return .refusedForStorage(stop) }
        return .clear
    }
}

package enum UsagePublicationAction: Equatable, Sendable {
    case idle, createPlan, prepareRecords, writeRecords, verifyTargetAndWriteManifest, verifyAdoption
    case reclaimAdopted, reconcileRetired, retire, retireRetainingStorageStop, retireAndSettle
    case settleAndMayRetry, settlePassively, deferToOwnerMayRetry, holdPending
    case waitForEvidence, suspend, waitForStorageResume, recover, inconsistentPending, advanceConfirmed

    package static func select(phase: UsagePublicationPhase?, transport: UsagePublicationTransport,
                               eligibility: UsagePublicationEligibility, triggered: Bool, nextBatchConfirmed: Bool = false) -> Self {
        switch transport {
        case let .unresolved(owner, operation):
            if owner == .currentPlan {
                switch (phase, operation) {
                case (.writingRecords?, .records), (.manifestPending?, .manifest): break
                default: return .inconsistentPending
                }
            }
            if eligibility == .recoveryRequired || owner == .unknown { return .recover }
            if eligibility == .suspended { return .holdPending }
            if (eligibility == .authorityLost || eligibility == .invalidated),
               let phase, phase != .retired, phase != .adopted { return .retireAndSettle }
            if eligibility != .eligible || owner == .retiredPlan { return .settlePassively }
            return owner == .control ? .deferToOwnerMayRetry : .settleAndMayRetry
        case .refusedForStorage:
            switch eligibility {
            case .recoveryRequired: return .recover
            case .authorityLost, .invalidated:
                if let phase, phase != .retired, phase != .adopted { return .retireRetainingStorageStop }
                return .waitForStorageResume
            case .eligible, .waitingEvidence, .suspended: return .waitForStorageResume
            }
        case .clear: break
        }
        if eligibility == .recoveryRequired { return .recover }
        if phase == .retired { return .reconcileRetired }
        if phase == .adopted { return .reclaimAdopted }
        switch eligibility {
        case .authorityLost, .invalidated: return phase == nil ? .idle : .retire
        case .waitingEvidence: return .waitForEvidence
        case .suspended: return .suspend
        case .recoveryRequired: return .recover
        case .eligible: break
        }
        switch phase {
        case nil: return triggered ? .createPlan : .idle
        case .planned: return .prepareRecords
        case .writingRecords: return nextBatchConfirmed ? .advanceConfirmed : .writeRecords
        case .manifestPending: return nextBatchConfirmed ? .advanceConfirmed : .verifyTargetAndWriteManifest
        case .verifying: return .verifyAdoption
        case .adopted: return .reclaimAdopted
        case .retired: return .reconcileRetired
        }
    }
}

package enum UsagePublicationChange: CaseIterable, Sendable {
    case nativeUsage, remoteUsage, backfill, snapshotCorrection, heartbeat, name, finalization
    case reset, contributionChanged, authorityChanged, withdrawal, restoration, attribution, price
    case samePriceReload, adoption, unrelatedRoster, missingEvidence

    package enum Effect: Equatable, Sendable { case continuePlan, dirty, recheck, invalidate, retire, wait }

    package var effect: Effect {
        switch self {
        case .nativeUsage, .remoteUsage, .backfill, .snapshotCorrection, .name, .finalization: return .dirty
        case .heartbeat, .samePriceReload: return .continuePlan
        case .unrelatedRoster: return .recheck
        case .reset, .contributionChanged, .withdrawal, .restoration, .attribution, .price, .adoption: return .invalidate
        case .authorityChanged: return .retire
        case .missingEvidence: return .wait
        }
    }
}

package struct UsagePublicationKey: Codable, Hashable, Sendable {
    package let workspace: String
    package let device: String
    package let claimDigest: String
    package let planID: UUID

    package init(run: UsageProjectorRunKey, planID: UUID = UUID()) {
        workspace = run.workspace
        device = run.device
        claimDigest = run.claimDigest
        self.planID = planID
    }

    var runID: String { "\(workspace)/\(device)/\(claimDigest)" }
    var storageID: String { "\(runID)/\(planID.uuidString.lowercased())" }
}

package struct UsagePublicationEvidence: Codable, Equatable, Sendable {
    package let createdAt: Int64
    package let snapshotNow: Int64
    package let inputBases: [String: Int64]
    package let requiredFloorDigest: String
    package let referenceManifestDigest: String?
    package let configurationDigest: String
    package let consentGenerations: [String: String]
    package let handoffDigest: String
    package let pricingGeneration: UInt64?
    package let priceConfirmationReference: String?

    package init(createdAt: Int64, snapshotNow: Int64, inputBases: [String: Int64], requiredFloorDigest: String,
                 referenceManifestDigest: String?, configurationDigest: String,
                 consentGenerations: [String: String], handoffDigest: String, pricingGeneration: UInt64?,
                 priceConfirmationReference: String?) {
        self.createdAt = createdAt
        self.snapshotNow = snapshotNow
        self.inputBases = inputBases
        self.requiredFloorDigest = requiredFloorDigest
        self.referenceManifestDigest = referenceManifestDigest
        self.configurationDigest = configurationDigest
        self.consentGenerations = consentGenerations
        self.handoffDigest = handoffDigest
        self.pricingGeneration = pricingGeneration
        self.priceConfirmationReference = priceConfirmationReference
    }
}

package struct UsagePublicationRecord: Codable, Equatable, Sendable {
    package let id: String
    package let digest: String
    package let payload: Data

    package init(_ wire: SyncJSON) throws {
        guard let id = wire["id"]?.text, Self.isBusinessID(id),
              SyncUsageSummary.validate(wire, collection: SyncCollection.usageSummary) != nil,
              wire["kind"]?.text == (id.hasPrefix("day/") ? "usage_summary_day" : "usage_summary_state")
        else { throw UsagePublicationJournalError.invalidTarget }
        let bytes = try wire.encoded()
        guard bytes.count <= SyncCollection.usageDayPayloadLimit else { throw UsagePublicationJournalError.invalidTarget }
        self.id = id
        payload = bytes
        digest = UsagePublicationPlan.digest(bytes)
    }

    static func isBusinessID(_ id: String) -> Bool {
        (id.hasPrefix("day/") || id.hasPrefix("state/")) && id.utf8.count <= 512
    }
}

package struct UsagePublicationMirrorEntry: Codable, Equatable, Sendable {
    package let id: String
    package let digest: String?
    package let head: Int64

    package init(id: String, digest: String?, head: Int64) {
        self.id = id
        self.digest = digest
        self.head = head
    }
}

package struct UsagePublicationOwnerMirror: Codable, Equatable, Sendable {
    package let journalVersion: Int
    package let verifiedHead: Int64
    package let verifiedHash: String?
    package let records: [UsagePublicationMirrorEntry]

    package init(verifiedHead: Int64, verifiedHash: String?, records: [UsagePublicationMirrorEntry]) {
        journalVersion = UsagePublicationPlan.version
        self.verifiedHead = verifiedHead
        self.verifiedHash = verifiedHash
        self.records = records
    }

    package func evidenceDigest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let sorted = Self(verifiedHead: verifiedHead, verifiedHash: verifiedHash,
                          records: records.sorted { SyncUsageSummary.less($0.id, $1.id) })
        return UsagePublicationPlan.digest(try encoder.encode(sorted))
    }
}

/// Phase and scheduling data live in the run journal. The canonical
/// manifest carries the exact input watermarks, pricing identity, algorithm
/// version, result digest and record counts without a second source of truth.
package struct UsagePublicationPlan: Codable, Equatable, Sendable {
    package static let version = 1
    package static let batchLimit = 1024 * 1024
    package static let targetLimit = 128 * 1024 * 1024

    package struct Mutation: Codable, Equatable, Sendable {
        package let id: String
        /// A nil digest represents a tombstone. Upserts name an immutable target record.
        package let digest: String?

        func estimatedWireSize(in records: [String: UsagePublicationRecord]) -> Int {
            let bytes = records[id]?.payload.count ?? 0
            return ((bytes + 2) / 3) * 4 + id.utf8.count + 1024
        }
    }

    package struct Header: Codable, Equatable, Sendable {
        package let journalVersion: Int
        package let key: UsagePublicationKey
        package let evidence: UsagePublicationEvidence
        package let manifest: Data
        package let manifestDigest: String
        package let batches: [[Mutation]]
        package let batchBudget: Int
        package let mirrorVerifiedHead: Int64
        package let mirrorVerifiedHash: String?
        package let mirrorDigest: String
    }

    package let header: Header
    package let target: [UsagePublicationRecord]
    package var journalVersion: Int { header.journalVersion }
    package var key: UsagePublicationKey { header.key }
    package var evidence: UsagePublicationEvidence { header.evidence }
    package var manifest: Data { header.manifest }
    package var manifestDigest: String { header.manifestDigest }
    package var batches: [[Mutation]] { header.batches }
    package var batchBudget: Int { header.batchBudget }

    init(header: Header, target: [UsagePublicationRecord]) {
        self.header = header
        self.target = target
    }

    package static func validateTargetByteCount(_ count: Int) throws {
        guard (0...targetLimit).contains(count) else { throw UsagePublicationJournalError.invalidTarget }
    }

    package init(key: UsagePublicationKey, evidence: UsagePublicationEvidence, manifest: SyncJSON,
                 days: [SyncJSON], states: [SyncJSON], mirror: UsagePublicationOwnerMirror,
                 batchBudget: Int = Self.batchLimit) throws {
        let manifestBytes = try manifest.encoded()
        guard manifestBytes.count <= SyncCollection.usageDayPayloadLimit else { throw UsagePublicationJournalError.invalidTarget }
        let parsed = try SyncUsageSummary.Manifest(manifest)
        let records = try (days + states).map(UsagePublicationRecord.init).sorted { SyncUsageSummary.less($0.id, $1.id) }
        guard parsed.claim == key.claimDigest, parsed.dayCount == Int64(days.count),
              parsed.stateCount == Int64(states.count), Set(records.map(\.id)).count == records.count,
              parsed.summaryDigest == (try SyncUsageSummary.summaryDigest(days: days, states: states))
        else { throw UsagePublicationJournalError.invalidTarget }
        try Self.validateTargetByteCount(records.reduce(0) { $0 + $1.payload.count })
        target = records
        header = try Header(journalVersion: Self.version, key: key, evidence: evidence, manifest: manifestBytes,
            manifestDigest: parsed.digest, batches: Self.split(records, mirror: mirror, budget: batchBudget),
            batchBudget: batchBudget, mirrorVerifiedHead: mirror.verifiedHead, mirrorVerifiedHash: mirror.verifiedHash,
            mirrorDigest: mirror.evidenceDigest())
    }

    /// D2 calls only after the old outbox is clear and the owner mirror
    /// reconciled. An explicit resume after a definite 507 can lower budget.
    package func resplit(planID: UUID = UUID(), mirror: UsagePublicationOwnerMirror, budget: Int) throws -> Self {
        guard key.planID != planID else { throw UsagePublicationJournalError.invalidTransition }
        let run = UsageProjectorRunKey(workspace: key.workspace, device: key.device, claimDigest: key.claimDigest)
        let days = try target.filter { $0.id.hasPrefix("day/") }.map { try SyncJSON.parse($0.payload) }
        let states = try target.filter { $0.id.hasPrefix("state/") }.map { try SyncJSON.parse($0.payload) }
        return try Self(key: .init(run: run, planID: planID), evidence: evidence, manifest: SyncJSON.parse(manifest),
                        days: days, states: states, mirror: mirror, batchBudget: budget)
    }

    private static func split(_ target: [UsagePublicationRecord], mirror: UsagePublicationOwnerMirror,
                              budget: Int) throws -> [[Mutation]] {
        guard (1...batchLimit).contains(budget) else { throw UsagePublicationJournalError.invalidTarget }
        let byID = Dictionary(uniqueKeysWithValues: target.map { ($0.id, $0) })
        let old = Dictionary(mirror.records.filter { UsagePublicationRecord.isBusinessID($0.id) && $0.digest != nil }
            .map { ($0.id, $0.digest) }, uniquingKeysWith: { first, _ in first })
        let removed = old.keys.filter { byID[$0] == nil }.map { Mutation(id: $0, digest: nil) }
        let changed = target.filter { ($0.digest != (old[$0.id] ?? nil)) }.map { Mutation(id: $0.id, digest: $0.digest) }
        let mutations = (removed + changed).sorted {
            let firstAdds = old[$0.id] == nil
            let secondAdds = old[$1.id] == nil
            if firstAdds != secondAdds { return !firstAdds }
            return SyncUsageSummary.less($0.id, $1.id)
        }
        var result: [[Mutation]] = []
        var batch: [Mutation] = []
        var size = 4096
        for mutation in mutations {
            let bytes = mutation.estimatedWireSize(in: byID)
            guard bytes + 4096 <= budget else { throw UsagePublicationJournalError.batchTooSmall }
            if size + bytes > budget {
                result.append(batch)
                batch = []
                size = 4096
            }
            batch.append(mutation)
            size += bytes
        }
        if !batch.isEmpty { result.append(batch) }
        return result
    }

    static func digest(_ bytes: Data) -> String { SyncCrypto.b64(SyncCrypto.sha(bytes)) }
}

/// D2 plugs in semantic evidence after transport settlement. The current
/// 4C projection-wide witness must not preempt this verdict: missing
/// evidence is temporary, while invalid evidence retires the old plan.
package enum UsagePublicationReplayVerdict: Equatable, Sendable {
    case valid, invalid, waitingEvidence

    package var envelopeDecision: Bool? {
        switch self {
        case .valid: return true
        case .invalid: return false
        case .waitingEvidence: return nil
        }
    }
}

package protocol UsagePublicationReplayChecking: Sendable {
    func verdict(for envelope: SyncStore.UsageProjectionEnvelope,
                 against plan: UsagePublicationPlan.Header) throws -> UsagePublicationReplayVerdict
}
