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
    var comparison: UsageAuthorityPriceComparison? = nil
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
    fileprivate let localEvidence: UsageAuthorityLocalEvidence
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
    var takeover: UsageAuthorityClaimPlan? = nil
    var missingParents: [String] = []
    var finalResultsUnverifiableThrough: String? = nil
    var regenerableOwners: [String] = []
}

struct UsageAuthorityInputConflict: Error, Equatable, Sendable {
    let owner: String
    let head: Int64
    let collection = SyncCollection.usage
}

struct UsageRefreshPricePreview: Sendable {
    let key: UsageProjectorRunKey
    let manifest: String
    let proposed: UsageSummaryInput.Pricing
    let difference: UsageAuthorityPriceDifference
    let generation: UInt64
    let mark: SyncStore.UsageSummaryReadMark
    let local: UsageAuthorityLocalEvidence
    let hour: Int64
}

enum UsageAuthorityClaimDecision: Sendable {
    case confirmRefreshPrice(UsageRefreshPricePreview)
    case ready(UsageAuthorityClaimPlan)
    case alreadyProjector(UsageProjectorRunKey)
    case confirmPrice(UsageAuthorityClaimPlan)
    case needsRecovery(UsageAuthorityClaimRecovery)
    /// Each head names the owner to wait for in the usage collection.
    case catchingUp([SyncUsageSummary.InputHead])
    case waitingForSummary(owner: String)
    case waitingForPriceInput(owner: String)
    case waitingForPredecessor(owner: String)
    case epochOccupied(epoch: Int64)
    case authorityConflict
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
            var livePrice: (pricing: UsageSummaryInput.Pricing, generation: UInt64, table: PricingDataSet)?
            if pricing == nil { livePrice = try UsageAuthorityPricing.snapshot() }
            guard let pricing = pricing ?? livePrice?.pricing else { throw SyncProtocolError("usage_claim_pricing_rate") }
            let snapshot = try await usageAuthoritySnapshot(now: now, pricing: pricing, allowMissingAcceptedState: true)
            do {
                let database = await store.databaseURL
                let history = VibeBarLocalStore.usageAuthorityPriceHistory(
                    in: database.deletingLastPathComponent().deletingLastPathComponent())
                let result = try await planUsageClaim(current: current, snapshot: snapshot, now: now, pricing: pricing,
                                                      priceGeneration: livePrice?.generation, priceDifference: { snapshot, predecessor in
                    if let livePrice {
                        return try await UsageAuthorityPriceComparison.report(snapshot: snapshot, predecessor: predecessor,
                            proposed: livePrice.pricing, table: livePrice.table, history: history)
                    }
                    return try await priceDifference(snapshot, predecessor)
                })
                if let livePrice {
                    try UsageAuthorityPriceHistory.remember(livePrice.table, identity: livePrice.pricing, at: history)
                }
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
        if let owner = try Self.unreadyUsageSummaryOwner(in: snapshot.roster, mark: snapshot.mark) {
            return .waitingForSummary(owner: owner)
        }
        let authority = snapshot.controls.authority
        if authority.restartConflict { return .authorityConflict }
        let parent = authority.current
        let orphanOnly = parent == nil && !authority.orphaned.isEmpty &&
            snapshot.controls.claims.allSatisfy { authority.orphaned.contains($0.digest) }
        if orphanOnly, let roster = snapshot.roster.latest {
            do { try verifyAvailableKeys(current, latest: roster) }
            catch let error as SyncProtocolError where error.code == "keys_unavailable" {
                return .waitingForSummary(owner: current.device)
            }
            let streams = try await store.streamStates()
            if let owner = streams.keys.sorted().first(where: { owner in
                streams[owner]?.values.contains { $0 == "incomplete" || $0 == "conflict" } == true
            }) { return .waitingForSummary(owner: owner) }
        }
        func unreadyPriceOwner() -> SyncRoster.Device? {
            snapshot.roster.latest?.devices.values.sorted(by: { $0.id < $1.id }).first(where: { source in
                guard source.active && (source.kind == .full || source.isWriter) else { return false }
                let state = snapshot.mark.usageStates[source.id]
                return state == "incomplete" || state == "conflict" || snapshot.mark.pendingUsageOwners.contains(source.id) ||
                    snapshot.mark.usage[source.id] != snapshot.mark.visibleUsage[source.id]
            })
        }
        if let parent, parent.publisher == current.device {
            let key = UsageProjectorRunKey(workspace: current.workspace, device: current.device, claimDigest: parent.digest)
            if let generation = priceGeneration, let accepted = snapshot.lastAccepted,
               accepted.manifest.claim == parent.digest,
               accepted.manifest.pricingRevision != pricing.revision || accepted.manifest.pricingDigest != pricing.digest {
                if let owner = unreadyPriceOwner() { return .waitingForPriceInput(owner: owner.id) }
                guard let difference = try await priceDifference(snapshot, accepted) else {
                    throw SyncProtocolError("usage_publication_confirmation_required")
                }
                return .confirmRefreshPrice(.init(key: key, manifest: accepted.manifest.digest, proposed: pricing,
                    difference: difference, generation: generation, mark: snapshot.mark,
                    local: snapshot.localEvidence, hour: now / 3600))
            }
            return .alreadyProjector(key)
        }
        let candidate = try await snapshot.facts.usageSummaryCandidate(viewer: SyncViewer(engine: self), authority: authority)
        let omittable = snapshot.controls.omittable
        var predecessor: SyncUsageSummary.PublishedResult?
        let needsRestart = parent == nil && (orphanOnly || snapshot.previouslyAdopted ||
            !snapshot.controls.unavailableSummaryOwners.isEmpty)
        let candidateStatus = candidate.map {
            SyncUsageSummary.acceptance($0.manifest, owner: $0.owner, authority: authority,
                days: $0.days, states: $0.states, omittable: omittable, usageOwners: snapshot.controls.inputOwners)
        }
        if needsRestart {
            predecessor = snapshot.lastAccepted
        } else if candidateStatus == .accepted {
            predecessor = candidate
        } else if let parent, let accepted = snapshot.lastAccepted,
                  accepted.owner == parent.publisher, accepted.manifest.claim == parent.digest,
                  SyncUsageSummary.acceptance(accepted.manifest, owner: accepted.owner, authority: authority,
                    days: accepted.days, states: accepted.states, omittable: omittable,
                    usageOwners: snapshot.controls.inputOwners) == .accepted {
            predecessor = accepted
        }

        let parentFloor = authority.chain.flatMap { authority.checkpoints[$0.digest]?.requiredInputs ?? [] }
        let evidence = parentFloor + (predecessor?.manifest.inputs ?? []) + (snapshot.lastAccepted?.manifest.inputs ?? [])
        let candidateInputs = candidate?.manifest.claim == parent?.digest ? candidate?.manifest.inputs ?? [] : []
        let floor: [SyncUsageSummary.InputHead]
        let waiting: [SyncUsageSummary.InputHead]
        do {
            (floor, waiting) = try Self.checkUsageClaimInputs(evidence, verified: snapshot.inputs, omittable: omittable, conflictEvidence: candidateInputs)
        } catch let conflict as UsageAuthorityInputConflict {
            return .inputConflict(conflict)
        }
        try syncRequire(snapshot.inputs.count <= 96 && floor.count <= 96, "usage_claim_group_too_large")
        let lostLocalWatermark = snapshot.previouslyAdopted && snapshot.lastAccepted == nil
        if let parent, predecessor == nil, snapshot.roster.latest?.devices[parent.publisher]?.active == true {
            let hasParts = candidate == nil ? try await snapshot.facts.hasUsageSummaryParts(owner: parent.publisher) : false
            if candidateStatus == .resultMismatch || hasParts {
                return .waitingForPredecessor(owner: parent.publisher)
            }
        }
        if lostLocalWatermark
            || (parent == nil && !needsRestart && !snapshot.controls.claims.isEmpty) {
            return .needsRecovery(.init(parentClaim: parent?.digest, requiredInputs: floor, waitingFor: waiting, restart: nil))
        }
        if !waiting.isEmpty { return .catchingUp(waiting) }

        let roster = snapshot.roster.latest!
        let epoch = (parent?.epoch ?? 0) + 1
        let id = "authority/\(epoch)/\(current.device)"
        if snapshot.controls.claims.contains(where: { $0.publisher == current.device && $0.epoch == epoch })
            || snapshot.controls.checkpoints[current.device, default: []].contains(where: { $0.epoch == epoch }) {
            return .epochOccupied(epoch: epoch)
        }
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
            if let owner = unreadyPriceOwner() { return .waitingForPriceInput(owner: owner.id) }
            let difference = try await priceDifference(snapshot, predecessor)
            priceChange = .init(previous: .init(revision: manifest.pricingRevision, digest: manifest.pricingDigest),
                                proposed: pricing, difference: difference)
        }
        let plan = UsageAuthorityClaimPlan(
            key: .init(workspace: current.workspace, device: current.device, claimDigest: claim.digest),
            parentClaim: parent?.digest, predecessor: predecessor, inputs: snapshot.inputs, requiredInputs: floor,
            priceChange: priceChange, pricing: pricing, priceGeneration: priceGeneration, mark: snapshot.mark,
            localEvidence: snapshot.localEvidence, previousDigest: snapshot.lastAccepted?.manifest.digest,
            previouslyAdopted: snapshot.previouslyAdopted, claim: claim, mutations: mutations)
        if needsRestart || (parent != nil && predecessor == nil) {
            let missing = Set(snapshot.controls.claims.filter { authority.orphaned.contains($0.digest) }.compactMap(\.previous))
            let date = Date(timeIntervalSince1970: Double(UsageProjection.retention(now) + 62 * 3600))
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            let lostThrough: String?
            if let predecessor {
                lostThrough = predecessor.manifest.payload["unrecoverable_through"]?.text
            } else {
                lostThrough = formatter.string(from: date)
            }
            return .needsRecovery(.init(parentClaim: parent?.digest, requiredInputs: floor, waitingFor: [],
                restart: needsRestart ? plan : nil, takeover: needsRestart ? nil : plan,
                missingParents: missing.sorted(), finalResultsUnverifiableThrough: lostThrough,
                regenerableOwners: snapshot.inputs.map(\.owner)))
        }
        if priceChange != nil { return .confirmPrice(plan) }
        return .ready(plan)
    }

    private static func unreadyUsageSummaryOwner(in pin: SyncRosterPin, mark: SyncStore.UsageSummaryReadMark) throws -> String? {
        guard let roster = pin.latest else { return nil }
        for entry in roster.devices.values.sorted(by: { $0.id < $1.id }) where entry.active && entry.kind == .full {
            let owner = entry.id
            let state = mark.summaryStates[owner]
            if state != nil && state != "current" { return owner }
            if mark.summary[owner] != mark.visibleSummary[owner] { return owner }
            if let bytes = mark.summary[owner], try !SyncHead(SyncJSON.parse(bytes)).complete { return owner }
        }
        return nil
    }

    private static func checkUsageClaimInputs(_ evidence: [SyncUsageSummary.InputHead],
                                             verified: [SyncUsageSummary.InputHead], omittable: Set<String>,
                                             conflictEvidence: [SyncUsageSummary.InputHead]) throws
        -> (floor: [SyncUsageSummary.InputHead], waiting: [SyncUsageSummary.InputHead]) {
        var seen: [String: [Int64: String]] = [:]
        var maximum: [String: SyncUsageSummary.InputHead] = [:]
        // Check conflicts even if another source supplies a higher head for
        // the same owner. The local heads participate in conflict detection,
        // but they do not themselves raise the inherited floor.
        for input in evidence + verified + conflictEvidence {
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
                               confirmLoss: Bool = false,
                               currentPricing: @escaping @Sendable () throws -> UsageSummaryInput.Pricing = {
                                   try UsageAuthorityPricing.current()
                               },
                               stageRecord: (String) throws -> Void = { _ in },
                               beforeSigning: @escaping @Sendable () async throws -> Void = {},
                               afterPreviewCheck: @escaping @Sendable () async throws -> Void = {}) async throws -> UsageProjectorRunKey {
        try await exclusive(reportFailures: false) {
            try syncRequire((plan.priceChange == nil || (confirmPrice && plan.priceChange?.difference != nil))
                && (plan.claim.reason != "restart" || confirmRestart)
                && (plan.claim.reason != "takeover" || plan.predecessor != nil || confirmLoss),
                            "usage_claim_confirmation")
            _ = try await usageClaimMember(writing: true)
            try await catchUp()
            try await flush(SyncCollection.usageSummary)
            let witness = try await store.authorityClaimWitness(workspace: plan.key.workspace)
            let evidence: SyncJSON = .object(["witness": .string(witness), "workspace": .string(plan.key.workspace),
                "revision": .string(plan.pricing.revision), "digest": .string(plan.pricing.digest)])
            let work = Self.plaintext(plan.mutations, reset: false, complete: true)
                .setting("claim_retry_evidence", evidence)
            let authorization = UsageAuthorityAuthorization.claim(plan.claim, validate: {
                try await beforeSigning()
                let current = try await self.usageClaimMember(writing: true)
                let matches = try await self.store.matchesUsageClaimPreview(plan)
                try syncRequire(matches, "usage_claim_changed")
                try syncRequire(current.workspace == plan.key.workspace && current.device == plan.key.device
                    && current.pin?.latest?.version == plan.claim.rosterVersion
                    && self.context?.pin?.latest?.hash == current.pin?.latest?.hash
                    && !self.usageAuthorityReadsPaused && !self.isDisabled()
                    && (try currentPricing()) == plan.pricing, "usage_claim_changed")
                try await afterPreviewCheck()
            }, sign: { isolatedStore, sign in
                try syncRequire(isolatedStore.matchesUsageClaimPreview(plan), "usage_claim_changed")
                try syncRequire(isolatedStore.authorityClaimWitness(workspace: plan.key.workspace) == witness, "usage_claim_changed")
                if let generation = plan.priceGeneration {
                    return try PricingResolver.withAuthorityPriceGeneration(generation, sign)
                }
                return try sign()
            })
            let pending = try await makeCommit(SyncCollection.usageSummary, work: work, stageRecord: stageRecord,
                                               authorizeUsageAuthority: authorization)
            // Preserve the exact verified predecessor before a lost claim
            // receipt can make the prior branch invisible to a cold reader.
            try await store.setMetadata(plan.key.seedKey, .object([
                "predecessor": plan.predecessor?.payload ?? .null,
                "revision": .string(plan.pricing.revision), "price": .string(plan.pricing.digest)
            ]))
            try await store.save(pending)
            usageClaimRetry = (pending.body, { [weak self] in
                guard let self, let loaded = try? await self.usageClaimMember(writing: true),
                      loaded.workspace == plan.key.workspace, loaded.device == plan.key.device,
                      loaded.pin?.latest?.version == plan.claim.rosterVersion else { return false }
                let matches = try await self.store.matchesUsageClaimPreview(plan)
                guard matches, try currentPricing() == plan.pricing else { return false }
                if let generation = plan.priceGeneration {
                    return (try? PricingResolver.withAuthorityPriceGeneration(generation) { true }) == true
                }
                return true
            })
            try await send(pending)
            usageClaimRetry = nil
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
    fileprivate func authorityClaimWitness(workspace: String) throws -> String {
        struct Witness: Encodable {
            let controls: UsageSummaryReadMark
            let local: UsageAuthorityLocalEvidence
            let previous: String?
            let adopted: Bool
        }
        let mark = try usageSummaryReadMark(includeDevice: true)
        guard let bytes = mark.roster else { throw SyncProtocolError("usage_claim_changed") }
        let roster = try SyncRoster(SyncJSON.parse(bytes))
        let witness = try Witness(controls: usageSummaryReadMark(),
            local: usageAuthorityLocalEvidence(roster: roster, mark: mark),
            previous: lastAcceptedUsageSummary()?.manifest.digest,
            adopted: metadata("usage_summary_adopted")?.text == workspace)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try SyncCrypto.b64(SyncCrypto.sha(encoder.encode(witness)))
    }

    func matchesPersistedAuthorityClaim(_ evidence: SyncJSON) throws -> Bool {
        guard let workspace = evidence["workspace"]?.text,
              try metadata("configuration")?["workspace"]?.text == workspace,
              let witness = evidence["witness"]?.text,
              try authorityClaimWitness(workspace: workspace) == witness else { return false }
        let pricing = try UsageAuthorityPricing.current()
        return pricing.revision == evidence["revision"]?.text && pricing.digest == evidence["digest"]?.text
    }

    fileprivate func matchesUsageClaimPreview(_ plan: UsageAuthorityClaimPlan) throws -> Bool {
        let current = try usageSummaryReadMark(includeDevice: true)
        guard current.matchesUsageControls(plan.mark), let bytes = current.roster else { return false }
        let roster = try SyncRoster(SyncJSON.parse(bytes))
        return try usageAuthorityLocalEvidence(roster: roster, mark: current) == plan.localEvidence
            && lastAcceptedUsageSummary()?.manifest.digest == plan.previousDigest
            && (metadata("usage_summary_adopted")?.text == plan.key.workspace) == plan.previouslyAdopted
    }
}
#endif
