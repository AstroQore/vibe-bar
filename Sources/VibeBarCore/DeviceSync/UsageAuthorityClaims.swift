import Foundation

#if DEBUG
/// Signed micro-USD changes from the predecessor to the proposed result.
/// The caller calculates these against the pinned snapshot before asking for consent.
struct UsageAuthorityPriceDifference: Sendable {
    let fullSnapshots: Int64
    let writerRepricing: Int64
    let legacyRepricing: Int64
    let newOrCorrectedFacts: Int64
    let deduplicationAndAttribution: Int64
}

struct UsageAuthorityClaimPlan: Sendable {
    struct PriceChange: Sendable {
        let previous: UsageSummaryInput.Pricing
        let proposed: UsageSummaryInput.Pricing
        let difference: UsageAuthorityPriceDifference?
    }

    let key: UsageProjectorRunKey
    let parentClaim: String?
    let predecessor: SyncUsageSummary.PublishedResult?
    let inputs: [SyncUsageSummary.InputHead]
    let requiredInputs: [SyncUsageSummary.InputHead]
    let priceChange: PriceChange?
    fileprivate let pricing: UsageSummaryInput.Pricing
    fileprivate let priceGeneration: UInt64?
    fileprivate let mark: SyncStore.UsageSummaryReadMark
    fileprivate let previousDigest: String?
    fileprivate let previouslyAdopted: Bool
    fileprivate let claim: SyncUsageSummary.Claim
    fileprivate let mutations: [SyncMutation]
}

struct UsageAuthorityClaimRecovery: Sendable {
    let parentClaim: String?
    let requiredInputs: [SyncUsageSummary.InputHead]
    let waitingFor: [SyncUsageSummary.InputHead]
    let waitingCollection = SyncCollection.usage
    // A3 restart is a wire operation. A takeover without a predecessor
    // instead lets E plan the recovery, including unrecoverable final days.
    let restart: UsageAuthorityClaimPlan?
}

struct UsageAuthorityInputConflict: Error, Equatable, Sendable {
    let owner: String
    let head: Int64
    let collection = SyncCollection.usage
}

enum UsageAuthorityClaimDecision: Sendable {
    case ready(UsageAuthorityClaimPlan)
    case alreadyProjector(UsageProjectorRunKey)
    case confirmPrice(UsageAuthorityClaimPlan)
    case needsRecovery(UsageAuthorityClaimRecovery)
    /// Each head names the owner to wait for in the usage collection.
    case catchingUp([SyncUsageSummary.InputHead])
    case inputConflict(UsageAuthorityInputConflict)
}

enum UsageAuthorityClaimStatus: Equatable, Sendable {
    case current
    case superseded(winner: UsageProjectorRunKey)
    case orphaned
    case unconfirmed
    case ineligible
}

extension DeviceSyncEngine {
    /// Preparation is an explicit debug action, and pins evidence without
    /// adopting a new result. A preview alone never creates a claim.
    func debugPrepareUsageClaim(
        now: Int64, pricing: UsageSummaryInput.Pricing? = nil,
        priceDifference: (UsageAuthoritySnapshot, SyncUsageSummary.PublishedResult) async throws -> UsageAuthorityPriceDifference? = { _, _ in nil }
    ) async throws
        -> UsageAuthorityClaimDecision {
        try await exclusive(reportFailures: false) {
            _ = try await usageClaimMember(writing: true)
            try await catchUp()
            try await flush(SyncCollection.usageSummary)
            // Replay only the derived ledgers needed by A's snapshot.
            _ = try await indexVisibleUsage(identityBatch: nil, floors: [:], now: Date(timeIntervalSince1970: Double(now)),
                                            prepareAuthority: true)
            let current = try await usageClaimMember(writing: true)
            var livePrice: (pricing: UsageSummaryInput.Pricing, generation: UInt64)?
            if pricing == nil { livePrice = try UsageAuthorityPricing.snapshot() }
            guard let pricing = pricing ?? livePrice?.pricing else { throw SyncProtocolError("usage_claim_pricing_rate") }
            let snapshot = try await usageAuthoritySnapshot(now: now, pricing: pricing, allowMissingAcceptedState: true)
            do {
                let result = try await planUsageClaim(current: current, snapshot: snapshot, now: now, pricing: pricing,
                                                      priceGeneration: livePrice?.generation, priceDifference: priceDifference)
                await snapshot.close()
                return result
            } catch {
                await snapshot.close()
                throw error
            }
        }
    }

    private func planUsageClaim(current: Context, snapshot: UsageAuthoritySnapshot, now: Int64,
                                pricing: UsageSummaryInput.Pricing, priceGeneration: UInt64?,
                                priceDifference: (UsageAuthoritySnapshot, SyncUsageSummary.PublishedResult) async throws
                                    -> UsageAuthorityPriceDifference?) async throws -> UsageAuthorityClaimDecision {
        let authority = snapshot.controls.authority
        let parent = authority.current
        if let parent, parent.publisher == current.device {
            return .alreadyProjector(.init(workspace: current.workspace, device: current.device, claimDigest: parent.digest))
        }
        let candidate = try await snapshot.facts.usageSummaryCandidate(viewer: SyncViewer(engine: self), authority: authority)
        let omittable = snapshot.controls.omittable
        var predecessor: SyncUsageSummary.PublishedResult?
        let needsRestart = parent == nil && (snapshot.previouslyAdopted ||
            snapshot.controls.unavailableSummaryOwners.contains {
                (snapshot.roster.latest?.devices[$0]?.last?[SyncCollection.usageSummary]?.number ?? 0) > 0
            })
        if needsRestart {
            predecessor = snapshot.lastAccepted
        } else if let candidate, SyncUsageSummary.acceptance(candidate.manifest, owner: candidate.owner,
            authority: authority, days: candidate.days, states: candidate.states, omittable: omittable) == .accepted {
            predecessor = candidate
        }

        let parentFloor = parent.flatMap { authority.checkpoints[$0.digest]?.requiredInputs } ?? []
        let evidence = parentFloor + (predecessor?.manifest.inputs ?? []) + (snapshot.lastAccepted?.manifest.inputs ?? [])
        let floor: [SyncUsageSummary.InputHead]
        let waiting: [SyncUsageSummary.InputHead]
        do {
            (floor, waiting) = try Self.checkUsageClaimInputs(evidence, verified: snapshot.inputs, omittable: omittable)
        } catch let conflict as UsageAuthorityInputConflict {
            return .inputConflict(conflict)
        }
        try syncRequire(snapshot.inputs.count <= 96 && floor.count <= 96, "usage_claim_group_too_large")
        let lostLocalWatermark = snapshot.previouslyAdopted && snapshot.lastAccepted == nil
        if (parent != nil && (predecessor == nil || lostLocalWatermark))
            || (parent == nil && !needsRestart && !authority.orphaned.isEmpty) {
            return .needsRecovery(.init(parentClaim: parent?.digest, requiredInputs: floor, waitingFor: waiting, restart: nil))
        }
        if !waiting.isEmpty { return .catchingUp(waiting) }

        let roster = snapshot.roster.latest!
        let epoch = (parent?.epoch ?? 0) + 1
        let id = "authority/\(epoch)/\(current.device)"
        try syncRequire(!snapshot.controls.claims.contains {
            $0.publisher == current.device && $0.epoch == epoch
        } && !snapshot.controls.checkpoints[current.device, default: []].contains { $0.epoch == epoch },
            "usage_claim_epoch_already_used")
        let reason = parent != nil ? "takeover" : (needsRestart ? "restart" : "initial")
        let manifest = predecessor?.manifest
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string(SyncUsageSummary.Kind.authority.rawValue), "id": .string(id),
            "epoch": .int(epoch), "publisher": .string(current.device), "roster_version": .int(roster.version),
            "previous_claim": parent.map { .string($0.digest) } ?? .null,
            "predecessor_manifest": manifest.map { .string($0.digest) } ?? .null,
            "reason": .string(reason), "created_at": .int(now)
        ])
        let claim = try SyncUsageSummary.Claim(wire, owner: current.device)
        var mutations = [SyncMutation(identifier: id, payload: wire)]
        if parent != nil || manifest != nil {
            let checkpoint = try Self.usageClaimCheckpoint(claim: claim, predecessor: manifest, floor: floor,
                                                           omittable: omittable, now: now)
            mutations.append(checkpoint)
        }
        var priceChange: UsageAuthorityClaimPlan.PriceChange?
        if let predecessor, let manifest,
           manifest.pricingRevision != pricing.revision || manifest.pricingDigest != pricing.digest {
            let difference = try await priceDifference(snapshot, predecessor)
            priceChange = .init(previous: .init(revision: manifest.pricingRevision, digest: manifest.pricingDigest),
                                proposed: pricing, difference: difference)
        }
        let plan = UsageAuthorityClaimPlan(
            key: .init(workspace: current.workspace, device: current.device, claimDigest: claim.digest),
            parentClaim: parent?.digest, predecessor: predecessor, inputs: snapshot.inputs, requiredInputs: floor,
            priceChange: priceChange, pricing: pricing, priceGeneration: priceGeneration, mark: snapshot.mark, previousDigest: snapshot.lastAccepted?.manifest.digest,
            previouslyAdopted: snapshot.previouslyAdopted, claim: claim, mutations: mutations)
        if needsRestart {
            return .needsRecovery(.init(parentClaim: nil, requiredInputs: floor, waitingFor: [], restart: plan))
        }
        if priceChange != nil { return .confirmPrice(plan) }
        return .ready(plan)
    }

    private static func checkUsageClaimInputs(_ evidence: [SyncUsageSummary.InputHead],
                                             verified: [SyncUsageSummary.InputHead], omittable: Set<String>) throws
        -> (floor: [SyncUsageSummary.InputHead], waiting: [SyncUsageSummary.InputHead]) {
        var seen: [String: [Int64: String]] = [:]
        var maximum: [String: SyncUsageSummary.InputHead] = [:]
        // Check conflicts even if another source supplies a higher head for
        // the same owner. The local heads participate in conflict detection,
        // but they do not themselves raise the inherited floor.
        for input in evidence + verified {
            if let hash = seen[input.owner]?[input.number], hash != input.hash {
                throw UsageAuthorityInputConflict(owner: input.owner, head: input.number)
            }
            seen[input.owner, default: [:]][input.number] = input.hash
        }
        for input in evidence where !omittable.contains(input.owner) {
            if input.number > (maximum[input.owner]?.number ?? 0) {
                maximum[input.owner] = .init(owner: input.owner, checkpoint: .init(number: input.number, hash: input.hash))
            }
        }
        let floor = maximum.values.sorted { $0.owner < $1.owner }
        let local = Dictionary(uniqueKeysWithValues: verified.map { ($0.owner, $0.number) })
        return (floor, floor.filter { (local[$0.owner] ?? 0) < $0.number })
    }

    private static func usageClaimCheckpoint(claim: SyncUsageSummary.Claim, predecessor: SyncUsageSummary.Manifest?,
                                             floor: [SyncUsageSummary.InputHead], omittable: Set<String>, now: Int64) throws -> SyncMutation {
        func inputs(_ values: [SyncUsageSummary.InputHead]) -> SyncJSON {
            .array(values.map {
                .object(["owner": .string($0.owner), "head": .int($0.number), "head_hash": .string($0.hash)])
            })
        }
        let id = "checkpoint/\(claim.epoch)"
        let wire: SyncJSON = .object([
            "schema": .int(1), "kind": .string(SyncUsageSummary.Kind.checkpoint.rawValue), "id": .string(id),
            "authority_claim": .string(claim.digest),
            "predecessor_claim": (claim.previous ?? predecessor?.claim).map(SyncJSON.string) ?? .null,
            "predecessor_manifest": predecessor.map { .string($0.digest) } ?? .null,
            "predecessor_inputs": inputs(predecessor?.inputs ?? []), "required_inputs": inputs(floor),
            "projection_version": predecessor.map { .int($0.projectionVersion) } ?? .null,
            "pricing_revision": predecessor.map { .string($0.pricingRevision) } ?? .null,
            "pricing_digest": predecessor.map { .string($0.pricingDigest) } ?? .null,
            "summary_digest": predecessor.map { .string($0.summaryDigest) } ?? .null,
            "day_count": predecessor.map { .int($0.dayCount) } ?? .null,
            "state_count": predecessor.map { .int($0.stateCount) } ?? .null,
            "created_at": .int(now)
        ])
        try syncRequire(wire.encoded().count <= SyncCollection.usageDayPayloadLimit, "usage_claim_group_too_large")
        let checkpoint = try SyncUsageSummary.Checkpoint(wire)
        try syncRequire(checkpoint.verifies(claim: claim, predecessor: predecessor, omittable: omittable),
                        "usage_claim_checkpoint")
        return .init(identifier: id, payload: wire)
    }

    /// The only claim write entry. Re-drain before building the envelope;
    /// bind the confirmation to the same evidence immediately before signing.
    func debugCommitUsageClaim(_ plan: UsageAuthorityClaimPlan, confirmPrice: Bool = false, confirmRestart: Bool = false,
                               currentPricing: @escaping @Sendable () throws -> UsageSummaryInput.Pricing = {
                                   try UsageAuthorityPricing.current()
                               },
                               stageRecord: (String) throws -> Void = { _ in },
                               beforeSigning: @escaping @Sendable () async throws -> Void = {}) async throws -> UsageProjectorRunKey {
        try await exclusive(reportFailures: false) {
            try syncRequire((plan.priceChange == nil || (confirmPrice && plan.priceChange?.difference != nil))
                && (plan.claim.reason != "restart" || confirmRestart),
                            "usage_claim_confirmation")
            _ = try await usageClaimMember(writing: true)
            try await catchUp()
            try await flush(SyncCollection.usageSummary)
            let work = Self.plaintext(plan.mutations, reset: false, complete: true)
            let pending = try await makeCommit(SyncCollection.usageSummary, work: work, stageRecord: stageRecord) {
                try await beforeSigning()
                let current = try await self.usageClaimMember(writing: true)
                let matches = try await self.store.matchesUsageClaimPreview(plan)
                try syncRequire(matches, "usage_claim_changed")
                try syncRequire(current.workspace == plan.key.workspace && current.device == plan.key.device
                    && current.pin?.latest?.version == plan.claim.rosterVersion
                    && self.context?.pin?.latest?.hash == current.pin?.latest?.hash
                    && !self.usageAuthorityReadsPaused && !self.isDisabled()
                    && (try currentPricing()) == plan.pricing, "usage_claim_changed")
                if let generation = plan.priceGeneration {
                    try syncRequire(PricingResolver.matchesAuthorityPriceGeneration(generation), "usage_claim_changed")
                }
            }
            try await store.save(pending)
            try await send(pending)
            try await catchUp()
            return plan.key
        }
    }

    func debugUsageClaimStatus(_ key: UsageProjectorRunKey) async throws -> UsageAuthorityClaimStatus {
        try await exclusive(reportFailures: false) {
            let current = try await usageClaimMember(writing: false)
            guard current.workspace == key.workspace, current.device == key.device,
                  current.pin?.latest?.devices[key.device]?.active == true else { return .ineligible }
            let controls = try await visibleUsageClaimControls(current)
            if controls.authority.current?.digest == key.claimDigest { return .current }
            if controls.authority.orphaned.contains(key.claimDigest) { return .orphaned }
            if controls.authority.validClaims[key.device]?.contains(key.claimDigest) == true,
               let winner = controls.authority.current {
                return .superseded(winner: .init(workspace: key.workspace, device: winner.publisher, claimDigest: winner.digest))
            }
            return .unconfirmed
        }
    }

    /// Call inside an exclusive write operation, immediately before signing
    /// projector output. A competing claim can depose this run without
    /// invalidating its historical records.
    func debugAuthorizeUsageProjector(_ key: UsageProjectorRunKey) async throws {
        let current = try await usageClaimMember(writing: true)
        try syncRequire(current.workspace == key.workspace && current.device == key.device, "usage_claim_changed")
        let controls = try await visibleUsageClaimControls(current)
        try syncRequire(controls.authority.current?.digest == key.claimDigest &&
            context?.pin?.latest?.hash == current.pin?.latest?.hash && !usageAuthorityReadsPaused && !isDisabled(),
            "usage_projector_superseded")
    }

    /// D can retire local bookkeeping after a different, selected claim has
    /// a locally accepted result. Merely observing a new claim is too early.
    func debugCanRetireUsageRun(_ key: UsageProjectorRunKey) async throws -> Bool {
        try await exclusive(reportFailures: false) {
            let current = try await usageClaimMember(writing: false)
            guard current.workspace == key.workspace, current.device == key.device else { return false }
            let controls = try await visibleUsageClaimControls(current)
            guard let tip = controls.authority.current, tip.digest != key.claimDigest,
                  controls.authority.validClaims[key.device]?.contains(key.claimDigest) == true,
                  let accepted = try await store.lastAcceptedUsageSummary() else { return false }
            return accepted.owner == tip.publisher && accepted.manifest.claim == tip.digest
        }
    }

    private func usageClaimMember(writing: Bool) async throws -> Context {
        let current = try await member(writing: writing)
        try syncRequire(allowLoopback && current.configuration.origin.url.host == "127.0.0.1"
            && !usageAuthorityReadsPaused, "usage_claim_requires_loopback")
        try Self.requireFull(current)
        try syncRequire(current.pin?.latest?.devices[current.device]?.kind == .full, "unauthorized_signer")
        return current
    }

    private func visibleUsageClaimControls(_ current: Context) async throws -> SyncViewer.UsageSummaryControls {
        let mark = try await store.usageSummaryReadMark()
        let previous = try await store.lastAcceptedUsageSummary()
        guard let pin = current.pin, let controls = try await SyncViewer(engine: self)
            .usageSummaryControls(pin: pin, mark: mark, previous: previous),
              try await store.usageSummaryReadMark() == mark else { throw SyncProtocolError("usage_claim_changed") }
        return controls
    }
}

extension SyncStore {
    fileprivate func matchesUsageClaimPreview(_ plan: UsageAuthorityClaimPlan) throws -> Bool {
        try usageSummaryReadMark(includeDevice: true) == plan.mark
            && lastAcceptedUsageSummary()?.manifest.digest == plan.previousDigest
            && (metadata("usage_summary_adopted")?.text == plan.key.workspace) == plan.previouslyAdopted
    }
}
#endif

